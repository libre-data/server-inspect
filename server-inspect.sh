#!/usr/bin/env bash
# =============================================================================
#  server-inspect.sh — find out what a Linux server is and what it is running
# -----------------------------------------------------------------------------
#  Read-only. Changes nothing on the system. Run as root for the full picture
#  (without root, process names behind ports, container lists and some configs
#  stay hidden).
#
#  Usage:
#    sudo bash server-inspect.sh [options]
#    curl -fsSL <raw-url>/server-inspect.sh | sudo bash
#    curl -fsSL <raw-url>/server-inspect.sh | sudo bash -s -- --no-color
#
#  Options:
#    -o, --output FILE   also write the report (without colors) to FILE
#    -n, --no-color      no colored output
#    -q, --quick         skip slow checks (package counts, config parsing)
#    -h, --help          show this help
# =============================================================================

if [ -z "${BASH_VERSION:-}" ]; then
  echo "This script needs bash. Run it with: bash server-inspect.sh  (or: curl ... | sudo bash)" >&2
  exit 1
fi
set -o pipefail
export LC_ALL=C
PATH="$PATH:/usr/sbin:/sbin:/usr/local/sbin:/usr/local/bin:/snap/bin"

VERSION="1.0.0"
COLOR=1
QUICK=0
OUTFILE=""

usage() {
  cat <<'EOF'
server-inspect.sh — read-only inventory of a Linux server and the services it runs

Usage: sudo bash server-inspect.sh [options]
       curl -fsSL <url>/server-inspect.sh | sudo bash -s -- [options]

  -o, --output FILE   also save the report (plain text) to FILE
  -n, --no-color      no colored output
  -q, --quick         skip slower checks (packages, vhosts, updates)
  -h, --help          show this help
EOF
  exit 0
}

while [ $# -gt 0 ]; do
  case "$1" in
    -o|--output)   OUTFILE="${2:-}"; shift ;;
    -n|--no-color) COLOR=0 ;;
    -q|--quick)    QUICK=1 ;;
    -h|--help)     usage ;;
    *) echo "Unknown option: $1 (try --help)" >&2; exit 2 ;;
  esac
  shift
done

[ -t 1 ] || COLOR=0
[ -n "${NO_COLOR:-}" ] && COLOR=0

if [ "$COLOR" = 1 ]; then
  B=$'\e[1m'; D=$'\e[2m'; R=$'\e[0m'; GRN=$'\e[32m'
  YEL=$'\e[33m'; BLU=$'\e[34m'; MAG=$'\e[35m'; CYN=$'\e[36m'
else
  B=""; D=""; R=""; GRN=""; YEL=""; BLU=""; MAG=""; CYN=""
fi

have()    { command -v "$1" >/dev/null 2>&1; }
section() { printf '\n%s%s━━ %s %s%s\n' "$B" "$BLU" "$1" "$(printf '━%.0s' $(seq 1 $((60 - ${#1}))))" "$R"; }
sub()     { printf '%s%s▸ %s%s\n' "$B" "$CYN" "$1" "$R"; }
kv()      { printf '  %s%-18s%s %s\n' "$D" "$1" "$R" "$2"; }
note()    { printf '  %s%s%s\n' "$D" "$1" "$R"; }
warn()    { printf '  %s! %s%s\n' "$YEL" "$1" "$R"; }
indent()  { sed 's/^/    /'; }
# run a command with a timeout so a hung daemon (NFS, docker) can't block us
t()       { if have timeout; then timeout 10 "$@"; else "$@"; fi; }

IS_ROOT=0; NONROOT_HINT=" — run as root to see it"
[ "$(id -u)" = 0 ] && { IS_ROOT=1; NONROOT_HINT=""; }

# Findings collected for the summary at the end: "Category|Name|Evidence"
declare -a FOUND=()
found() { FOUND+=("$1|$2|$3"); }

# =============================================================================
#  Catalog of known server software
#  Format: Category;Name;process regex;systemd unit regex;container image regex
#  Process regex is matched against the process name (comm) and the full
#  command line; use "-" for "don't match on this".
# =============================================================================
CATALOG=$(cat <<'EOF'
Web server;nginx;^nginx$;^nginx\.service$;(^|/)nginx(:|$)
Web server;Apache httpd;^(apache2|httpd)$;^(apache2|httpd)\.service$;(^|/)(httpd|apache)(:|$)
Web server;Caddy;^caddy$;^caddy\.service$;(^|/)caddy(:|$)
Web server;lighttpd;^lighttpd$;^lighttpd\.service$;lighttpd
Web server;OpenLiteSpeed / LiteSpeed;^(litespeed|lshttpd|openlitespeed)$;lsws;litespeed
Reverse proxy;Traefik;^traefik$;^traefik\.service$;(^|/)traefik(:|$)
Reverse proxy;HAProxy;^haproxy$;^haproxy\.service$;haproxy
Reverse proxy;Nginx Proxy Manager;-;-;nginx-proxy-manager
Reverse proxy;Envoy;^envoy$;^envoy\.service$;envoyproxy
Reverse proxy;Varnish;^(varnishd|cache-main)$;^varnish\.service$;varnish
Proxy;Squid;^squid$;^squid\.service$;squid
App runtime;PHP-FPM;^php-fpm;php.*-fpm\.service$;php.*fpm
App runtime;Apache Tomcat;org\.apache\.catalina;^tomcat[0-9]*\.service$;(^|/)tomcat(:|$)
App runtime;Node.js app;^(node|nodejs|pm2.*)$;^pm2-;-
App runtime;Gunicorn / uWSGI (Python app);^(gunicorn|uwsgi)$;^(gunicorn|uwsgi);-
Database;MySQL;^mysqld$;^mysql(d)?\.service$;(^|/)mysql(:|$)
Database;MariaDB;^mariadbd$;^mariadb\.service$;mariadb
Database;PostgreSQL;^(postgres|postmaster)$;^postgresql.*\.service$;(postgres|postgis|timescale)
Database;MongoDB;^mongod$;^mongod\.service$;(^|/)mongo(:|$)
Database;Redis;^redis-server$;^redis(-server)?\.service$;(^|/)redis(:|$)
Database;Valkey / KeyDB / Dragonfly;^(valkey-server|keydb-server|dragonfly)$;^(valkey|keydb|dragonfly);(valkey|keydb|dragonfly)
Database;Memcached;^memcached$;^memcached\.service$;memcached
Database;Elasticsearch / OpenSearch;org\.elasticsearch;^(elasticsearch|opensearch)\.service$;(elasticsearch|opensearch)
Database;InfluxDB;^influxd$;^influxdb\.service$;influxdb
Database;ClickHouse;^clickhouse;^clickhouse-server\.service$;clickhouse
Database;CouchDB;beam.*couchdb;^couchdb\.service$;couchdb
Database;Cassandra;org\.apache\.cassandra;^cassandra\.service$;cassandra
Database;Microsoft SQL Server;^sqlservr$;^mssql-server\.service$;mssql
Database;Oracle Database;^(ora_pmon_|tnslsnr);oracle;oracle/database
Database;DB admin UI (phpMyAdmin/Adminer/pgAdmin);-;-;(phpmyadmin|adminer|pgadmin)
Message broker;RabbitMQ;beam.*rabbit;^rabbitmq-server\.service$;rabbitmq
Message broker;Kafka;kafka\.Kafka;^kafka\.service$;kafka
Message broker;Mosquitto (MQTT);^mosquitto$;^mosquitto\.service$;mosquitto
Message broker;NATS;^nats-server$;^nats;(^|/)nats(:|$)
File sharing;Samba (SMB/CIFS);^(smbd|nmbd|samba)$;^(smbd|nmbd|smb|samba(-ad-dc)?)\.service$;samba
File sharing;NFS server;^(nfsd|rpc\.mountd)$;^(nfs-server|nfs-kernel-server|nfs-mountd)\.service$;nfs-server
File sharing;rpcbind (needed by NFS);^rpcbind$;^rpcbind\.service$;-
File sharing;FTP server (vsftpd/ProFTPD/Pure-FTPd);^(vsftpd|proftpd|pure-ftpd.*)$;^(vsftpd|proftpd|pure-ftpd);(vsftpd|proftpd|pure-ftpd)
File sharing;Rsync daemon;rsync .*--daemon;^rsync(d)?\.service$;rsync
File sharing;WebDAV / SFTPGo;^sftpgo$;^sftpgo\.service$;sftpgo
File sharing;iSCSI target;^(tgtd|iscsi_ttx|target_completi)$;^(tgt|target|iscsi-target|rtslib-fb-targetctl)\.service$;-
File sharing;Netatalk (AFP);^(afpd|netatalk)$;^netatalk\.service$;netatalk
File sharing;MinIO (S3);^minio$;^minio\.service$;minio
File sharing;Syncthing;^syncthing$;^syncthing;syncthing
File sharing;Seafile;seaf-server;^seafile;seafile
Cloud / collab;Nextcloud;-;-;nextcloud
Cloud / collab;ownCloud / OCIS;^ocis$;^ocis;owncloud
Cloud / collab;Collabora / OnlyOffice;^(coolwsd|loolwsd)$;^(coolwsd|loolwsd);(collabora|onlyoffice)
Cloud / collab;Paperless-ngx;-;-;paperless
Cloud / collab;Immich / PhotoPrism;-;-;(immich|photoprism)
Cloud / collab;Vaultwarden / Bitwarden;^vaultwarden$;^vaultwarden;(vaultwarden|bitwarden)
Cloud / collab;WordPress;-;-;wordpress
Cloud / collab;Matrix (Synapse/Dendrite);synapse\.app;^matrix-synapse;(synapse|dendrite|conduit)
Cloud / collab;Mattermost / Rocket.Chat;^mattermost$;^mattermost;(mattermost|rocket\.chat|rocketchat)
Cloud / collab;Wiki (BookStack, Wiki.js, DokuWiki, Outline);-;-;(bookstack|wikijs|wiki\.js|dokuwiki|outline)
Media;Plex;Plex Media Server;^plexmediaserver\.service$;plex
Media;Jellyfin / Emby;^(jellyfin|emby.*)$;^(jellyfin|emby);(jellyfin|emby)
Media;*arr stack (Sonarr/Radarr/Prowlarr...);^(Sonarr|Radarr|Prowlarr|Lidarr|Readarr|Bazarr);^(sonarr|radarr|prowlarr|lidarr|readarr|bazarr);(sonarr|radarr|prowlarr|lidarr|readarr|bazarr)
Media;Download client (qBittorrent/Transmission/SABnzbd);^(qbittorrent-nox|transmission-da|sabnzbd);^(qbittorrent|transmission|sabnzbd);(qbittorrent|transmission|sabnzbd|nzbget|deluge)
Smart home;Home Assistant;homeassistant;^home-assistant;home-assistant
Smart home;Node-RED / Zigbee2MQTT;node-red;^(nodered|zigbee2mqtt);(node-red|zigbee2mqtt)
Mail;Postfix;postfix/(sbin/)?master;^postfix(@-)?\.service$;postfix
Mail;Exim;^exim4?$;^exim4?\.service$;exim
Mail;Dovecot (IMAP/POP3);^dovecot$;^dovecot\.service$;dovecot
Mail;Mail suite (Mailcow/Mailu/docker-mailserver);-;-;(mailcow|mailu|docker-mailserver|mailserver)
Mail;Spam/AV filter (rspamd/SpamAssassin/ClamAV/Amavis);^(rspamd|spamd|clamd|amavisd.*)$;^(rspamd|spamassassin|spamd|clamav-daemon|amavis);(rspamd|clamav)
Mail;OpenDKIM;^opendkim$;^opendkim\.service$;-
DNS;BIND (named);^named$;^(named|bind9)\.service$;bind9
DNS;Unbound;^unbound$;^unbound\.service$;unbound
DNS;dnsmasq;^dnsmasq$;^dnsmasq\.service$;dnsmasq
DNS;Pi-hole;^pihole-FTL$;^pihole-FTL\.service$;pihole
DNS;AdGuard Home;^AdGuardHome$;^AdGuardHome;adguard
DNS;PowerDNS;^(pdns_server|pdns_recursor)$;^pdns;powerdns
DNS;CoreDNS;^coredns$;^coredns;coredns
DHCP;DHCP server (ISC/Kea);^(dhcpd|kea-dhcp4|kea-dhcp6)$;^(isc-dhcp-server|kea-dhcp|dhcpd);-
VPN;WireGuard;-;^wg-quick@;(wireguard|wg-easy)
VPN;OpenVPN;^openvpn$;^openvpn;openvpn
VPN;Tailscale / Headscale;^(tailscaled|headscale)$;^(tailscaled|headscale)\.service$;(tailscale|headscale)
VPN;ZeroTier;^zerotier-one$;^zerotier-one\.service$;zerotier
VPN;IPsec (strongSwan/Libreswan);^(charon|pluto|starter)$;^(strongswan|ipsec);strongswan
VPN;SoftEther / Netbird;^(vpnserver|netbird)$;^(softether|netbird);netbird
Remote access;OpenSSH server;^sshd$;^(sshd|ssh)\.service$;-
Remote access;xrdp / VNC;^(xrdp|Xvnc|x11vnc|vncserver)$;^(xrdp|vncserver);-
Remote access;Guacamole;-;^guacd;guacamole
Directory / auth;OpenLDAP;^slapd$;^slapd\.service$;openldap
Directory / auth;FreeIPA / 389-DS;^ns-slapd$;^(ipa|dirsrv@);freeipa
Directory / auth;Kerberos KDC;^krb5kdc$;^krb5-kdc;-
Directory / auth;Keycloak / Authentik / Authelia;keycloak;^(keycloak|authentik|authelia);(keycloak|authentik|authelia)
Directory / auth;SSSD / Winbind (domain-joined);^(sssd|winbindd)$;^(sssd|winbind)\.service$;-
Directory / auth;RADIUS (FreeRADIUS);^(freeradius|radiusd)$;^(freeradius|radiusd);freeradius
Secrets;HashiCorp Vault;^vault$;^vault\.service$;(^|/)vault(:|$)
Containers;Docker;^dockerd$;^docker\.service$;-
Containers;containerd;^containerd$;^containerd\.service$;-
Containers;Podman;^podman$;^podman;-
Containers;LXD / Incus;^(lxd|incusd)$;^(snap\.lxd\.daemon|lxd|incus)\.service$;-
Containers;LXC;^lxc-start$;^lxc\.service$;-
Containers;Portainer;-;-;portainer
Orchestration;Kubernetes (kubelet);^kubelet$;^kubelet\.service$;-
Orchestration;k3s / k0s / RKE2 / MicroK8s;^(k3s|k3s-server|k3s-agent|k0s|rke2)$;^(k3s|k3s-agent|k0scontroller|k0sworker|rke2-server|rke2-agent|snap\.microk8s);-
Orchestration;Nomad / Consul;^(nomad|consul)$;^(nomad|consul)\.service$;(nomad|consul)
Orchestration;etcd;^etcd$;^etcd\.service$;etcd
Virtualization;KVM / libvirt;^(libvirtd|virtqemud)$;^(libvirtd|virtqemud)\.service$;-
Virtualization;QEMU virtual machines;^qemu-(system|kvm);-;-
Virtualization;Proxmox VE;^pve(daemon|proxy);^pve(daemon|proxy|-cluster)\.service$;-
Virtualization;Xen;^xenstored$;^xen;-
Virtualization;VirtualBox;^VBoxSVC$;^vboxdrv;-
Storage;ZFS (zed);^zed$;^zfs-zed\.service$;-
Storage;Ceph;^ceph-(mon|osd|mgr|mds)$;^ceph;ceph
Storage;GlusterFS;^glusterfsd?$;^glusterd\.service$;gluster
Storage;DRBD;-;^drbd;-
Storage;Software RAID monitor (mdadm);^mdadm$;^mdmonitor;-
Storage;TrueNAS / OpenMediaVault;^(middlewared|omv-engined);^(middlewared|openmediavault);-
Backup;Bacula / Bareos;^(bacula|bareos)-(dir|sd|fd)$;^(bacula|bareos);(bacula|bareos)
Backup;Proxmox Backup Server;^proxmox-backup;^proxmox-backup;-
Backup;Veeam agent;^veeamservice$;^veeamservice;-
Backup;restic / borg / UrBackup / Duplicati;^(restic|borg|urbackupsrv|duplicati.*)$;^(urbackupsrv|duplicati);(restic|borg|urbackup|duplicati|kopia)
Monitoring;Prometheus;^prometheus$;^prometheus\.service$;prom/prometheus
Monitoring;Grafana;^grafana(-server)?$;^grafana-server\.service$;grafana/grafana
Monitoring;Exporters (node_exporter etc.);_exporter$;_exporter;exporter
Monitoring;Zabbix;^zabbix_(server|agentd|agent2|proxy)$;^zabbix;zabbix
Monitoring;Netdata;^netdata$;^netdata\.service$;netdata
Monitoring;Nagios / Icinga / Checkmk;^(nagios|icinga2|nrpe)$;^(nagios|icinga2|nagios-nrpe|check-mk);(nagios|icinga|checkmk)
Monitoring;Uptime Kuma / Gatus;-;-;(uptime-kuma|gatus)
Monitoring;Loki / Promtail / Alloy;^(loki|promtail|alloy)$;^(loki|promtail|alloy);(loki|promtail|alloy)
Monitoring;Telegraf / collectd;^(telegraf|collectd)$;^(telegraf|collectd);telegraf
Monitoring;Wazuh / OSSEC;^wazuh;^wazuh;wazuh
Logging;Graylog / ELK (Logstash, Kibana);logstash;^(graylog|logstash|kibana);(graylog|logstash|kibana)
Logging;Central syslog (rsyslog/syslog-ng);^(rsyslogd|syslog-ng)$;^(rsyslog|syslog-ng)\.service$;-
Dev / CI;GitLab;^(gitlab-|puma).*gitlab;^gitlab;gitlab
Dev / CI;Gitea / Forgejo / Gogs;^(gitea|forgejo|gogs)$;^(gitea|forgejo|gogs);(gitea|forgejo|gogs)
Dev / CI;Jenkins;jenkins\.war;^jenkins\.service$;jenkins
Dev / CI;CI runner (GitLab/GitHub/Woodpecker/Drone);^(gitlab-runner|Runner\.Listener|woodpecker|drone);^(gitlab-runner|actions\.runner);(gitlab-runner|actions-runner|woodpecker|drone)
Dev / CI;Artifact registry (Nexus/Artifactory/Harbor/Registry);(nexus|artifactory);^(nexus|artifactory);(nexus|artifactory|harbor|(^|/)registry(:|$))
Dev / CI;SonarQube;sonar;^sonarqube;sonarqube
Print / misc;CUPS print server;^cupsd$;^cups\.service$;cups
Print / misc;Avahi (mDNS);^avahi-daemon$;^avahi-daemon\.service$;-
Time;NTP server (chrony/ntpd);^(chronyd|ntpd)$;^(chrony|chronyd|ntp|ntpsec)\.service$;-
Security;Fail2ban;fail2ban-server;^fail2ban\.service$;fail2ban
Security;CrowdSec;^crowdsec$;^crowdsec;crowdsec
Security;Suricata / Snort;^(suricata|snort)$;^(suricata|snort);(suricata|snort)
Security;Antivirus / EDR agent;^(falcon-sensor|mdatp|wdavdaemon|sentinelone|SentinelAgent|ds_agent|sophos.*)$;^(falcon-sensor|mdatp|sentinelone|ds_agent|sophos);-
Management;Webmin / Cockpit;^(miniserv\.pl|cockpit-ws)$;^(webmin|cockpit);(webmin|cockpit)
Management;Config mgmt agent (Puppet/Salt/Chef);^(puppet|salt-minion|salt-master|chef-client);^(puppet|salt-minion|salt-master|chef-client);-
Management;Cloud agent (AWS SSM/Azure/GCE/qemu-guest);^(amazon-ssm-agent|waagent|google_guest_ag|qemu-ga);^(amazon-ssm-agent|snap\.amazon-ssm-agent|walinuxagent|waagent|google-guest-agent|qemu-guest-agent);-
Management;VMware tools / open-vm-tools;^vmtoolsd$;^(open-vm-tools|vmtoolsd);-
Game server;Minecraft / Steam game servers;(minecraft|paper.*\.jar|spigot|srcds|valheim);^(minecraft|srcds);(minecraft|valheim)
EOF
)

# =============================================================================
#  Data collection
# =============================================================================

# All processes: "pid<TAB>comm<TAB>cmdline". Uses /proc so it works without ps.
PROCS=""
collect_procs() {
  local p comm cmd
  for p in /proc/[0-9]*; do
    [ -r "$p/comm" ] || continue
    comm=$(cat "$p/comm" 2>/dev/null) || continue
    cmd=$(tr '\0' ' ' < "$p/cmdline" 2>/dev/null | cut -c1-300)
    # skip kernel threads (empty cmdline), except a few interesting ones
    if [ -z "$cmd" ]; then
      case "$comm" in nfsd|iscsi_ttx|target_completi|kworker*) ;; *) continue ;; esac
      [ "${comm#kworker}" != "$comm" ] && continue
    fi
    printf '%s\t%s\t%s\n' "${p#/proc/}" "$comm" "$cmd"
  done
}

# Active systemd units (services + sockets + templated)
UNITS=""
collect_units() {
  have systemctl && [ -d /run/systemd/system ] || return 0
  t systemctl list-units --type=service,socket --state=running,listening \
      --no-legend --no-pager --plain 2>/dev/null | awk '{print $1}'
}

# Listening sockets: "proto<TAB>local addr<TAB>process info"
LISTEN=""
collect_listen() {
  if have ss; then
    ss -H -tulpn 2>/dev/null | awk '{
      proc=""; for (i=7;i<=NF;i++) proc=proc $i " ";
      print $1 "\t" $5 "\t" proc }'
  elif have netstat; then
    netstat -tulpn 2>/dev/null | awk 'NR>2 && ($1 ~ /^(tcp|udp)/) {
      if ($1 ~ /^tcp/ && $6 != "LISTEN") next;
      print $1 "\t" $4 "\t" ($NF ~ /\// ? $NF : "") }'
  else
    # Fallback: parse /proc/net/tcp (no process names available)
    local h
    awk 'NR>1 && $4=="0A" { split($2,a,":"); print a[2] }' /proc/net/tcp /proc/net/tcp6 2>/dev/null \
      | sort -u | while read -r h; do printf 'tcp\t*:%d\t\n' "$((16#$h))"; done
  fi
}

# Containers: "runtime<TAB>name<TAB>image<TAB>status<TAB>ports"
CONTAINERS=""
collect_containers() {
  local rt
  for rt in docker podman nerdctl; do
    have "$rt" || continue
    [ "$rt" = nerdctl ] && [ "$IS_ROOT" = 0 ] && continue
    t "$rt" ps --format '{{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}' 2>/dev/null \
      | sed "s/^/$rt\t/"
  done
}


# =============================================================================
#  Report sections
# =============================================================================

report_header() {
  printf '%s%s' "$B" "$MAG"
  cat <<'EOF'
  ┌──────────────────────────────────────────────────────────────┐
  │                 SERVER INSPECTION REPORT                     │
  └──────────────────────────────────────────────────────────────┘
EOF
  printf '%s' "$R"
  kv "Host" "$(hostname -f 2>/dev/null || cat /proc/sys/kernel/hostname)"
  kv "Generated" "$(date '+%Y-%m-%d %H:%M:%S %Z')"
  kv "Script" "server-inspect.sh v$VERSION"
  if [ "$IS_ROOT" = 0 ]; then
    warn "Not running as root: some details (process owners of ports,"
    warn "containers, config files) will be missing. Re-run with sudo."
  fi
}

report_system() {
  section "SYSTEM"
  local os="unknown" kernel arch virt uptime_s cpu cores mem load
  if [ -r /etc/os-release ]; then
    # shellcheck disable=SC1091
    os=$(. /etc/os-release && echo "${PRETTY_NAME:-$NAME $VERSION}")
  elif [ -r /etc/redhat-release ]; then os=$(cat /etc/redhat-release)
  fi
  kernel=$(uname -r); arch=$(uname -m)
  kv "OS" "$os"
  kv "Kernel" "$kernel ($arch)"

  virt=""
  if have systemd-detect-virt; then
    virt=$(systemd-detect-virt 2>/dev/null); [ -z "$virt" ] && virt="none"
  fi
  [ -z "$virt" ] && grep -q hypervisor /proc/cpuinfo 2>/dev/null && virt="vm (unknown hypervisor)"
  [ -f /.dockerenv ] && virt="docker container"
  [ "$virt" = "none" ] && virt="bare metal"
  local vendor product
  vendor=$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null)
  product=$(cat /sys/class/dmi/id/product_name 2>/dev/null)
  kv "Machine" "${virt:-unknown}${vendor:+ — $vendor}${product:+ $product}"

  uptime_s=$(cut -d. -f1 /proc/uptime 2>/dev/null)
  [ -n "$uptime_s" ] && kv "Uptime" "$((uptime_s/86400))d $((uptime_s%86400/3600))h $((uptime_s%3600/60))m"

  cpu=$(grep -m1 'model name' /proc/cpuinfo 2>/dev/null | cut -d: -f2- | sed 's/^ *//')
  cores=$(grep -c '^processor' /proc/cpuinfo 2>/dev/null)
  kv "CPU" "${cpu:-unknown} (${cores} threads)"
  load=$(cut -d' ' -f1-3 /proc/loadavg 2>/dev/null)
  kv "Load average" "$load"
  mem=$(awk '/MemTotal/{t=$2}/MemAvailable/{a=$2}/SwapTotal/{s=$2}
    END{printf "%.1f GiB total, %.1f GiB available, swap %.1f GiB", t/1048576, a/1048576, s/1048576}' /proc/meminfo)
  kv "Memory" "$mem"

  # Network
  if have ip; then
    local ips
    ips=$(ip -o addr show scope global 2>/dev/null | awk '{print $2": "$4}' | paste -sd ',' - | sed 's/,/, /g')
    kv "IP addresses" "${ips:-none}"
    kv "Default route" "$(ip route show default 2>/dev/null | awk '{print $3 " via " $5; exit}')"
  fi
  [ -r /etc/resolv.conf ] && kv "DNS resolvers" "$(awk '/^nameserver/{print $2}' /etc/resolv.conf | paste -sd ' ' -)"

  # Packages
  if [ "$QUICK" = 0 ]; then
    local pk=""
    have dpkg-query && pk="$pk $(dpkg-query -f '.\n' -W 2>/dev/null | wc -l) deb"
    have rpm && pk="$pk $(rpm -qa 2>/dev/null | wc -l) rpm"
    have apk && pk="$pk $(apk info 2>/dev/null | wc -l) apk"
    have pacman && pk="$pk $(pacman -Q 2>/dev/null | wc -l) pacman"
    have snap && pk="$pk $(snap list 2>/dev/null | tail -n +2 | wc -l) snap"
    have flatpak && pk="$pk $(flatpak list 2>/dev/null | wc -l) flatpak"
    [ -n "$pk" ] && kv "Packages" "${pk# }"
  fi
  if [ -f /var/run/reboot-required ]; then warn "A reboot is pending (/var/run/reboot-required)"; fi

  # Users who can log in
  local users
  users=$(awk -F: '$3>=1000 && $3<65000 && $7 !~ /(nologin|false)$/ {print $1}' /etc/passwd | paste -sd ' ' -)
  kv "Login users" "${users:-none (besides root)}"
}

report_disks() {
  section "DISKS & STORAGE"
  sub "Filesystems"
  df -hPT -x tmpfs -x devtmpfs -x squashfs -x overlay -x efivarfs 2>/dev/null \
    | awk 'NR==1 || $1 !~ /^(none|udev|shm)$/' | indent
  if have lsblk; then
    sub "Block devices"
    lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT -e 7 2>/dev/null | indent
  fi
  if [ -r /proc/mdstat ] && grep -q '^md' /proc/mdstat; then
    sub "Software RAID (mdadm)"; grep -A1 '^md' /proc/mdstat | indent
    found "Storage" "Software RAID (mdadm)" "$(grep -c '^md' /proc/mdstat) array(s)"
  fi
  if have zpool && [ -n "$(zpool list -H 2>/dev/null)" ]; then
    sub "ZFS pools"; zpool list 2>/dev/null | indent
    found "Storage" "ZFS pools" "$(zpool list -H -o name 2>/dev/null | paste -sd ' ' -)"
  fi
  if have pvs && [ "$IS_ROOT" = 1 ] && [ -n "$(pvs --noheadings 2>/dev/null)" ]; then
    sub "LVM volume groups"; vgs 2>/dev/null | indent
  fi
  local netfs
  netfs=$(awk '$3 ~ /^(nfs|nfs4|cifs|smb3|smbfs|fuse\.sshfs|glusterfs|ceph|fuse\.rclone|9p|davfs)$/ {print "  " $3 "  " $1 " -> " $2}' /proc/mounts)
  if [ -n "$netfs" ]; then
    sub "Network filesystems mounted (this server is a CLIENT of)"
    echo "$netfs" | indent
  fi
}

report_listening() {
  section "LISTENING PORTS (what the network can talk to)"
  if [ -z "$LISTEN" ]; then note "No listening sockets found (or no ss/netstat)."; return; fi
  printf '  %s%-5s %-32s %s%s\n' "$B" "PROTO" "ADDRESS:PORT" "PROCESS" "$R"
  echo "$LISTEN" | awk -F'\t' '{n=$2; sub(/.*:/,"",n); print n "\t" $0}' | sort -n -u | cut -f2- \
  | while IFS=$'\t' read -r proto addr proc; do
    proc=$(grep -oE '"[^"]+",pid=[0-9]+' <<<"$proc" | sed -E 's/"([^"]+)",pid=([0-9]+)/\1(\2)/' | sort -u | paste -sd ' ' -)
    local scope=""
    case "$addr" in
      127.*|\[::1\]*|::1:*) scope="${D}local only${R}" ;;
      0.0.0.0:*|\*:*|\[::\]:*|:::*) scope="${YEL}all interfaces${R}" ;;
    esac
    printf '  %-5s %-32s %s %s\n' "$proto" "$addr" "${proc:-?}" "$scope"
  done
}

report_containers() {
  section "CONTAINERS & VIRTUAL MACHINES"
  local any=0
  if [ -n "$CONTAINERS" ]; then
    any=1
    sub "Running containers"
    printf '    %s%-8s %-28s %-45s %s%s\n' "$B" "RUNTIME" "NAME" "IMAGE" "PORTS" "$R"
    echo "$CONTAINERS" | while IFS=$'\t' read -r rt name image _ ports; do
      ports=$(sed -E 's/(0\.0\.0\.0|\[::\]|:::)://g' <<<"$ports" | tr ',' '\n' | sed 's/^ *//' | sort -u | paste -sd ',' - | cut -c1-60)
      printf '    %-8s %-28s %-45s %s\n' "$rt" "${name:0:28}" "${image:0:45}" "$ports"
    done
    # Compose projects
    if have docker; then
      local projects
      projects=$(t docker ps --format '{{.Label "com.docker.compose.project"}}|{{.Label "com.docker.compose.project.working_dir"}}' 2>/dev/null | grep -v '^|$' | sort -u)
      if [ -n "$projects" ]; then
        sub "Docker Compose projects"
        echo "$projects" | awk -F'|' '{printf "    %-25s %s\n", $1, $2}'
      fi
    fi
  fi
  if have docker && [ "$IS_ROOT" = 1 ]; then
    local stopped
    stopped=$(t docker ps -a --filter status=exited --format '{{.Names}} ({{.Image}})' 2>/dev/null | head -20)
    [ -n "$stopped" ] && { any=1; sub "Stopped Docker containers"; echo "$stopped" | indent; }
    if [ "$(t docker info --format '{{.Swarm.LocalNodeState}}' 2>/dev/null)" = "active" ]; then
      found "Orchestration" "Docker Swarm" "this node is part of a swarm"
      sub "Docker Swarm services"; t docker service ls 2>/dev/null | indent
    fi
  fi
  for cli in incus lxc; do
    if have "$cli" && [ "$IS_ROOT" = 1 ]; then
      local out
      out=$(t "$cli" list --format csv -c nst4 2>/dev/null)
      [ -n "$out" ] && { any=1; sub "$cli instances (name,state,type,ipv4)"; echo "$out" | indent; }
      break
    fi
  done
  if have lxc-ls && [ "$IS_ROOT" = 1 ]; then
    local out; out=$(lxc-ls -f 2>/dev/null)
    [ -n "$out" ] && [ "$(echo "$out" | wc -l)" -gt 1 ] && { any=1; sub "LXC containers"; echo "$out" | indent; }
  fi
  if have pct && [ "$IS_ROOT" = 1 ]; then
    any=1; sub "Proxmox containers (pct)"; t pct list 2>/dev/null | indent
  fi
  if have qm && [ "$IS_ROOT" = 1 ]; then
    any=1; sub "Proxmox VMs (qm)"; t qm list 2>/dev/null | indent
  elif have virsh && [ "$IS_ROOT" = 1 ]; then
    local out; out=$(t virsh list --all 2>/dev/null)
    [ -n "$out" ] && { any=1; sub "libvirt VMs"; echo "$out" | indent; }
  fi
  if have kubectl; then
    local out; out=$(t kubectl get pods -A --no-headers 2>/dev/null | head -50)
    [ -n "$out" ] && { any=1; sub "Kubernetes pods (first 50)"; echo "$out" | awk '{printf "%-20s %-50s %s\n",$1,$2,$4}' | indent; }
  fi
  if have snap; then
    local out; out=$(snap services 2>/dev/null | awk 'NR>1 && $3=="active"{print $1}')
    [ -n "$out" ] && { any=1; sub "Active snap services"; echo "$out" | indent; }
  fi
  [ "$any" = 0 ] && note "No containers or VMs found."
}

report_shares() {
  section "FILE SHARES"
  local any=0
  # Samba
  if [ -r /etc/samba/smb.conf ]; then
    local shares
    if have testparm; then
      shares=$(testparm -s 2>/dev/null | awk '
        /^\[/ { if (n) print n "  " p; n=$0; p=""; next }
        /^[ \t]*path *=/ { sub(/^[ \t]*path *= */,""); p=$0 }
        END { if (n) print n "  " p }' | grep -vE '^\[(global|printers|print\$)\]')
    else
      shares=$(grep -E '^\s*\[' /etc/samba/smb.conf | grep -viE '\[(global|printers|print\$)\]')
    fi
    if [ -n "$shares" ]; then
      any=1; sub "Samba (SMB) shares"; echo "$shares" | indent
    fi
  fi
  # NFS
  local exports=""
  if have exportfs && [ "$IS_ROOT" = 1 ]; then exports=$(exportfs -v 2>/dev/null); fi
  [ -z "$exports" ] && [ -r /etc/exports ] && exports=$(grep -vE '^\s*(#|$)' /etc/exports; cat /etc/exports.d/*.exports 2>/dev/null | grep -vE '^\s*(#|$)')
  if [ -n "$exports" ]; then any=1; sub "NFS exports"; echo "$exports" | indent; fi
  # FTP
  for f in /etc/vsftpd.conf /etc/vsftpd/vsftpd.conf; do
    [ -r "$f" ] && { any=1; sub "vsftpd config ($f)"; grep -E '^(anonymous_enable|local_enable|write_enable|ssl_enable|local_root|anon_root)' "$f" | indent; }
  done
  # iSCSI
  if have targetcli && [ "$IS_ROOT" = 1 ]; then
    local out; out=$(t targetcli ls /iscsi 2>/dev/null)
    [ -n "$out" ] && [ "$(echo "$out" | wc -l)" -gt 1 ] && { any=1; sub "iSCSI targets"; echo "$out" | indent; }
  fi
  [ "$any" = 0 ] && note "No SMB, NFS, FTP or iSCSI shares configured."
}

report_websites() {
  [ "$QUICK" = 1 ] && return
  local out=""
  # nginx: server_name lines in enabled configs
  if have nginx && [ "$IS_ROOT" = 1 ]; then
    out=$(nginx -T 2>/dev/null | grep -E '^\s*server_name\s' | sed -E 's/^\s*server_name\s+//; s/;.*$//' | tr ' ' '\n' | grep -vE '^(_|localhost|)$' | sort -u | paste -sd ' ' -)
    [ -n "$out" ] && { section "WEBSITES / VIRTUAL HOSTS"; sub "nginx server names"; echo "$out" | fold -s -w 90 | indent; }
  fi
  local ap=""
  for c in apache2ctl apachectl httpd; do
    if have "$c" && [ "$IS_ROOT" = 1 ]; then ap=$("$c" -S 2>&1 | grep -E 'namevhost|port [0-9]+ ' | sed 's/^ *//'); break; fi
  done
  if [ -n "$ap" ]; then
    [ -z "$out" ] && section "WEBSITES / VIRTUAL HOSTS"
    sub "Apache virtual hosts"; echo "$ap" | indent
    out=1
  fi
  if [ -r /etc/caddy/Caddyfile ]; then
    local cd; cd=$(grep -E '^[^#[:space:]].*\{' /etc/caddy/Caddyfile | sed 's/ *{.*//' | grep -v '^(')
    if [ -n "$cd" ]; then
      [ -z "$out" ] && section "WEBSITES / VIRTUAL HOSTS"
      sub "Caddy sites"; echo "$cd" | indent
    fi
  fi
  # TLS certificates from Let's Encrypt
  if [ -d /etc/letsencrypt/live ] && [ "$IS_ROOT" = 1 ]; then
    local certs=""
    for d in /etc/letsencrypt/live/*/; do
      [ -f "$d/cert.pem" ] || continue
      local end; end=$(openssl x509 -enddate -noout -in "$d/cert.pem" 2>/dev/null | cut -d= -f2)
      certs="$certs$(basename "$d")  (expires $end)"$'\n'
    done
    [ -n "$certs" ] && { sub "Let's Encrypt certificates"; printf '%s' "$certs" | indent; }
  fi
}

report_security() {
  section "FIREWALL & SECURITY"
  local fw=0
  if have ufw && [ "$IS_ROOT" = 1 ]; then
    local s; s=$(ufw status 2>/dev/null)
    kv "ufw" "$(head -1 <<<"$s" | cut -d: -f2 | sed 's/^ *//')"
    grep -q active <<<"$s" && grep -vE '^(Status|To|--|$)' <<<"$s" | head -30 | indent
    fw=1
  fi
  if have firewall-cmd && firewall-cmd --state >/dev/null 2>&1; then
    kv "firewalld" "running — zone $(firewall-cmd --get-default-zone 2>/dev/null): $(firewall-cmd --list-services 2>/dev/null) $(firewall-cmd --list-ports 2>/dev/null)"
    fw=1
  fi
  if have nft && [ "$IS_ROOT" = 1 ]; then
    local n; n=$(nft list ruleset 2>/dev/null | grep -cE '^\s+(ip|tcp|udp|iif|oif|ct|meta|counter|jump|accept|drop|reject)')
    kv "nftables" "${n:-0} rules loaded"; fw=1
  elif have iptables && [ "$IS_ROOT" = 1 ]; then
    kv "iptables" "$(iptables -S 2>/dev/null | grep -c '^-A') rules"; fw=1
  fi
  [ "$fw" = 0 ] && note "Firewall status not readable (need root) or no firewall tool installed."
  if [ -r /etc/ssh/sshd_config ]; then
    local root pw port
    root=$(sshd -T 2>/dev/null | awk '/^permitrootlogin/{print $2}')
    pw=$(sshd -T 2>/dev/null | awk '/^passwordauthentication/{print $2}')
    port=$(sshd -T 2>/dev/null | awk '/^port /{print $2}' | paste -sd ' ' -)
    [ -n "$root" ] && kv "SSH" "port $port, root login: $root, password auth: $pw"
  fi
  if have getenforce; then kv "SELinux" "$(getenforce 2>/dev/null)"; fi
  if have aa-status && [ "$IS_ROOT" = 1 ]; then kv "AppArmor" "$(aa-status --enabled 2>/dev/null && echo enabled || echo disabled)"; fi
  # pending updates
  if [ "$QUICK" = 0 ]; then
    if have apt-get; then
      local u; u=$(apt-get -s -o Debug::NoLocking=1 upgrade 2>/dev/null | grep -c '^Inst')
      kv "Pending updates" "$u (apt, from local package lists)"
    elif have dnf && [ "$IS_ROOT" = 1 ]; then
      kv "Pending updates" "$(t dnf -q --cacheonly check-update 2>/dev/null | grep -c '\.')"
    fi
  fi
}

report_scheduled() {
  section "SCHEDULED JOBS"
  local any=0
  if [ "$IS_ROOT" = 1 ]; then
    local cr
    cr=$( { grep -hvE '^\s*(#|$|[A-Z_]+=)' /etc/crontab /etc/cron.d/* 2>/dev/null
            for f in /var/spool/cron/crontabs/* /var/spool/cron/*; do
              [ -f "$f" ] && grep -vE '^\s*(#|$|[A-Z_]+=)' "$f" 2>/dev/null | sed "s|^|$(basename "$f"): |"
            done; } | grep -vE 'run-parts|e2scrub|popularity-contest|sa1|debian-sa1' | head -40)
    [ -n "$cr" ] && { any=1; sub "Cron jobs"; echo "$cr" | cut -c1-140 | indent; }
  fi
  if have systemctl && [ -d /run/systemd/system ]; then
    local tm
    tm=$(systemctl list-timers --all --no-legend --no-pager 2>/dev/null | grep -oE '[a-zA-Z0-9@._-]+\.timer' \
        | grep -vE '^(apt-|dpkg-|e2scrub|fstrim|logrotate|man-db|motd-news|systemd-|fwupd|snapd|ua-|update-notifier|sysstat|plocate|mlocate|dnf-makecache|unbound-anchor|phpsessionclean|apport|certbot|anacron|raid-check|mdcheck|mdmonitor-oneshot)' \
        | paste -sd ' ' -)
    [ -n "$tm" ] && { any=1; sub "Non-standard systemd timers"; echo "$tm" | fold -s -w 90 | indent; }
  fi
  [ "$any" = 0 ] && note "No custom cron jobs or timers found."
  [ "$IS_ROOT" = 0 ] && note "(cron tables need root)"
}

# Match everything against the catalog and record findings
detect_services() {
  local cat_ name preg ureg ireg ev pids hits ports
  while IFS=';' read -r cat_ name preg ureg ireg; do
    [ -z "$cat_" ] && continue
    ev=""
    # 1) processes
    if [ "$preg" != "-" ]; then
      hits=$(RE="$preg" awk -F'\t' 'BEGIN{re=tolower(ENVIRON["RE"])} (tolower($2) ~ re || tolower($3) ~ re) {print $1 "\t" $2}' <<<"$PROCS" 2>/dev/null)
      if [ -n "$hits" ]; then
        pids=$(cut -f1 <<<"$hits" | paste -sd '|' -)
        local n; n=$(wc -l <<<"$hits")
        ports=$(RE="pid=($pids)," awk -F'\t' '$3 ~ ENVIRON["RE"] {print $2}' <<<"$LISTEN" | sed -E 's/.*:([0-9]+)$/\1/' | sort -nu | paste -sd ',' -)
        ev="process $(cut -f2 <<<"$hits" | sort -u | head -3 | paste -sd '/' -) ×$n${ports:+, ports $ports}"
      fi
    fi
    # 2) systemd units
    if [ "$ureg" != "-" ] && [ -n "$UNITS" ]; then
      hits=$(grep -Ei -- "$ureg" <<<"$UNITS" | head -3 | paste -sd ' ' -)
      [ -n "$hits" ] && ev="${ev:+$ev; }unit $hits"
    fi
    # 3) containers
    if [ "$ireg" != "-" ] && [ -n "$CONTAINERS" ]; then
      hits=$(RE="$ireg" awk -F'\t' 'BEGIN{re=tolower(ENVIRON["RE"])} tolower($3) ~ re {print $2 " (" $3 ")"}' <<<"$CONTAINERS" | head -3 | paste -sd ',' -)
      [ -n "$hits" ] && ev="${ev:+$ev; }container $hits"
    fi
    [ -n "$ev" ] && found "$cat_" "$name" "$ev"
  done <<<"$CATALOG"

  # Things that need special checks
  if have wg && [ "$IS_ROOT" = 1 ]; then
    local wgi; wgi=$(wg show interfaces 2>/dev/null)
    [ -n "$wgi" ] && found "VPN" "WireGuard" "interfaces: $wgi"
  elif ip link show type wireguard 2>/dev/null | grep -q .; then
    found "VPN" "WireGuard" "interfaces: $(ip -o link show type wireguard | awk -F': ' '{print $2}' | paste -sd ' ' -)"
  fi
  # Nextcloud installed directly on the host (not in a container)
  local nc
  for nc in /var/www/nextcloud /var/www/html/nextcloud /var/www/html /usr/share/nextcloud /srv/nextcloud /opt/nextcloud /snap/nextcloud/current; do
    if [ -f "$nc/occ" ] && [ -f "$nc/version.php" ]; then
      found "Cloud / collab" "Nextcloud (host install)" "$nc, version $(grep -oE "OC_VersionString = '[^']+'" "$nc/version.php" | cut -d"'" -f2)"
    fi
  done
  [ -d /snap/nextcloud ] && found "Cloud / collab" "Nextcloud (snap)" "/snap/nextcloud"
  # WordPress on host
  if [ "$QUICK" = 0 ]; then
    local wp
    wp=$(find /var/www /srv /home -maxdepth 4 -name wp-config.php 2>/dev/null | head -5 | xargs -r -n1 dirname | paste -sd ' ' -)
    [ -n "$wp" ] && found "Cloud / collab" "WordPress (host install)" "$wp"
  fi
  # Shares give extra evidence
  [ -r /etc/exports ] && grep -qvE '^\s*(#|$)' /etc/exports && ! printf '%s\n' "${FOUND[@]}" | grep -q '|NFS server|' &&
    found "File sharing" "NFS server" "exports configured in /etc/exports (service may be stopped)"
}

report_summary() {
  section "SUMMARY — DETECTED SERVER SOFTWARE"
  if [ ${#FOUND[@]} -eq 0 ]; then note "Nothing recognised."; return; fi
  local last=""
  printf '%s\n' "${FOUND[@]}" | sort -t'|' -k1,1 -k2,2 -u | while IFS='|' read -r c n e; do
    if [ "$c" != "$last" ]; then printf '\n  %s%s%s\n' "$B$GRN" "$c" "$R"; last="$c"; fi
    printf '    %s✔%s %-34s %s%s%s\n' "$GRN" "$R" "$n" "$D" "$e" "$R"
  done

  # Listening ports that no catalog entry explains
  section "UNRECOGNISED LISTENERS (worth a look)"
  local known_pids=""
  known_pids=$(printf '%s\n' "${FOUND[@]}" | grep -oE 'process [^ ]+' | sed 's/process //' | tr '/' '\n' | sort -u)
  local unknown
  unknown=$(echo "$LISTEN" | while IFS=$'\t' read -r proto addr proc; do
      local pn; pn=$(grep -oE '"[^"]+"' <<<"$proc" | head -1 | tr -d '"')
      [ -z "$pn" ] && { echo "  $proto $addr (process unknown${NONROOT_HINT})"; continue; }
      grep -qxF "$pn" <<<"$known_pids" && continue
      case "$pn" in systemd|systemd-resolve|systemd-network|systemd-timesyn|init|sshd|docker-proxy|rootlessport|conmon|containerd|dhclient|dhcpcd|NetworkManager|cupsd|avahi-daemon|chronyd|rpcbind|rpc.statd|master|kubelet|kube-proxy) continue ;; esac
      echo "  $proto $addr  ->  $pn"
    done | sort -u)
  if [ -n "$unknown" ]; then echo "$unknown" | indent; else note "None — every listening port is accounted for."; fi
}

report_custom_services() {
  # Non-distribution systemd services: unit files in /etc/systemd/system that aren't symlinks
  have systemctl || return
  local custom
  custom=$(find /etc/systemd/system -maxdepth 1 -type f -name '*.service' -printf '%f\n' 2>/dev/null | sort)
  [ -z "$custom" ] && return
  section "CUSTOM SYSTEMD SERVICES (written by an admin)"
  local u st
  for u in $custom; do
    st=$(systemctl is-active "$u" 2>/dev/null)
    printf '    %-40s %s\n' "$u" "$st"
  done
}

# =============================================================================
#  Main
# =============================================================================
PROCS=$(collect_procs)
UNITS=$(collect_units)
LISTEN=$(collect_listen)
CONTAINERS=$(collect_containers)

main() {
report_header
report_system
report_disks
report_listening
report_containers
report_shares
report_websites
report_security
report_scheduled
report_custom_services
detect_services
report_summary
printf '\n%sDone.%s Read-only inspection — nothing on this server was changed.\n' "$D" "$R"
}

if [ -n "$OUTFILE" ]; then
  main 2>&1 | tee "$OUTFILE"
  sed -i 's/\x1B\[[0-9;]*[mK]//g' "$OUTFILE"
  printf 'Report saved to %s\n' "$OUTFILE"
else
  main
fi
exit 0
