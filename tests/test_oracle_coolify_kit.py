import http.server
import json
import os
import re
import sqlite3
import subprocess
import tarfile
import tempfile
import threading
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class OracleCoolifyKitTests(unittest.TestCase):
    def test_bash_syntax_and_executable_bits(self) -> None:
        scripts = sorted((ROOT / "scripts").glob("*.sh"))
        self.assertGreaterEqual(len(scripts), 6)
        for s in scripts:
            self.assertTrue(os.access(s, os.X_OK), f"Missing +x on {s.name}")
            p = subprocess.run(["bash", "-n", str(s)], check=False, capture_output=True, text=True)
            self.assertEqual(p.returncode, 0, f"bash -n failed on {s.name}: {p.stderr}")

    def test_backup_oracle_state_snapshots_wal_sqlite(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            state_dir = tmp / "state" / "app-one"
            backup_dir = tmp / "backups"
            state_dir.mkdir(parents=True)
            db_path = state_dir / "orders.sqlite"
            con = sqlite3.connect(str(db_path))
            con.execute("PRAGMA journal_mode=WAL;")
            con.execute("CREATE TABLE orders (id INTEGER PRIMARY KEY, total INTEGER);")
            con.execute("INSERT INTO orders (total) VALUES (4200);")
            con.commit()
            con.close()
            (state_dir / "meta.json").write_text('{"ok": true}\n', encoding="utf-8")

            env = dict(os.environ, STATE_ROOT=str(tmp / "state"), BACKUP_ROOT=str(backup_dir), FLEET_APPS="app-one")
            p = subprocess.run(["bash", str(ROOT / "scripts" / "backup-oracle-state.sh")], env=env, check=False, capture_output=True, text=True)
            self.assertEqual(p.returncode, 0, f"backup failed: {p.stdout}\n{p.stderr}")
            archives = list(backup_dir.glob("fleet-state-*.tar.gz"))
            self.assertEqual(len(archives), 1)
            sha = Path(str(archives[0]) + ".sha256")
            self.assertTrue(sha.is_file())
            with tarfile.open(archives[0], "r:gz") as tf:
                names = tf.getnames()
            self.assertIn("./app-one/orders.sqlite", names)
            self.assertIn("./app-one/meta.json", names)

    def test_verify_cutover_local_loopback_gate(self) -> None:
        state = {"degraded": False}

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, fmt, *args):
                pass
            def do_GET(self):
                if self.path == "/api/health":
                    payload = {"ok": not state["degraded"], "status": "degraded" if state["degraded"] else "ok"}
                    body = json.dumps(payload).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.end_headers()
                    self.wfile.write(body)
                else:
                    self.send_response(404)
                    self.end_headers()

        srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        port = srv.server_address[1]
        t = threading.Thread(target=srv.serve_forever, daemon=True)
        t.start()
        try:
            env = dict(os.environ, HEALTH_CHECKS=f"app-one:{port}:/api/health")
            ok_run = subprocess.run(["bash", str(ROOT / "scripts" / "verify-oracle-cutover.sh"), "--local"], env=env, check=False, capture_output=True, text=True)
            self.assertEqual(ok_run.returncode, 0, ok_run.stdout + ok_run.stderr)

            state["degraded"] = True
            bad_run = subprocess.run(["bash", str(ROOT / "scripts" / "verify-oracle-cutover.sh"), "--local"], env=env, check=False, capture_output=True, text=True)
            self.assertNotEqual(bad_run.returncode, 0)
        finally:
            srv.shutdown()
            srv.server_close()

    def test_verify_cutover_webhook_and_cookie_gates(self) -> None:
        cfg = {"webhook_code": 401, "set_cookie": False}

        class GateHandler(http.server.BaseHTTPRequestHandler):
            def log_message(self, fmt, *args):
                pass
            def do_GET(self):
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                if cfg["set_cookie"]:
                    self.send_header("Set-Cookie", "sid=leak; Path=/")
                self.end_headers()
                self.wfile.write(b'{"status":"ok"}')
            def do_POST(self):
                self.send_response(cfg["webhook_code"])
                self.end_headers()

        srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), GateHandler)
        port = srv.server_address[1]
        t = threading.Thread(target=srv.serve_forever, daemon=True)
        t.start()
        try:
            env = dict(
                os.environ,
                HEALTH_CHECKS=f"app-one:{port}:/api/health",
                COOKIE_FREE_PATHS=f"static:{port}:/robots.txt",
                WEBHOOK_CHECKS=f"app-one:{port}:/api/billing/webhook",
            )
            ok = subprocess.run(["bash", str(ROOT / "scripts" / "verify-oracle-cutover.sh"), "--local"], env=env, check=False, capture_output=True, text=True)
            self.assertEqual(ok.returncode, 0, ok.stdout + ok.stderr)

            cfg["webhook_code"] = 200
            bad_wh = subprocess.run(["bash", str(ROOT / "scripts" / "verify-oracle-cutover.sh"), "--local"], env=env, check=False, capture_output=True, text=True)
            self.assertNotEqual(bad_wh.returncode, 0)

            cfg["webhook_code"] = 401
            cfg["set_cookie"] = True
            bad_ck = subprocess.run(["bash", str(ROOT / "scripts" / "verify-oracle-cutover.sh"), "--local"], env=env, check=False, capture_output=True, text=True)
            self.assertNotEqual(bad_ck.returncode, 0)
        finally:
            srv.shutdown()
            srv.server_close()
            t.join(timeout=2)

    def test_hygiene_no_secrets_private_domains_or_dashes(self) -> None:
        banned_domains = [
            "kopek" + "tides",
            "altdata" + "feeds",
            "shinns" + "list",
            "shinn" + "gov",
            "livepolitical" + "data",
            "shinn" + "company",
            "l5o." + "io",
            "rentcap" + "atlas",
        ]
        home_pat = re.compile(r"\x2fUsers\x2f")
        ts_pat = re.compile(r"\b100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.\d+\.\d+\b")
        ssh_pub_pat = re.compile(r"AAAAC3NzaC1lZDI1NTE5AAAA[A-Za-z0-9+/]{10,}")
        for p in ROOT.rglob("*"):
            if not p.is_file() or any(part in {".git", "__pycache__", ".venv", "venv", ".pytest_cache"} or part.endswith(".egg-info") for part in p.parts):
                continue
            txt = p.read_text(encoding="utf-8", errors="replace")
            self.assertNotIn("\u2014", txt, f"em-dash in {p}")
            self.assertNotIn("\u2013", txt, f"en-dash in {p}")
            self.assertIsNone(home_pat.search(txt), f"home path in {p}")
            self.assertIsNone(ts_pat.search(txt), f"tailscale IP in {p}")
            self.assertIsNone(ssh_pub_pat.search(txt), f"hardcoded SSH pubkey in {p}")
            low = txt.lower()
            for dom in banned_domains:
                self.assertNotIn(dom, low, f"private domain in {p}")


if __name__ == "__main__":
    unittest.main()
