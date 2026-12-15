# oracle-coolify-kit

Scripts to provision and operate a multi-app Docker host on Oracle Cloud Infrastructure's Always Free ARM64 tier (`VM.Standard.A1.Flex`: up to 4 OCPU / 24 GB RAM / 200 GB SSD) running open-source Coolify.

## What Is Included

| Script | Purpose |
| :--- | :--- |
| `scripts/oci-cloudshell-create-vm.sh` | Idempotent Oracle Cloud Shell VM, VCN, Internet Gateway, and Security List bootstrap (ports 22, 80, 443 only; Coolify `:8000` stays SSH-tunneled) |
| `scripts/oracle-bootstrap.sh` | Hardens Ubuntu 24.04 ARM64 (`ufw`, Oracle `iptables`, 4 GB swap, Docker log rotation), creates UID 1000 `/data` folders, and installs Coolify (`--dry-run` supported) |
| `scripts/wire-oracle-coolify.sh` | Configures `~/.ssh/config` host alias, optional Coolify MCP server config, and wraps sync/verify commands |
| `scripts/sync-data-to-oracle.sh` | Two-tier `rsync` + WAL-safe `sqlite3 .backup` state seeder (`--dry-run`, `--force-state` container lock guard) |
| `scripts/backup-oracle-state.sh` | Cron-safe online SQLite `.backup` + `PRAGMA quick_check` verifier + `.tar.gz` + optional `age` encryption + optional `rclone` upload |
| `scripts/verify-oracle-cutover.sh` | Pre-DNS loopback gate, local mockable gate (`--local`), RAM/disk/UID assertions, and post-DNS HTTPS + cookie/leak audit |

## Quick Start

```bash
git clone https://github.com/shinnjr/oracle-coolify-kit.git
cd oracle-coolify-kit
cp examples/fleet.example.env fleet.env
FLEET_ENV=./fleet.env ./scripts/oracle-bootstrap.sh --dry-run 203.0.113.10
python3 -m unittest discover -s tests -v
```

## License

All Rights Reserved (Source-Available, View-Only). See [LICENSE](LICENSE).
