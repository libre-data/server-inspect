# server-inspect

One script that tells you what a Linux server is, **which server software it runs** (on the host,
in Docker/Podman, as snaps, in LXC/Incus, Proxmox, libvirt or Kubernetes), and **what needs attention**.
Plus `fleet.sh`, which runs it on all your servers and builds one overview.

Everything is **read-only**: it only looks, it never changes anything.

## One server, one command

```bash
curl -fsSL https://raw.githubusercontent.com/libre-data/server-inspect/main/server-inspect.sh | sudo bash
```

With options, e.g. save the report to a file:

```bash
curl -fsSL https://raw.githubusercontent.com/libre-data/server-inspect/main/server-inspect.sh | sudo bash -s -- -o /tmp/report.txt
```

| Option | What it does |
|---|---|
| `-o FILE` | also save the text report (no colors) to FILE |
| `-j`, `--json` | output JSON instead of text (used by `fleet.sh`, handy with `jq`) |
| `-v` | in the summary, also show how each program was detected (processes, ports, units) |
| `-n` | no colors |
| `-q` | quick mode: skip package counts, pending updates, SMART, WordPress search |
| `--no-login` | don't log in to databases and don't run anything inside containers |
| `-h` | help |

Run it as root (`sudo`). Without root it still works but sees less (owners of ports, containers, configs, databases).

## All servers at once: `fleet.sh`

Put your servers in a text file, one per line, the way you'd type them after `ssh`:

```
web1.example.com
admin@10.0.0.12
root@backup.lan:2222
```

Then, on your workstation:

```bash
git clone https://github.com/libre-data/server-inspect.git && cd server-inspect
```

```bash
./fleet.sh servers.txt
```

It connects over SSH (key login, 5 servers at a time; change with `-p 10`), runs the inspection on each,
and writes a folder `fleet-report-<date>/` with:

- `summary.html` — open in a browser: one row per server with its software, versions and problems,
  a filter box, and a "which software runs where" table
- `summary.csv` — one row per server (for Excel/LibreOffice)
- `services.csv` — one row per service per server
- `text/` — the full report of every server, `json/` — the raw data

Each server needs root login or **passwordless sudo**; otherwise it is inspected as a normal user (marked "not root").
The servers need only `bash`, no internet. Your workstation needs `ssh` and `python3`.
Extra SSH options: `./fleet.sh -s "-i ~/.ssh/admin_key -J jumphost" servers.txt`.

## What the report contains

- **System**: distribution, kernel, bare metal or VM, CPU, RAM, uptime, IPs, time sync, login users
- **Updates**: last package update, pending (security) updates, pending reboot, automatic updates on/off
- **Disks**: filesystems, RAID (mdadm), ZFS, LVM, SMART health, mounted network shares
- **Listening ports** with the owning process, and whether they're reachable from the network
- **Containers & VMs**: Docker/Podman containers with image, ports, **restart policy, health, image age and where their data lives**;
  Compose projects, Swarm, LXC/Incus, Proxmox, libvirt, Kubernetes
- **Snap packages** with version, channel and running services
- **File shares**: Samba shares, NFS exports, FTP, iSCSI
- **Websites & certificates**: nginx/Apache/Caddy sites, TLS certificates with days until expiry
- **Databases**: the databases inside MySQL/MariaDB, PostgreSQL and Redis, with sizes — on the host and in containers
- **Backups**: backup timers, cron jobs, Proxmox vzdump, Veeam, backup containers — and when they last ran
- **Firewall & security**: ufw/firewalld/nftables/iptables, SSH settings, SELinux/AppArmor, failed services
- **Summary**: every recognised program (≈150 kinds), grouped by category, one short line each:
  name, **version** and where it runs (`host`, `docker: <name>`, `snap: <name>`, `lxc: <name>`). Add `-v` to see how each was detected. Programs that come bundled in a snap are labelled,
  e.g. "Apache httpd (part of snap: nextcloud)".
- **Warnings — things to check**, sorted by severity, for example:
  - CRIT: certificate expired or expiring within 14 days, degraded RAID/ZFS, failing disk, disk ≥95% full,
    Docker API or Telnet open to the network, accounts with empty passwords or extra UID 0
  - WARN: disk ≥85% full, pending security updates, no updates for 60+ days, reboot pending,
    databases (Redis, MySQL, PostgreSQL, MongoDB, Elasticsearch…) reachable from the network — including Docker-published
    ports, which bypass ufw/firewalld — Samba guest shares, SMB1, NFS `*` / `no_root_squash`, anonymous FTP,
    SSH root login with password, no firewall, unhealthy/privileged containers, images older than a year,
    backups that failed or are older than 2 days, no backup job at all, high load, low memory, OOM kills, clock not synced
- **Unrecognised listeners**: open ports nothing in the catalog explains

### How databases are read

As root, the script lists databases using the local admin access that already exists on the server:
MySQL/MariaDB via the root socket login, PostgreSQL as the `postgres` user, and, for containers, the
credentials already in the container's environment (e.g. `MARIADB_ROOT_PASSWORD`). Passwords are never
printed. It only reads database names and sizes. Use `--no-login` to skip this.

## Add your own software

Add one line to the `CATALOG` in `server-inspect.sh`:

```
Category;Name;process regex;systemd unit regex;container image regex
```

Use `-` for a field you don't want to match on. To also show its version, add a case to `version_of()`.

## Tested on

Ubuntu 24.04, Debian 12, Rocky Linux 9 and Arch Linux. Needs `bash` 4+; every other tool is optional and skipped if missing.
Not yet tested on real Proxmox, Kubernetes, ZFS, LXD or snapd systems (the snap support was tested with a simulated snap).
