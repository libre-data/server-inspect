# server-inspect

One script that tells you what a Linux server is and **which server software it runs** —
on the host, in Docker/Podman containers, in LXC/Incus, Proxmox, libvirt or Kubernetes.

It is **read-only**: it only looks, it never changes anything.

## Run it (one command)

```bash
curl -fsSL https://raw.githubusercontent.com/libre-data/server-inspect/main/server-inspect.sh | sudo bash
```

Save the report to a file as well:

```bash
curl -fsSL https://raw.githubusercontent.com/libre-data/server-inspect/main/server-inspect.sh | sudo bash -s -- -o /tmp/report-$(hostname).txt
```

Options:

| Option | What it does |
|---|---|
| `-o FILE` | also save the report (plain text, no colors) to FILE |
| `-n` | no colors |
| `-q` | quick mode: skip package counts, web vhosts, pending updates |
| `-h` | help |

Run it as root (`sudo`). Without root it still works, but cannot see which process owns a port,
the container list, or some config files.

## What it reports

- **System**: distribution, kernel, bare metal or VM (and hypervisor), CPU, RAM, uptime, IPs, package count, login users
- **Disks**: filesystems, block devices, mdadm RAID, ZFS pools, LVM, mounted network filesystems (NFS/SMB the server is a *client* of)
- **Listening ports** with the owning process, and whether they listen on all interfaces or only localhost
- **Containers & VMs**: Docker/Podman containers with image and ports, Compose projects, Swarm, LXC/LXD/Incus, Proxmox `pct`/`qm`, libvirt, Kubernetes pods, snap services
- **File shares**: Samba shares with paths, NFS exports, vsftpd settings, iSCSI targets
- **Websites**: nginx server names, Apache vhosts, Caddy sites, Let's Encrypt certificates and expiry
- **Security**: ufw / firewalld / nftables / iptables, SSH settings (root login, password auth), SELinux/AppArmor, pending updates
- **Scheduled jobs**: custom cron jobs and non-standard systemd timers
- **Custom systemd services** written by an admin
- **Summary**: every recognised server program, grouped by category, with the evidence (process, systemd unit, container, ports)
- **Unrecognised listeners**: open ports nothing in the catalog explains — worth a look

### Recognised software (≈150 entries)

Web servers & proxies (nginx, Apache, Caddy, Traefik, HAProxy, Nginx Proxy Manager, Varnish, Squid…),
databases (MySQL, MariaDB, PostgreSQL, MongoDB, Redis, Elasticsearch, InfluxDB, ClickHouse…),
file sharing (Samba, NFS, FTP, rsync, iSCSI, MinIO, Syncthing, Seafile),
cloud/collaboration (**Nextcloud** in a container, as snap or installed directly, ownCloud, Collabora/OnlyOffice,
Vaultwarden, Paperless, Immich, WordPress, Matrix, Mattermost),
media (Plex, Jellyfin, *arr), Home Assistant, mail (Postfix, Exim, Dovecot, Mailcow…),
DNS/DHCP (BIND, Unbound, dnsmasq, Pi-hole, AdGuard), VPN (WireGuard, OpenVPN, Tailscale, ZeroTier, IPsec),
directory/auth (OpenLDAP, FreeIPA, Keycloak, Authentik, SSSD/Winbind, FreeRADIUS), Vault,
containers & orchestration (Docker, Podman, LXD/Incus, Kubernetes, k3s, Nomad), virtualization (KVM/libvirt, Proxmox, Xen),
storage (ZFS, Ceph, GlusterFS, TrueNAS/OMV), backup (Bacula, PBS, Veeam, restic/borg),
monitoring (Prometheus, Grafana, Zabbix, Netdata, Icinga, Checkmk, Uptime Kuma, Loki),
CI/dev (GitLab, Gitea/Forgejo, Jenkins, runners, Nexus/Harbor), and more.

To add software, add one line to the `CATALOG` in the script:

```
Category;Name;process regex;systemd unit regex;container image regex
```

Use `-` for a field you don't want to match on.

## Run it on many servers

From your workstation, with SSH access to every server (one hostname per line in `servers.txt`):

```bash
while read -r h; do ssh -n "$h" 'curl -fsSL https://raw.githubusercontent.com/libre-data/server-inspect/main/server-inspect.sh | sudo bash -s -- -n' > "report-$h.txt"; done < servers.txt
```

If the servers have no internet access, push the script over SSH instead:

```bash
while read -r h; do ssh "$h" 'sudo bash -s -- -n' < server-inspect.sh > "report-$h.txt"; done < servers.txt
```

## Requirements

`bash` (4+) and the usual base tools. Everything else (`ss`, `docker`, `testparm`, `exportfs`, `zpool`, …)
is optional: missing tools are skipped. Tested on Ubuntu 24.04, Debian 12, Rocky Linux 9 and Arch Linux.
