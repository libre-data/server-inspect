#!/usr/bin/env bash
# =============================================================================
#  server-inspect.sh — find out what a Linux server is and what it is running
# -----------------------------------------------------------------------------
#  Read-only: it looks, it never changes anything. Run as root for the full
#  picture. Usage: sudo bash server-inspect.sh [options]   (see --help)
#  https://github.com/libre-data/server-inspect
# =============================================================================

if [ -z "${BASH_VERSION:-}" ]; then
  echo "This script needs bash. Run it with: bash server-inspect.sh  (or: curl ... | sudo bash)" >&2
  exit 1
fi
if [ "${BASH_VERSINFO[0]}" -lt 4 ]; then echo "This script needs bash 4 or newer." >&2; exit 1; fi
set -o pipefail
export LC_ALL=C
PATH="$PATH:/usr/sbin:/sbin:/usr/local/sbin:/usr/local/bin:/snap/bin"

VERSION="2.1.0"
COLOR=1; QUICK=0; OUTFILE=""; JSON=0; NOLOGIN=0; VERBOSE=0

usage() {
  cat <<'EOF'
server-inspect.sh — read-only inventory of a Linux server and the services it runs

Usage: sudo bash server-inspect.sh [options]
       curl -fsSL <url>/server-inspect.sh | sudo bash -s -- [options]

  -o, --output FILE   also save the text report (no colors) to FILE
  -j, --json          print the result as JSON instead of text (for fleet.sh, jq, ...)
  -n, --no-color      no colored output
  -v, --verbose       in the summary, also show how each program was detected
  -q, --quick         skip slower checks (packages, updates, SMART, WordPress search)
      --no-login      don't log in to databases and don't run commands inside
                      containers (skips database lists and container app versions)
  -h, --help          show this help
EOF
  exit 0
}

while [ $# -gt 0 ]; do
  case "$1" in
    -o|--output)   OUTFILE="${2:-}"; shift ;;
    -j|--json)     JSON=1 ;;
    -n|--no-color) COLOR=0 ;;
    -q|--quick)    QUICK=1 ;;
    -v|--verbose)  VERBOSE=1 ;;
    --no-login)    NOLOGIN=1 ;;
    -h|--help)     usage ;;
    *) echo "Unknown option: $1 (try --help)" >&2; exit 2 ;;
  esac
  shift
done

[ -t 1 ] || COLOR=0
[ -n "${NO_COLOR:-}" ] && COLOR=0
[ "$JSON" = 1 ] && COLOR=0
if [ "$COLOR" = 1 ]; then
  B=$'\e[1m'; D=$'\e[2m'; R=$'\e[0m'; RED=$'\e[31m'; GRN=$'\e[32m'
  YEL=$'\e[33m'; BLU=$'\e[34m'; MAG=$'\e[35m'; CYN=$'\e[36m'
else
  B=""; D=""; R=""; RED=""; GRN=""; YEL=""; BLU=""; MAG=""; CYN=""
fi

IS_ROOT=0; NONROOT_HINT=" — run as root to see it"
[ "$(id -u)" = 0 ] && { IS_ROOT=1; NONROOT_HINT=""; }
NOW=$(date +%s)

# ---------------------------------------------------------------- helpers ---
have()    { command -v "$1" >/dev/null 2>&1; }
t()       { if have timeout; then timeout 10 "$@"; else "$@"; fi; }   # never hang on a dead daemon
indent()  { sed 's/^/    /'; }
note()    { printf '  %s%s%s\n' "$D" "$1" "$R"; }
warn()    { printf '  %s! %s%s\n' "$YEL" "$1" "$R"; }
sub()     { printf '%s%s▸ %s%s\n' "$B" "$CYN" "$1" "$R"; }
CUR_SECTION=""
section() {
  CUR_SECTION="$1"
  local n=$((60 - ${#1})); [ $n -lt 3 ] && n=3
  printf '\n%s%s━━ %s %s%s\n' "$B" "$BLU" "$1" "$(printf '━%.0s' $(seq 1 $n))" "$R"
}
# Everything shown with kv also ends up in the JSON output
declare -a FACTS=() FOUND=() WARNINGS=() DBS=() BACKUPS=() CERTS=() CINFO=() SNAPS=()
kv()    { FACTS+=("$CUR_SECTION"$'\t'"$1"$'\t'"$2"); printf '  %s%-18s%s %s\n' "$D" "$1" "$R" "$2"; }
# found CATEGORY NAME EVIDENCE [VERSION] [WHERE]
found() { FOUND+=("$1"$'\t'"$2"$'\t'"$3"$'\t'"${4:-}"$'\t'"${5:-host}"); }
# "host\ndocker:web\ndocker:cache" -> "host · docker: web, cache"
fmt_where() {
  awk 'NF { t=$0; n=""; if (index($0,":")) { t=substr($0,1,index($0,":")-1); n=substr($0,index($0,":")+1) }
            if (!(t in seen)) { seen[t]=1; order[++k]=t }
            if (n!="" && !((t SUBSEP n) in have)) { have[t SUBSEP n]=1; c[t]++; if (c[t]<=3) names[t]=names[t] (names[t]==""?"":", ") n } }
       END { for (i=1;i<=k;i++) { t=order[i]; x=t; if (names[t]!="") x=t ": " names[t] (c[t]>3 ? " +" (c[t]-3) " more" : "");
             out=out (i>1?" · ":"") x } print out }' | sed 's/^$/host/'
}
# flag SEVERITY(CRIT|WARN|INFO) AREA MESSAGE
flag()  { WARNINGS+=("$1"$'\t'"$2"$'\t'"$3"); }
to_epoch()   { date -d "$1" +%s 2>/dev/null; }
days_since() { local e; e=$(to_epoch "$1") || return 1; echo $(( (NOW - e) / 86400 )); }
first_ver()  { grep -oE '[0-9]+(\.[0-9]+)+[0-9A-Za-z.~+-]*' | head -1; }

# =============================================================================
#  Catalog of known server software
#  Format: Category;Name;process regex;systemd unit regex;container image regex
#  The process regex is matched against the process name and the full command
#  line. Use "-" for "don't match on this".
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

# Container id (first 12 chars) -> "docker:name"
declare -A CNAME=()
collect_container_ids() {
  local rt id name
  for rt in docker podman; do
    have "$rt" || continue
    while IFS=$'\t' read -r id name; do
      [ -n "$id" ] && CNAME[${id:0:12}]="$rt:$name"
    done < <(t "$rt" ps --no-trunc --format '{{.ID}}\t{{.Names}}' 2>/dev/null)
  done
}

# Where does a process run? Sets ORIGIN to host / docker:NAME / snap:NAME /
# lxc:NAME / k8s, using its cgroup. Works without forking (fast).
RE_K8S='kubepods'
RE_CT='(docker|libpod)[-/]([0-9a-f]{12})'
RE_SNAP='snap\.([a-z0-9-]+)\.'
RE_LXC='(lxc\.payload\.|/lxc/)([^/.]+)'
RE_SNAPCMD='^/snap/([a-z0-9-]+)/'
SELF_ORIGIN=""
set_origin() { # pid cmdline
  local cg=""
  read -r -d '' cg < "/proc/$1/cgroup" 2>/dev/null
  ORIGIN=host
  if   [[ $cg =~ $RE_K8S ]]; then ORIGIN=k8s
  elif [[ $cg =~ $RE_CT ]]; then ORIGIN=${CNAME[${BASH_REMATCH[2]}]:-container:${BASH_REMATCH[2]}}
  elif [[ $cg =~ $RE_SNAP ]]; then ORIGIN=snap:${BASH_REMATCH[1]}
  elif [[ $cg =~ $RE_LXC ]]; then ORIGIN=lxc:${BASH_REMATCH[2]}
  elif [[ $2 =~ $RE_SNAPCMD ]]; then ORIGIN=snap:${BASH_REMATCH[1]}
  fi
  # If this whole server is itself a container, its own processes are "host"
  [ -n "$SELF_ORIGIN" ] && [ "$ORIGIN" = "$SELF_ORIGIN" ] && ORIGIN=host
}

# All processes: "pid<TAB>comm<TAB>cmdline<TAB>origin". Reads /proc, no ps needed.
collect_procs() {
  local p pid comm cmd
  local -a parts
  set_origin "$$" ""; SELF_ORIGIN=$ORIGIN; [ "$SELF_ORIGIN" = host ] && SELF_ORIGIN=""
  for p in /proc/[0-9]*; do
    pid=${p#/proc/}
    read -r comm < "$p/comm" 2>/dev/null || continue
    mapfile -d '' parts < "$p/cmdline" 2>/dev/null
    cmd="${parts[*]}"; cmd=${cmd:0:300}
    [ -z "$cmd" ] && [ "$comm" != nfsd ] && continue   # kernel threads
    set_origin "$pid" "$cmd"
    printf '%s\t%s\t%s\t%s\n' "$pid" "$comm" "${cmd//$'\t'/ }" "$ORIGIN"
  done
}

collect_units() {
  have systemctl && [ -d /run/systemd/system ] || return 0
  t systemctl list-units --type=service,socket --state=running,listening \
      --no-legend --no-pager --plain 2>/dev/null | awk '{print $1}'
}

# Listening sockets: "proto<TAB>address<TAB>process info"
collect_listen() {
  if have ss; then
    ss -H -tulpn 2>/dev/null | awk '{ proc=""; for (i=7;i<=NF;i++) proc=proc $i " "; print $1 "\t" $5 "\t" proc }'
  elif have netstat; then
    netstat -tulpn 2>/dev/null | awk 'NR>2 && ($1 ~ /^(tcp|udp)/) {
      if ($1 ~ /^tcp/ && $6 != "LISTEN") next; print $1 "\t" $4 "\t" ($NF ~ /\// ? $NF : "") }'
  else
    local h
    awk 'NR>1 && $4=="0A" { split($2,a,":"); print a[2] }' /proc/net/tcp /proc/net/tcp6 2>/dev/null \
      | sort -u | while read -r h; do printf 'tcp\t*:%d\t\n' "$((16#$h))"; done
  fi
}

# Running containers: "runtime<TAB>name<TAB>image<TAB>status<TAB>ports"
collect_containers() {
  local rt
  for rt in docker podman; do
    have "$rt" || continue
    t "$rt" ps --format '{{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}' 2>/dev/null | sed "s/^/$rt\t/"
  done
}

US=$'\x1f'
INSPECT_FMT="{{.Name}}${US}{{.Config.Image}}${US}{{.HostConfig.RestartPolicy.Name}}${US}{{if .State.Health}}{{.State.Health.Status}}{{end}}${US}{{.HostConfig.Privileged}}${US}{{range .Mounts}}{{if eq .Type \"volume\"}}volume:{{.Name}}{{else}}{{.Source}}{{end}}:{{.Destination}} {{end}}${US}{{.Image}}${US}{{index .Config.Labels \"org.opencontainers.image.version\"}}"
# split a tab-separated row into array F, keeping empty fields
split_row() { local l=${1//$'\t'/$US}; IFS=$US read -r -a F <<<"$l"; }
# Container details: "runtime name image restart health privileged dockersock mounts created version"
collect_container_details() {
  local rt ids line created ver img imgid
  for rt in docker podman; do
    have "$rt" || continue
    ids=$(t "$rt" ps -q 2>/dev/null)
    [ -z "$ids" ] && continue
    # shellcheck disable=SC2086
    while IFS=$'\x1f' read -r name img restart health priv mounts imgid ver; do
      [ -z "$name" ] && continue
      created=$(t "$rt" image inspect --format '{{.Created}}' "$imgid" 2>/dev/null | head -1)
      local sock=no; [[ $mounts == *docker.sock* || $mounts == *podman.sock* ]] && sock=yes
      ver=${ver//<no value>/}
      if [ -z "$ver" ]; then
        ver=${img##*/}; [[ $ver == *:* ]] && ver=${ver##*:} || ver=""
        [[ $ver == latest || $ver == *@* ]] && ver=""
      fi
      CINFO+=("$rt"$'\t'"${name#/}"$'\t'"$img"$'\t'"${restart:-no}"$'\t'"${health:-}"$'\t'"$priv"$'\t'"$sock"$'\t'"$mounts"$'\t'"$created"$'\t'"$ver")
    done < <(t "$rt" inspect --format "$INSPECT_FMT" $ids 2>/dev/null)
  done
}

# Installed snaps (without base snaps): "name<TAB>version<TAB>channel<TAB>services"
collect_snaps() {
  have snap || return 0
  local name ver chan notes svcs
  while read -r name ver _ chan _ notes; do
    [[ $notes == *base* || $notes == *snapd* ]] && continue
    [[ $name =~ ^(core[0-9]*|snapd|bare|gtk-common-themes|gnome-.*|kde-.*|mesa-.*|gtk2-common-themes)$ ]] && continue
    svcs=$(t snap services "$name" 2>/dev/null | awk 'NR>1 && $3=="active" {sub(/^[^.]*\./,"",$1); print $1}' | paste -sd ' ' -)
    SNAPS+=("$name"$'\t'"$ver"$'\t'"$chan"$'\t'"$svcs")
  done < <(t snap list 2>/dev/null | tail -n +2)
}
snap_version() { local s; for s in "${SNAPS[@]}"; do [ "${s%%$'\t'*}" = "$1" ] && { cut -f2 <<<"$s"; return; }; done; }

# -------------------------------------------------- program versions (host) --
version_of() { # catalog name -> version of the program installed on the host
  local v=""
  case "$1" in
    nginx)               have nginx && v=$(nginx -v 2>&1 | grep -oE 'nginx/[0-9.]+' | cut -d/ -f2) ;;
    "Apache httpd")      for c in apache2 httpd; do have $c && { v=$($c -v 2>/dev/null | grep -oE 'Apache/[0-9.]+' | cut -d/ -f2); break; }; done ;;
    Caddy)               have caddy && v=$(caddy version 2>/dev/null | awk '{print $1}') ;;
    Traefik)             have traefik && v=$(traefik version 2>/dev/null | awk '/Version/{print $2}') ;;
    HAProxy)             have haproxy && v=$(haproxy -v 2>/dev/null | first_ver) ;;
    Squid)               have squid && v=$(squid -v 2>/dev/null | first_ver) ;;
    PHP-FPM)             have php && v=$(php -v 2>/dev/null | head -1 | first_ver) ;;
    MySQL|MariaDB)       for c in mariadbd mysqld /usr/sbin/mysqld /usr/sbin/mariadbd /usr/libexec/mysqld; do have $c && { v=$($c --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1); break; }; done ;;
    PostgreSQL)          if have psql; then v=$(psql -V 2>/dev/null | first_ver); fi ;;
    MongoDB)             have mongod && v=$(mongod --version 2>/dev/null | head -1 | first_ver) ;;
    Redis)               have redis-server && v=$(redis-server -v 2>/dev/null | grep -oE 'v=[0-9.]+' | cut -d= -f2) ;;
    Memcached)           have memcached && v=$(memcached -V 2>/dev/null | first_ver) ;;
    "Samba (SMB/CIFS)")  have smbd && v=$(smbd -V 2>/dev/null | awk '{print $2}') ;;
    Docker)              have docker && v=$(t docker version --format '{{.Server.Version}}' 2>/dev/null) ;;
    containerd)          have containerd && v=$(containerd --version 2>/dev/null | awk '{print $3}') ;;
    Podman)              have podman && v=$(podman --version 2>/dev/null | first_ver) ;;
    "OpenSSH server")    v=$(ssh -V 2>&1 | grep -oE 'OpenSSH_[0-9.p]+' | cut -d_ -f2) ;;
    Postfix)             have postconf && v=$(postconf -h mail_version 2>/dev/null) ;;
    Exim)                for c in exim4 exim; do have $c && { v=$($c -bV 2>/dev/null | head -1 | first_ver); break; }; done ;;
    "Dovecot (IMAP/POP3)") have dovecot && v=$(dovecot --version 2>/dev/null | awk '{print $1}') ;;
    "BIND (named)")      have named && v=$(named -v 2>/dev/null | first_ver) ;;
    Unbound)             have unbound && v=$(unbound -V 2>/dev/null | head -1 | first_ver) ;;
    dnsmasq)             have dnsmasq && v=$(dnsmasq -v 2>/dev/null | head -1 | first_ver) ;;
    Pi-hole)             have pihole && v=$(pihole -v 2>/dev/null | head -1 | grep -oE 'v[0-9.]+') ;;
    OpenVPN)             have openvpn && v=$(openvpn --version 2>/dev/null | head -1 | first_ver) ;;
    "Tailscale / Headscale") have tailscale && v=$(tailscale version 2>/dev/null | head -1) ;;
    "Proxmox VE")        have pveversion && v=$(pveversion 2>/dev/null | cut -d/ -f2) ;;
    "KVM / libvirt")     have libvirtd && v=$(libvirtd --version 2>/dev/null | first_ver) ;;
    "ZFS (zed)")         have zfs && v=$(zfs version 2>/dev/null | head -1 | first_ver) ;;
    "Kubernetes (kubelet)") have kubelet && v=$(kubelet --version 2>/dev/null | first_ver) ;;
    "k3s / k0s / RKE2 / MicroK8s") have k3s && v=$(k3s --version 2>/dev/null | head -1 | first_ver) ;;
    Prometheus)          have prometheus && v=$(prometheus --version 2>&1 | head -1 | first_ver) ;;
    Grafana)             for c in grafana grafana-server; do have $c && { v=$($c -v 2>/dev/null | first_ver); break; }; done ;;
    Zabbix)              for c in zabbix_server zabbix_agent2 zabbix_agentd; do have $c && { v=$($c -V 2>/dev/null | head -1 | first_ver); break; }; done ;;
    Netdata)             have netdata && v=$(netdata -v 2>/dev/null | first_ver) ;;
    "Gitea / Forgejo / Gogs") for c in gitea forgejo; do have $c && { v=$($c --version 2>/dev/null | first_ver); break; }; done ;;
    GitLab)              [ -r /opt/gitlab/embedded/service/gitlab-rails/VERSION ] && v=$(cat /opt/gitlab/embedded/service/gitlab-rails/VERSION) ;;
    Fail2ban)            have fail2ban-client && v=$(fail2ban-client -V 2>/dev/null | first_ver) ;;
    CrowdSec)            have cscli && v=$(cscli version 2>&1 | awk '/^version/{print $2}') ;;
    "HashiCorp Vault")   have vault && v=$(vault version 2>/dev/null | first_ver) ;;
    "Webmin / Cockpit")  [ -r /etc/webmin/version ] && v="webmin $(cat /etc/webmin/version)" ;;
    "NFS server")        have rpc.mountd && v=$(cat /proc/fs/nfsd/versions 2>/dev/null | tr ' ' '\n' | grep '^+' | tr -d + | paste -sd ' ' -) ; [ -n "$v" ] && v="NFS $v" ;;
  esac
  printf '%s' "$(head -1 <<<"$v" | cut -c1-30)"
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
  CUR_SECTION="GENERAL"
  kv "Host" "$(hostname -f 2>/dev/null || cat /proc/sys/kernel/hostname)"
  kv "Generated" "$(date '+%Y-%m-%d %H:%M:%S %Z')"
  kv "Script" "server-inspect.sh v$VERSION"
  if [ "$IS_ROOT" = 0 ]; then
    warn "Not running as root: some details (process owners of ports,"
    warn "containers, config files, databases) will be missing. Re-run with sudo."
  fi
}

report_system() {
  section "SYSTEM"
  local os="unknown" virt="" vendor product uptime_s cpu cores load mem
  if [ -r /etc/os-release ]; then
    # shellcheck disable=SC1091
    os=$(. /etc/os-release && echo "${PRETTY_NAME:-$NAME $VERSION}")
  elif [ -r /etc/redhat-release ]; then os=$(cat /etc/redhat-release)
  fi
  kv "OS" "$os"
  kv "Kernel" "$(uname -r) ($(uname -m))"
  if have systemd-detect-virt; then virt=$(systemd-detect-virt 2>/dev/null); [ -z "$virt" ] && virt="none"; fi
  [ -z "$virt" ] && grep -q hypervisor /proc/cpuinfo 2>/dev/null && virt="vm (unknown hypervisor)"
  [ -f /.dockerenv ] && virt="docker container"
  [ "$virt" = "none" ] && virt="bare metal"
  vendor=$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null)
  product=$(cat /sys/class/dmi/id/product_name 2>/dev/null)
  kv "Machine" "${virt:-unknown}${vendor:+ — $vendor}${product:+ $product}"
  uptime_s=$(cut -d. -f1 /proc/uptime 2>/dev/null)
  if [ -n "$uptime_s" ]; then
    kv "Uptime" "$((uptime_s/86400))d $((uptime_s%86400/3600))h $((uptime_s%3600/60))m"
    [ "$uptime_s" -gt $((180*86400)) ] && flag INFO "System" "Up for $((uptime_s/86400)) days — the running kernel has not been updated in that time"
  fi
  cpu=$(grep -m1 'model name' /proc/cpuinfo 2>/dev/null | cut -d: -f2- | sed 's/^ *//')
  cores=$(grep -c '^processor' /proc/cpuinfo 2>/dev/null)
  kv "CPU" "${cpu:-unknown} (${cores} threads)"
  load=$(cut -d' ' -f1-3 /proc/loadavg 2>/dev/null)
  kv "Load average" "$load"
  awk -v c="${cores:-1}" '{exit !($3 > c)}' /proc/loadavg 2>/dev/null &&
    flag WARN "System" "15-minute load ($(cut -d' ' -f3 /proc/loadavg)) is higher than the number of CPU threads ($cores)"
  mem=$(awk '/MemTotal/{t=$2}/MemAvailable/{a=$2}/SwapTotal/{s=$2}/SwapFree/{f=$2}
    END{printf "%.1f GiB total, %.1f GiB available, swap %.1f GiB (%.1f used)", t/1048576, a/1048576, s/1048576, (s-f)/1048576}' /proc/meminfo)
  kv "Memory" "$mem"
  local pct
  pct=$(awk '/MemTotal/{t=$2}/MemAvailable/{a=$2} END{if(t) printf "%d", a*100/t}' /proc/meminfo)
  [ -n "$pct" ] && [ "$pct" -lt 10 ] && flag WARN "System" "Only ${pct}% of memory is available"
  pct=$(awk '/SwapTotal/{t=$2}/SwapFree/{f=$2} END{if(t) printf "%d", (t-f)*100/t; else print 0}' /proc/meminfo)
  [ "${pct:-0}" -gt 50 ] && flag WARN "System" "${pct}% of swap is in use — the server may be short of RAM"

  if have ip; then
    kv "IP addresses" "$(ip -o addr show scope global 2>/dev/null | awk '{print $2": "$4}' | paste -sd ',' - | sed 's/,/, /g')"
    kv "Default route" "$(ip route show default 2>/dev/null | awk '{print $3 " via " $5; exit}')"
  fi
  [ -r /etc/resolv.conf ] && kv "DNS resolvers" "$(awk '/^nameserver/{print $2}' /etc/resolv.conf | paste -sd ' ' -)"
  if have timedatectl; then
    local sync; sync=$(timedatectl show -p NTPSynchronized --value 2>/dev/null)
    [ -n "$sync" ] && kv "Time synced" "$sync ($(timedatectl show -p Timezone --value 2>/dev/null))"
    [ "$sync" = "no" ] && flag WARN "System" "The clock is not synchronised with NTP"
  fi
  if [ "$QUICK" = 0 ]; then
    local pk=""
    have dpkg-query && pk="$pk $(dpkg-query -f '.\n' -W 2>/dev/null | wc -l) deb"
    have rpm && pk="$pk $(rpm -qa 2>/dev/null | wc -l) rpm"
    have apk && pk="$pk $(apk info 2>/dev/null | wc -l) apk"
    have pacman && pk="$pk $(pacman -Q 2>/dev/null | wc -l) pacman"
    have snap && pk="$pk ${#SNAPS[@]} snap"
    have flatpak && pk="$pk $(flatpak list 2>/dev/null | wc -l) flatpak"
    [ -n "$pk" ] && kv "Packages" "${pk# }"
  fi
  local users
  users=$(awk -F: '$3>=1000 && $3<65000 && $7 !~ /(nologin|false)$/ {print $1}' /etc/passwd | paste -sd ' ' -)
  kv "Login users" "${users:-none (besides root)}"
}

report_updates() {
  section "UPDATES"
  local last="" d
  if [ -r /var/log/dpkg.log ]; then
    last=$(zcat -f /var/log/dpkg.log* 2>/dev/null | awk '$3=="upgrade"{print $1" "$2}' | sort | tail -1)
  elif have rpm; then
    d=$(rpm -qa --qf '%{INSTALLTIME}\n' 2>/dev/null | sort -n | tail -1); [ -n "$d" ] && last=$(date -d "@$d" '+%Y-%m-%d %H:%M:%S' 2>/dev/null)
  elif [ -r /var/log/pacman.log ]; then
    last=$(grep -F '[ALPM] upgraded' /var/log/pacman.log | tail -1 | grep -oE '[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]+')
  fi
  if [ -n "$last" ]; then
    d=$(days_since "$last")
    kv "Last package update" "$last${d:+ ($d days ago)}"
    [ -n "$d" ] && [ "$d" -gt 60 ] && flag WARN "Updates" "No packages were updated for $d days"
  else
    kv "Last package update" "unknown (no upgrade found in package logs)"
  fi
  if [ "$QUICK" = 0 ]; then
    if have apt-get; then
      local sim n sec
      sim=$(apt-get -s -o Debug::NoLocking=1 dist-upgrade 2>/dev/null | grep '^Inst')
      n=$(grep -c . <<<"$sim"); sec=$(grep -ci security <<<"$sim")
      kv "Pending updates" "$n, of which $sec security (from local package lists — may be outdated)"
      [ "$sec" -gt 0 ] && flag WARN "Updates" "$sec security updates are waiting to be installed"
    elif have dnf && [ "$IS_ROOT" = 1 ]; then
      local n sec
      n=$(t dnf -q --cacheonly check-update 2>/dev/null | grep -cE '^[a-zA-Z0-9]')
      sec=$(t dnf -q --cacheonly updateinfo list --security 2>/dev/null | grep -c .)
      kv "Pending updates" "$n, of which $sec security (from dnf cache)"
      [ "$sec" -gt 0 ] && flag WARN "Updates" "$sec security updates are waiting to be installed"
    fi
  fi
  if [ -f /var/run/reboot-required ]; then
    kv "Reboot required" "yes ($(paste -sd ' ' /var/run/reboot-required.pkgs 2>/dev/null | cut -c1-80))"
    flag WARN "Updates" "A reboot is pending to finish installing updates"
  elif have needs-restarting && [ "$IS_ROOT" = 1 ] && ! needs-restarting -r >/dev/null 2>&1; then
    kv "Reboot required" "yes (needs-restarting)"; flag WARN "Updates" "A reboot is pending to finish installing updates"
  fi
  if [ -r /etc/apt/apt.conf.d/20auto-upgrades ]; then
    grep -q 'Unattended-Upgrade "1"' /etc/apt/apt.conf.d/20auto-upgrades && kv "Automatic updates" "enabled (unattended-upgrades)" || kv "Automatic updates" "disabled"
  elif have systemctl && systemctl is-enabled dnf-automatic.timer >/dev/null 2>&1; then kv "Automatic updates" "enabled (dnf-automatic)"
  fi
}

report_disks() {
  section "DISKS & STORAGE"
  sub "Filesystems"
  df -hPT -x tmpfs -x devtmpfs -x squashfs -x overlay -x efivarfs 2>/dev/null \
    | awk 'NR==1 || $1 !~ /^(none|udev|shm)$/' | indent
  local use mp
  while read -r _ use mp; do
    use=${use%\%}
    [[ $use =~ ^[0-9]+$ ]] || continue
    if [ "$use" -ge 95 ]; then flag CRIT "Disk" "$mp is ${use}% full"
    elif [ "$use" -ge 85 ]; then flag WARN "Disk" "$mp is ${use}% full"; fi
  done < <(df -P -x tmpfs -x devtmpfs -x squashfs -x overlay -x efivarfs 2>/dev/null | awk 'NR>1{print $1, $5, $6}')
  while read -r _ use mp; do
    use=${use%\%}; [[ $use =~ ^[0-9]+$ ]] && [ "$use" -ge 90 ] && flag WARN "Disk" "$mp has used ${use}% of its inodes (file slots)"
  done < <(df -Pi -x tmpfs -x devtmpfs -x squashfs -x overlay 2>/dev/null | awk 'NR>1{print $1, $5, $6}')
  if have lsblk; then sub "Block devices"; lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT -e 7 2>/dev/null | indent; fi
  if [ -r /proc/mdstat ] && grep -q '^md' /proc/mdstat; then
    sub "Software RAID (mdadm)"; grep -A1 '^md' /proc/mdstat | indent
    found "Storage" "Software RAID (mdadm)" "$(grep -c '^md' /proc/mdstat) array(s)"
    grep -qE '\[[U]*_[U_]*\]' /proc/mdstat && flag CRIT "Disk" "A software RAID array is degraded (see /proc/mdstat)"
  fi
  if have zpool && [ -n "$(zpool list -H 2>/dev/null)" ]; then
    sub "ZFS pools"; zpool list 2>/dev/null | indent
    found "Storage" "ZFS pools" "$(zpool list -H -o name 2>/dev/null | paste -sd ' ' -)"
    local pn ph
    while read -r pn ph; do [ "$ph" != ONLINE ] && flag CRIT "Disk" "ZFS pool $pn is $ph"; done < <(zpool list -H -o name,health 2>/dev/null)
  fi
  if have vgs && [ "$IS_ROOT" = 1 ] && [ -n "$(vgs --noheadings 2>/dev/null)" ]; then sub "LVM volume groups"; vgs 2>/dev/null | indent; fi
  if [ "$QUICK" = 0 ] && have smartctl && [ "$IS_ROOT" = 1 ]; then
    local dsk res out=""
    for dsk in $(lsblk -dno NAME,TYPE 2>/dev/null | awk '$2=="disk" && $1 !~ /^(zram|loop|ram)/ {print $1}'); do
      res=$(t smartctl -H "/dev/$dsk" 2>/dev/null | grep -iE 'overall-health|health status' | awk -F: '{print $2}' | sed 's/^ *//')
      [ -z "$res" ] && continue
      out="$out$dsk: $res"$'\n'
      [[ $res =~ PASSED|OK ]] || flag CRIT "Disk" "SMART health of /dev/$dsk: $res"
    done
    [ -n "$out" ] && { sub "SMART disk health"; printf '%s' "$out" | indent; }
  fi
  local netfs
  netfs=$(awk '$3 ~ /^(nfs|nfs4|cifs|smb3|smbfs|fuse\.sshfs|glusterfs|ceph|fuse\.rclone|9p|davfs)$/ {print $3 "  " $1 " -> " $2}' /proc/mounts)
  [ -n "$netfs" ] && { sub "Network filesystems mounted (this server is a CLIENT of)"; echo "$netfs" | indent; }
  if have journalctl && [ "$IS_ROOT" = 1 ]; then
    local oom; oom=$(t journalctl -k --since "-7 days" --no-pager -q 2>/dev/null | grep -c 'Out of memory: Killed')
    [ "${oom:-0}" -gt 0 ] && flag WARN "System" "The kernel killed $oom process(es) for lack of memory in the last 7 days"
  fi
}

# Ports where a listener on all interfaces is a security concern
risky_port() {
  case "$1" in
    23) echo "CRIT|Telnet (unencrypted login)";;          2375) echo "CRIT|Docker API without TLS (= root access)";;
    6379) echo "WARN|Redis";;   27017) echo "WARN|MongoDB";;  3306) echo "WARN|MySQL/MariaDB";;
    5432) echo "WARN|PostgreSQL";; 9200|9300) echo "WARN|Elasticsearch/OpenSearch";; 11211) echo "WARN|Memcached";;
    5984) echo "WARN|CouchDB";; 8086) echo "WARN|InfluxDB";; 2379|2380) echo "WARN|etcd";; 9000) echo "WARN|PHP-FPM / port 9000";;
    5900|5901) echo "WARN|VNC";; 3389) echo "WARN|RDP";; 15672) echo "INFO|RabbitMQ admin UI";; 21) echo "INFO|FTP (unencrypted)";;
    111) echo "INFO|rpcbind";; 1433) echo "WARN|Microsoft SQL Server";; 9042) echo "WARN|Cassandra";; 8500) echo "WARN|Consul";;
  esac
}

report_listening() {
  section "LISTENING PORTS (what the network can talk to)"
  if [ -z "$LISTEN" ]; then note "No listening sockets found (or no ss/netstat)."; return; fi
  printf '  %s%-5s %-32s %s%s\n' "$B" "PROTO" "ADDRESS:PORT" "PROCESS" "$R"
  local proto addr proc scope port r seen=" "
  while IFS=$'\t' read -r proto addr proc; do
    proc=$(grep -oE '"[^"]+",pid=[0-9]+' <<<"$proc" | sed -E 's/"([^"]+)",pid=([0-9]+)/\1(\2)/' | sort -u | paste -sd ' ' -)
    scope=""; port=${addr##*:}
    case "$addr" in
      127.*|\[::1\]*|::1:*|\[::ffff:127.*) scope="${D}local only${R}" ;;
      0.0.0.0:*|\*:*|\[::\]:*|:::*)
        scope="${YEL}all interfaces${R}"
        r=$(risky_port "$port")
        if [ -n "$r" ] && [[ $seen != *" $port "* ]] && [[ $proc != docker-proxy* ]]; then
          seen="$seen$port "
          flag "${r%%|*}" "Exposed service" "${r#*|} (port $port) listens on all network interfaces"
        fi ;;
    esac
    printf '  %-5s %-32s %s %s\n' "$proto" "$addr" "${proc:-?}" "$scope"
  done < <(awk -F'\t' '{n=$2; sub(/.*:/,"",n); print n "\t" $0}' <<<"$LISTEN" | sort -n -u | cut -f2-)
}

report_containers() {
  section "CONTAINERS & VIRTUAL MACHINES"
  local any=0 rt name image st ports
  # Published ports on all interfaces, judged by the port inside the container
  local map hp cp r
  while IFS=$'\t' read -r rt name image st ports; do
    for map in ${ports//,/ }; do
      [[ $map =~ ^(0\.0\.0\.0|\[::\]|::):([0-9]+)-\>([0-9]+)/ ]] || continue
      hp=${BASH_REMATCH[2]}; cp=${BASH_REMATCH[3]}; r=$(risky_port "$cp")
      [ -n "$r" ] && flag "${r%%|*}" "Exposed service" "${r#*|} in container $name is published on host port $hp on all interfaces — Docker bypasses ufw/firewalld rules"
    done
  done <<<"$CONTAINERS"
  if [ -n "$CONTAINERS" ]; then
    any=1
    sub "Running containers"
    printf '    %s%-8s %-26s %-42s %s%s\n' "$B" "RUNTIME" "NAME" "IMAGE" "PORTS" "$R"
    while IFS=$'\t' read -r rt name image st ports; do
      ports=$(sed -E 's/(0\.0\.0\.0|\[::\]|:::)://g' <<<"$ports" | tr ',' '\n' | sed 's/^ *//' | sort -u | paste -sd ',' - | cut -c1-60)
      printf '    %-8s %-26s %-42s %s\n' "$rt" "${name:0:26}" "${image:0:42}" "$ports"
    done <<<"$CONTAINERS"
  fi
  if [ ${#CINFO[@]} -gt 0 ]; then
    sub "Container details"
    printf '    %s%-26s %-15s %-10s %-9s %s%s\n' "$B" "NAME" "RESTART" "HEALTH" "IMG AGE" "DATA (host path -> container path)" "$R"
    local c restart health priv sock mounts created ver age m norestart=""
    for c in "${CINFO[@]}"; do
      IFS=$US read -r rt name image restart health priv sock mounts created ver <<<"${c//$'\t'/$US}"
      age=""; [ -n "$created" ] && age=$(days_since "${created%%.*}")
      printf '    %-26s %-15s %-10s %-9s ' "${name:0:26}" "$restart" "${health:--}" "${age:+${age}d}"
      if [ -z "${mounts// /}" ]; then echo "(no volumes — data is lost if the container is recreated)"
      else
        local firstm=1
        for m in $mounts; do
          [[ $m =~ ^volume:([0-9a-f]{12})[0-9a-f]{52}: ]] && m="volume:${BASH_REMATCH[1]}…(unnamed):${m##*:}"
          [ $firstm = 1 ] && { echo "${m%:*} -> ${m##*:}"; firstm=0; } || printf '    %-63s %s\n' "" "${m%:*} -> ${m##*:}"
        done
      fi
      [ "$health" = unhealthy ] && flag WARN "Containers" "Container $name is unhealthy"
      [ "$restart" = no ] && norestart="$norestart $name"
      [ -n "$age" ] && [ "$age" -gt 365 ] && flag WARN "Containers" "Container $name runs an image that is $age days old ($image) — probably missing security fixes"
      [ "$priv" = true ] && flag WARN "Containers" "Container $name runs privileged (has full access to the host)"
      [ "$sock" = yes ] && flag INFO "Containers" "Container $name has the Docker socket mounted (it can control all containers = root on the host)"
    done
    [ -n "$norestart" ] && flag INFO "Containers" "No restart policy, so they won't come back after a reboot:$norestart"
  fi
  # Compose projects
  if have docker; then
    local projects
    projects=$(t docker ps --format '{{.Label "com.docker.compose.project"}}|{{.Label "com.docker.compose.project.working_dir"}}' 2>/dev/null | grep -v '^|$' | sort -u)
    [ -n "$projects" ] && { sub "Docker Compose projects"; awk -F'|' '{printf "    %-25s %s\n", $1, $2}' <<<"$projects"; }
  fi
  if have docker && [ "$IS_ROOT" = 1 ]; then
    local stopped
    stopped=$(t docker ps -a --filter status=exited --format '{{.Names}} ({{.Image}}, {{.Status}})' 2>/dev/null | head -20)
    [ -n "$stopped" ] && { any=1; sub "Stopped Docker containers"; echo "$stopped" | indent; }
    if [ "$(t docker info --format '{{.Swarm.LocalNodeState}}' 2>/dev/null)" = "active" ]; then
      found "Orchestration" "Docker Swarm" "this node is part of a swarm"
      sub "Docker Swarm services"; t docker service ls 2>/dev/null | indent
    fi
  fi
  local cli out
  for cli in incus lxc; do
    if have "$cli" && [ "$IS_ROOT" = 1 ]; then
      out=$(t "$cli" list --format csv -c nst4 2>/dev/null)
      [ -n "$out" ] && { any=1; sub "$cli instances (name,state,type,ipv4)"; echo "$out" | indent; }
      break
    fi
  done
  if have lxc-ls && [ "$IS_ROOT" = 1 ]; then
    out=$(lxc-ls -f 2>/dev/null)
    [ "$(wc -l <<<"$out")" -gt 1 ] && { any=1; sub "LXC containers"; echo "$out" | indent; }
  fi
  if have pct && [ "$IS_ROOT" = 1 ]; then any=1; sub "Proxmox containers (pct)"; t pct list 2>/dev/null | indent; fi
  if have qm && [ "$IS_ROOT" = 1 ]; then any=1; sub "Proxmox VMs (qm)"; t qm list 2>/dev/null | indent
  elif have virsh && [ "$IS_ROOT" = 1 ]; then
    out=$(t virsh list --all 2>/dev/null); [ -n "$out" ] && { any=1; sub "libvirt VMs"; echo "$out" | indent; }
  fi
  if have kubectl; then
    out=$(t kubectl get pods -A --no-headers 2>/dev/null | head -50)
    [ -n "$out" ] && { any=1; sub "Kubernetes pods (first 50)"; awk '{printf "%-20s %-50s %s\n",$1,$2,$4}' <<<"$out" | indent; }
  fi
  [ "$any" = 0 ] && note "No containers or VMs found."
}

report_snaps() {
  [ ${#SNAPS[@]} -eq 0 ] && return
  section "SNAP PACKAGES"
  printf '    %s%-24s %-22s %-18s %s%s\n' "$B" "NAME" "VERSION" "CHANNEL" "ACTIVE SERVICES" "$R"
  local s n v c svc
  for s in "${SNAPS[@]}"; do
    IFS=$'\t' read -r n v c svc <<<"$s"
    printf '    %-24s %-22s %-18s %s\n' "$n" "${v:0:22}" "$c" "${svc:--}"
  done
}

report_shares() {
  section "FILE SHARES"
  local any=0
  if [ -r /etc/samba/smb.conf ]; then
    local dump="" shares
    have testparm && dump=$(testparm -s 2>/dev/null)
    if [ -n "$dump" ]; then
      shares=$(awk '
        /^\[/ { if (n) print n "  " p g; n=$0; p=""; g=""; next }
        /^[ \t]*path *=/ { sub(/^[ \t]*path *= */,""); p=$0 }
        /^[ \t]*(guest ok|public) *= *[Yy]es/ { g="  (guest access!)" }
        END { if (n) print n "  " p g }' <<<"$dump" | grep -vE '^\[(global|printers|print\$)\]')
      local s
      while read -r s; do
        [[ $s == *"guest access"* ]] && flag WARN "File sharing" "Samba share ${s%%]*}] allows guest access without a password"
      done <<<"$shares"
      grep -qiE 'server min protocol *= *(NT1|LANMAN|CORE)' <<<"$dump" && flag WARN "File sharing" "Samba allows the old, insecure SMB1 protocol"
    else
      shares=$(grep -E '^\s*\[' /etc/samba/smb.conf | grep -viE '\[(global|printers|print\$)\]')
    fi
    [ -n "$shares" ] && { any=1; sub "Samba (SMB) shares"; echo "$shares" | indent; }
  fi
  local exports=""
  if have exportfs && [ "$IS_ROOT" = 1 ]; then exports=$(exportfs -v 2>/dev/null); fi
  [ -z "$exports" ] && [ -r /etc/exports ] && exports=$(cat /etc/exports /etc/exports.d/*.exports 2>/dev/null | grep -vE '^\s*(#|$)')
  if [ -n "$exports" ]; then
    any=1; sub "NFS exports"; echo "$exports" | indent
    grep -q 'no_root_squash' <<<"$exports" && flag WARN "File sharing" "An NFS export uses no_root_squash (root on a client = root on these files)"
    grep -qE '(^|[[:space:]])\*(\(|$|[[:space:]])|[[:space:]]\(' <<<"$exports" && flag WARN "File sharing" "An NFS export is open to every host (*)"
  fi
  local f
  for f in /etc/vsftpd.conf /etc/vsftpd/vsftpd.conf; do
    [ -r "$f" ] || continue
    any=1; sub "vsftpd config ($f)"; grep -E '^(anonymous_enable|local_enable|write_enable|ssl_enable|local_root|anon_root)' "$f" | indent
    grep -qi '^anonymous_enable=YES' "$f" && flag WARN "File sharing" "FTP allows anonymous logins ($f)"
  done
  if have targetcli && [ "$IS_ROOT" = 1 ]; then
    local out; out=$(t targetcli ls /iscsi 2>/dev/null)
    [ "$(wc -l <<<"$out")" -gt 1 ] && { any=1; sub "iSCSI targets"; echo "$out" | indent; }
  fi
  [ "$any" = 0 ] && note "No SMB, NFS, FTP or iSCSI shares configured."
}

# TLS certificate files used by web servers
cert_files() {
  local f c
  for f in /etc/letsencrypt/live/*/cert.pem; do [ -r "$f" ] && echo "$f"; done
  if have nginx && [ "$IS_ROOT" = 1 ]; then
    nginx -T 2>/dev/null | grep -v '^\s*#' | grep -oE '(^|[;{[:space:]])ssl_certificate[[:space:]]+[^;]+' | awk '{print $NF}'
  fi
  grep -rhoE '^\s*SSLCertificateFile\s+\S+' /etc/apache2/sites-enabled /etc/httpd/conf.d /etc/httpd/conf 2>/dev/null | awk '{print $2}'
  grep -rhoE '^\s*ssl_cert\s*=\s*<\S+' /etc/dovecot 2>/dev/null | sed 's/.*<//'
  c=$(postconf -h smtpd_tls_cert_file 2>/dev/null); [ -n "$c" ] && echo "$c"
}

report_websites() {
  local nginx_names="" ap="" cd="" printed=0
  head_once() { [ $printed = 0 ] && { section "WEBSITES & CERTIFICATES"; printed=1; }; }
  if have nginx && [ "$IS_ROOT" = 1 ]; then
    nginx_names=$(nginx -T 2>/dev/null | grep -v '^\s*#' | grep -oE '(^|[;{[:space:]])server_name[[:space:]]+[^;]+' | sed -E 's/.*server_name[[:space:]]+//' | tr ' ' '\n' | grep -vE '^(_|localhost|)$' | sort -u | paste -sd ' ' -)
    [ -n "$nginx_names" ] && { head_once; sub "nginx server names"; fold -s -w 90 <<<"$nginx_names" | indent; }
  fi
  local c
  for c in apache2ctl apachectl httpd; do
    if have "$c" && [ "$IS_ROOT" = 1 ]; then ap=$("$c" -S 2>&1 | grep -E 'namevhost|port [0-9]+ ' | sed 's/^ *//'); break; fi
  done
  [ -n "$ap" ] && { head_once; sub "Apache virtual hosts"; echo "$ap" | indent; }
  if [ -r /etc/caddy/Caddyfile ]; then
    cd=$(grep -E '^[^#[:space:]].*\{' /etc/caddy/Caddyfile | sed 's/ *{.*//' | grep -v '^(')
    [ -n "$cd" ] && { head_once; sub "Caddy sites"; echo "$cd" | indent; }
  fi
  have openssl || return
  local f end cn days lines=""
  while read -r f; do
    [ -r "$f" ] || continue
    end=$(openssl x509 -enddate -noout -in "$f" 2>/dev/null | cut -d= -f2) || continue
    [ -z "$end" ] && continue
    cn=$(openssl x509 -subject -noout -in "$f" 2>/dev/null | grep -oE 'CN ?= ?[^,/]+' | sed 's/CN *= *//')
    days=$(( ( $(to_epoch "$end" || echo "$NOW") - NOW ) / 86400 ))
    CERTS+=("$cn"$'\t'"$f"$'\t'"$end"$'\t'"$days")
    lines="$lines$(printf '%-6s %-35s %s' "${days}d" "${cn:0:35}" "$f")"$'\n'
    if [ "$days" -lt 0 ]; then flag CRIT "Certificates" "Certificate for $cn EXPIRED $((-days)) days ago ($f)"
    elif [ "$days" -lt 14 ]; then flag CRIT "Certificates" "Certificate for $cn expires in $days days ($f)"
    elif [ "$days" -lt 30 ]; then flag WARN "Certificates" "Certificate for $cn expires in $days days ($f)"; fi
  done < <(cert_files | sort -u)
  [ -n "$lines" ] && { head_once; sub "TLS certificates (days left, name, file)"; printf '%s' "$lines" | sort -n | indent; }
}

# ----------------------------------------------------------------- databases --
host_proc() { RE="$1" awk -F'\t' '$4=="host" && $2 ~ ENVIRON["RE"] {f=1} END{exit !f}' <<<"$PROCS"; }
SQL_MY="SELECT s.schema_name, ROUND(COALESCE(SUM(t.data_length+t.index_length),0)/1048576,1) FROM information_schema.schemata s LEFT JOIN information_schema.tables t ON t.table_schema=s.schema_name WHERE s.schema_name NOT IN ('mysql','information_schema','performance_schema','sys') GROUP BY s.schema_name"
SQL_PG="SELECT datname, round(pg_database_size(datname)/1048576.0,1) FROM pg_database WHERE NOT datistemplate AND datname<>'postgres'"
add_dbs() { # engine where rows("name size")
  local n s
  while read -r n s; do [ -n "$n" ] && DBS+=("$1"$'\t'"$2"$'\t'"$n"$'\t'"$s"); done <<<"$3"
}

report_databases() {
  [ "$IS_ROOT" = 1 ] || return
  [ "$NOLOGIN" = 1 ] && return
  local res notes="" c name image
  # --- on the host
  if host_proc '^(mysqld|mariadbd)$'; then
    local cli=""; have mariadb && cli=mariadb; [ -z "$cli" ] && have mysql && cli=mysql
    if [ -n "$cli" ] && res=$(t "$cli" --connect-timeout=5 -N -B -e "$SQL_MY" 2>/dev/null); then add_dbs "MySQL/MariaDB" "host" "$res"
    else notes="${notes}MySQL/MariaDB on host: could not log in as root via socket (password set?)"$'\n'; fi
  fi
  if host_proc '^(postgres|postmaster)$'; then
    if id postgres >/dev/null 2>&1 && have psql; then
      res=$(cd / && t su postgres -s /bin/sh -c "psql -X -At -F ' ' -c \"$SQL_PG\"" 2>/dev/null)
      if [ -n "$res" ]; then add_dbs "PostgreSQL" "host" "$res"; else notes="${notes}PostgreSQL on host: could not query as user postgres"$'\n'; fi
    fi
  fi
  if host_proc '^redis-server$' && have redis-cli; then
    res=$(t redis-cli --no-auth-warning info keyspace 2>/dev/null | grep -E '^db[0-9]+:' | sed -E 's/^(db[0-9]+):keys=([0-9]+).*/\1 \2keys/')
    if [ -n "$res" ]; then add_dbs "Redis" "host" "$res"
    elif t redis-cli --no-auth-warning ping 2>&1 | grep -q NOAUTH; then notes="${notes}Redis on host: password protected (good)"$'\n'; fi
  fi
  # --- in containers
  if have docker; then
    while IFS=$'\t' read -r c name image _; do
      [ "$c" = docker ] || continue
      case "${image,,}" in
        *postgres*|*postgis*|*timescale*)
          res=$(t docker exec -e Q="$SQL_PG" "$name" sh -c 'psql -X -U "${POSTGRES_USER:-postgres}" -At -F " " -c "$Q"' 2>/dev/null)
          [ -n "$res" ] && add_dbs "PostgreSQL" "docker:$name" "$res" ;;
        *mariadb*|*mysql*|*percona*)
          res=$(t docker exec -e Q="$SQL_MY" "$name" sh -c 'c=$(command -v mariadb || command -v mysql); MYSQL_PWD="${MARIADB_ROOT_PASSWORD:-$MYSQL_ROOT_PASSWORD}" "$c" -uroot -N -B -e "$Q"' 2>/dev/null)
          if [ -n "$res" ]; then add_dbs "MySQL/MariaDB" "docker:$name" "$res"; else notes="${notes}MySQL/MariaDB in container $name: could not log in (password not in environment)"$'\n'; fi ;;
        *redis*|*valkey*)
          res=$(t docker exec "$name" sh -c 'redis-cli info keyspace 2>/dev/null || valkey-cli info keyspace' 2>/dev/null | grep -E '^db[0-9]+:' | sed -E 's/^(db[0-9]+):keys=([0-9]+).*/\1 \2keys/')
          [ -n "$res" ] && add_dbs "Redis" "docker:$name" "$res" ;;
      esac
    done <<<"$CONTAINERS"
  fi
  [ ${#DBS[@]} -eq 0 ] && [ -z "$notes" ] && return
  section "DATABASES"
  if [ ${#DBS[@]} -gt 0 ]; then
    printf '    %s%-15s %-24s %-30s %s%s\n' "$B" "ENGINE" "WHERE" "DATABASE" "SIZE (MB)" "$R"
    local d e w n s
    for d in "${DBS[@]}"; do IFS=$'\t' read -r e w n s <<<"$d"; printf '    %-15s %-24s %-30s %s\n' "$e" "${w:0:24}" "${n:0:30}" "$s"; done
  fi
  [ -n "$notes" ] && printf '%s' "$notes" | while read -r l; do note "$l"; done
}

# ------------------------------------------------------------------- backups --
BACKUP_RE='backup|restic|borg|rsnapshot|duplicati|duplicity|kopia|bacula|bareos|urbackup|vzdump|veeam|rclone|pgbackrest|barman|xtrabackup|mariabackup|mysqldump|pg_dump|automysqlbackup|sanoid|syncoid|zrepl|znapzend|timeshift|rdiff|bup'
report_backups() {
  section "BACKUPS"
  local tm svc last res age
  # systemd timers
  if have systemctl && [ -d /run/systemd/system ]; then
    while read -r tm; do
      svc=$(systemctl show -p Triggers --value "$tm" 2>/dev/null)
      last=$(systemctl show -p LastTriggerUSec --value "$tm" 2>/dev/null)
      res=$(systemctl show -p Result --value "$svc" 2>/dev/null)
      [ "$last" = "n/a" ] || [ -z "$last" ] && last="never"
      BACKUPS+=("systemd timer"$'\t'"$tm"$'\t'"$last"$'\t'"${res:-?}")
      if [ "$last" = never ]; then flag WARN "Backups" "Backup timer $tm has never run"
      else
        age=$(days_since "$(awk '{print $2, $3}' <<<"$last")")
        [ -n "$age" ] && [ "$age" -gt 2 ] && flag WARN "Backups" "Backup timer $tm last ran $age days ago"
      fi
      [ -n "$res" ] && [ "$res" != success ] && flag WARN "Backups" "Last run of $svc failed (result: $res)"
    done < <(systemctl list-timers --all --no-legend --no-pager 2>/dev/null | grep -oE '[a-zA-Z0-9@._-]+\.timer' | grep -iE "$BACKUP_RE")
  fi
  # cron
  if [ "$IS_ROOT" = 1 ]; then
    local line lastrun=""
    while read -r line; do
      [ -z "$line" ] && continue
      if have journalctl; then
        local word; word=$(grep -oiE "$BACKUP_RE" <<<"$line" | head -1)
        lastrun=$(t journalctl --since "-14 days" -t CRON -t cron -t crond --no-pager -q -o short-iso 2>/dev/null | grep -iF "$word" | grep -i 'CMD' | tail -1 | awk '{print $1}')
      fi
      BACKUPS+=("cron"$'\t'"${line:0:120}"$'\t'"${lastrun:-unknown}"$'\t'"?")
    done < <( { grep -hvE '^\s*(#|$|[A-Z_]+=)' /etc/crontab /etc/cron.d/* 2>/dev/null
                cat /var/spool/cron/crontabs/* /var/spool/cron/* 2>/dev/null | grep -vE '^\s*(#|$|[A-Z_]+=)'
                for f in /etc/cron.daily/* /etc/cron.weekly/*; do [ -f "$f" ] && echo "$f"; done; } | grep -iE "$BACKUP_RE" | sort -u )
  fi
  # Proxmox vzdump
  if [ -r /var/log/pve/tasks/index ]; then
    local upid st
    read -r upid _ st < <(grep ':vzdump:' /var/log/pve/tasks/index | tail -1)
    if [ -n "$upid" ]; then
      last=$(date -d "@$((16#$(cut -d: -f5 <<<"$upid")))" '+%Y-%m-%d %H:%M' 2>/dev/null)
      BACKUPS+=("Proxmox vzdump"$'\t'"last backup task"$'\t'"$last"$'\t'"$st")
      [ "$st" != OK ] && flag WARN "Backups" "Last Proxmox backup task ended with: $st"
      age=$(days_since "$last"); [ -n "$age" ] && [ "$age" -gt 2 ] && flag WARN "Backups" "Last Proxmox backup ran $age days ago"
    fi
  fi
  # Veeam agent
  if have veeamconfig && [ "$IS_ROOT" = 1 ]; then
    local vs; vs=$(t veeamconfig session list 2>/dev/null | grep -E 'Backup' | tail -1)
    [ -n "$vs" ] && BACKUPS+=("Veeam"$'\t'"last session"$'\t'"$(awk '{print $(NF-3), $(NF-2)}' <<<"$vs")"$'\t'"$(awk '{print $4}' <<<"$vs")")
  fi
  # backup containers
  local c name image
  while IFS=$'\t' read -r c name image _; do
    [ -n "$name" ] && grep -qiE "$BACKUP_RE" <<<"$image" && BACKUPS+=("container"$'\t'"$name ($image)"$'\t'"see container logs"$'\t'"?")
  done <<<"$CONTAINERS"
  # Proxmox Backup Server itself
  grep -q 'proxmox-backup' <<<"$UNITS" && BACKUPS+=("Proxmox Backup Server"$'\t'"this server stores backups"$'\t'"-"$'\t'"-")

  if [ ${#BACKUPS[@]} -eq 0 ]; then
    note "No backup jobs found (checked systemd timers, cron, Proxmox, Veeam and backup containers)."
    flag WARN "Backups" "No backup job found on this server — check that it is backed up from somewhere else"
    return
  fi
  printf '    %s%-15s %-55s %-26s %s%s\n' "$B" "TYPE" "JOB" "LAST RUN" "RESULT" "$R"
  local b ty j l r
  for b in "${BACKUPS[@]}"; do IFS=$'\t' read -r ty j l r <<<"$b"; printf '    %-15s %-55s %-26s %s\n' "$ty" "${j:0:55}" "${l:0:26}" "$r"; done
}

report_security() {
  section "FIREWALL & SECURITY"
  local fw=0 active=0
  if have ufw && [ "$IS_ROOT" = 1 ]; then
    local s; s=$(ufw status 2>/dev/null)
    kv "ufw" "$(head -1 <<<"$s" | cut -d: -f2 | sed 's/^ *//')"
    grep -q 'Status: active' <<<"$s" && { active=1; grep -vE '^(Status|To|--|$)' <<<"$s" | head -30 | indent; }
    fw=1
  fi
  if have firewall-cmd && firewall-cmd --state >/dev/null 2>&1; then
    kv "firewalld" "running — zone $(firewall-cmd --get-default-zone 2>/dev/null): $(firewall-cmd --list-services 2>/dev/null) $(firewall-cmd --list-ports 2>/dev/null)"
    fw=1; active=1
  fi
  if have nft && [ "$IS_ROOT" = 1 ]; then
    local rs n; rs=$(nft list ruleset 2>/dev/null)
    n=$(grep -cE '^\s+(ip|ip6|tcp|udp|iif|iifname|oif|ct|meta|counter|jump|accept|drop|reject)' <<<"$rs")
    kv "nftables" "${n:-0} rules loaded"; fw=1
    grep -qE 'hook input.*policy drop|chain (INPUT|input).*\{|ufw-|f2b-|inet firewalld' <<<"$rs" && grep -qE 'hook input' <<<"$rs" && [ "${n:-0}" -gt 0 ] && active=1
  elif have iptables && [ "$IS_ROOT" = 1 ]; then
    local n; n=$(iptables -S INPUT 2>/dev/null | grep -c '^-A')
    kv "iptables" "$n INPUT rules, policy $(iptables -S INPUT 2>/dev/null | awk '/^-P/{print $3}')"; fw=1
    { [ "$n" -gt 0 ] || iptables -S INPUT 2>/dev/null | grep -q '^-P INPUT DROP'; } && active=1
  fi
  [ "$fw" = 0 ] && note "Firewall status not readable (need root) or no firewall tool installed."
  [ "$IS_ROOT" = 1 ] && [ "$active" = 0 ] && flag WARN "Security" "No active host firewall found (ufw/firewalld/nftables/iptables) — fine only if a network firewall protects this server"
  if [ -r /etc/ssh/sshd_config ] && have sshd; then
    local cfg root pw port
    cfg=$(sshd -T 2>/dev/null)
    root=$(awk '/^permitrootlogin/{print $2}' <<<"$cfg"); pw=$(awk '/^passwordauthentication/{print $2}' <<<"$cfg")
    port=$(awk '/^port /{print $2}' <<<"$cfg" | paste -sd ' ' -)
    if [ -n "$root" ]; then
      kv "SSH" "port $port, root login: $root, password auth: $pw"
      [ "$root" = yes ] && [ "$pw" = yes ] && flag WARN "Security" "SSH: root can log in with a password (brute-force target)"
      [ "$root" != yes ] && [ "$pw" = yes ] && flag INFO "Security" "SSH: password logins are allowed (keys only is safer)"
    fi
  fi
  have getenforce && kv "SELinux" "$(getenforce 2>/dev/null)"
  if have aa-status && [ "$IS_ROOT" = 1 ]; then kv "AppArmor" "$(aa-status --enabled 2>/dev/null && echo enabled || echo disabled)"; fi
  local u0; u0=$(awk -F: '$3==0 && $1!="root"{print $1}' /etc/passwd | paste -sd ' ' -)
  [ -n "$u0" ] && flag CRIT "Security" "Accounts other than root have UID 0 (full root rights): $u0"
  if [ "$IS_ROOT" = 1 ] && [ -r /etc/shadow ]; then
    local ep; ep=$(awk -F: '$2=="" {print $1}' /etc/shadow | paste -sd ' ' -)
    [ -n "$ep" ] && flag CRIT "Security" "Accounts with an EMPTY password: $ep"
  fi
  if have systemctl && [ -d /run/systemd/system ]; then
    local failed; failed=$(systemctl --failed --no-legend --plain --no-pager 2>/dev/null | awk '{print $1}')
    if [ -n "$failed" ]; then
      kv "Failed services" "$(paste -sd ' ' - <<<"$failed")"
      local fu; while read -r fu; do flag WARN "Services" "systemd unit $fu has failed"; done <<<"$failed"
    else kv "Failed services" "none"; fi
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
            done; } | grep -vE 'run-parts|e2scrub|popularity-contest|sa1|debian-sa1|sessionclean' | head -40)
    [ -n "$cr" ] && { any=1; sub "Cron jobs"; echo "$cr" | cut -c1-140 | indent; }
  fi
  if have systemctl && [ -d /run/systemd/system ]; then
    local tm
    tm=$(systemctl list-timers --all --no-legend --no-pager 2>/dev/null | grep -oE '[a-zA-Z0-9@._-]+\.timer' \
        | grep -vE '^(apt-|dpkg-|e2scrub|fstrim|logrotate|man-db|motd-news|systemd-|fwupd|snapd|ua-|update-notifier|sysstat|plocate|mlocate|dnf-makecache|unbound-anchor|phpsessionclean|apport|certbot|anacron|raid-check|mdcheck|mdmonitor-oneshot)' \
        | paste -sd ' ' -)
    [ -n "$tm" ] && { any=1; sub "Non-standard systemd timers"; fold -s -w 90 <<<"$tm" | indent; }
  fi
  [ "$any" = 0 ] && note "No custom cron jobs or timers found."
  [ "$IS_ROOT" = 0 ] && note "(cron tables need root)"
}

report_custom_services() {
  have systemctl || return
  local custom u
  custom=$(find /etc/systemd/system -maxdepth 1 -type f -name '*.service' -printf '%f\n' 2>/dev/null | sort)
  [ -z "$custom" ] && return
  section "CUSTOM SYSTEMD SERVICES (written by an admin)"
  for u in $custom; do printf '    %-40s %s\n' "$u" "$(systemctl is-active "$u" 2>/dev/null)"; done
}

# ------------------------------------------------- match against the catalog --
container_version() { # container name -> version from CINFO
  local c; for c in "${CINFO[@]}"; do [ "$(cut -f2 <<<"$c")" = "$1" ] && { cut -f10 <<<"$c"; return; }; done
}
nextcloud_in_container() { # name -> version (reads version.php inside the container)
  [ "$NOLOGIN" = 1 ] && return
  t docker exec "$1" sh -c 'cat /var/www/html/version.php /app/www/public/version.php /config/www/nextcloud/version.php 2>/dev/null' 2>/dev/null \
    | grep -oE "OC_VersionString = '[^']+'" | head -1 | cut -d"'" -f2
}

detect_services() {
  local cat_ name preg ureg ireg ev hits pids ports n origins ver label onlysnap wl
  while IFS=';' read -r cat_ name preg ureg ireg; do
    [ -z "$cat_" ] && continue
    ev=""; ver=""; label="$name"; onlysnap=""; wl=""
    if [ "$preg" != "-" ]; then
      hits=$(RE="$preg" awk -F'\t' 'BEGIN{re=tolower(ENVIRON["RE"])} (tolower($2) ~ re || tolower($3) ~ re) {print $1 "\t" $2 "\t" $4}' <<<"$PROCS" 2>/dev/null)
      if [ -n "$hits" ]; then
        n=$(wc -l <<<"$hits")
        wl="$wl$(cut -f3 <<<"$hits" | sort -u)"$'\n'
        pids=$(cut -f1 <<<"$hits" | paste -sd '|' -)
        ports=$(RE="pid=($pids)," awk -F'\t' '$3 ~ ENVIRON["RE"] {print $2}' <<<"$LISTEN" | sed -E 's/.*:([0-9]+)$/\1/' | sort -nu | paste -sd ',' -)
        origins=$(cut -f3 <<<"$hits" | sort | uniq -c | awk '{printf "%s%s ×%d", s, $2, $1; s=", "}')
        ev="process $(cut -f2 <<<"$hits" | sort -u | head -3 | paste -sd '/' -) ×$n"
        [ "$origins" != "host ×$n" ] && ev="$ev [$origins]"
        ev="$ev${ports:+, ports $ports}"
        if awk -F'\t' '$3=="host"{f=1} END{exit !f}' <<<"$hits"; then
          ver=$(version_of "$name")
        else
          local o; o=$(cut -f3 <<<"$hits" | sort -u)
          if [ "$(wc -l <<<"$o")" = 1 ] && [[ $o == snap:* ]]; then
            onlysnap=${o#snap:}; ver=$(snap_version "$onlysnap")
            label="$name (part of snap: $onlysnap)"
          fi
        fi
      fi
    fi
    if [ "$ureg" != "-" ] && [ -n "$UNITS" ]; then
      hits=$(grep -Ei -- "$ureg" <<<"$UNITS" | head -3 | paste -sd ' ' -)
      if [ -n "$hits" ]; then ev="${ev:+$ev; }unit $hits"; [ -z "$onlysnap" ] && wl="${wl}host"$'\n'; [ -z "$ver" ] && [ -z "$onlysnap" ] && ver=$(version_of "$name"); fi
    fi
    if [ "$ireg" != "-" ] && [ -n "$CONTAINERS" ]; then
      hits=$(RE="$ireg" awk -F'\t' 'BEGIN{re=tolower(ENVIRON["RE"])} tolower($3) ~ re {print $2 "\t" $3 "\t" $1}' <<<"$CONTAINERS" | head -3)
      if [ -n "$hits" ]; then
        wl="$wl$(awk -F'\t' '{print $3 ":" $1}' <<<"$hits")"$'\n'
        ev="${ev:+$ev; }container $(awk -F'\t' '{printf "%s%s (%s)", s, $1, $2; s=", "}' <<<"$hits")"
        if [ -z "$ver" ]; then
          local cname; cname=$(head -1 <<<"$hits" | cut -f1)
          [ "$name" = Nextcloud ] && ver=$(nextcloud_in_container "$cname")
          [ -z "$ver" ] && ver=$(container_version "$cname")
        fi
      fi
    fi
    [ -n "$ev" ] && found "$cat_" "$label" "$ev" "$ver" "$(sort -u <<<"$wl" | awk '$0=="host"{print; next} {r=r $0 "\n"} END{printf "%s", r}' | fmt_where)"
  done <<<"$CATALOG"

  # --- special checks
  if have wg && [ "$IS_ROOT" = 1 ]; then
    local wgi; wgi=$(wg show interfaces 2>/dev/null)
    [ -n "$wgi" ] && found "VPN" "WireGuard" "interfaces: $wgi"
  elif have ip && ip link show type wireguard 2>/dev/null | grep -q .; then
    found "VPN" "WireGuard" "interfaces: $(ip -o link show type wireguard | awk -F': ' '{print $2}' | paste -sd ' ' -)"
  fi
  local nc
  for nc in /var/www/nextcloud /var/www/html/nextcloud /var/www/html /usr/share/nextcloud /srv/nextcloud /opt/nextcloud /usr/share/webapps/nextcloud; do
    if [ -f "$nc/occ" ] && [ -f "$nc/version.php" ]; then
      found "Cloud / collab" "Nextcloud (host install)" "$nc" "$(grep -oE "OC_VersionString = '[^']+'" "$nc/version.php" | cut -d"'" -f2)" "host: $nc"
    fi
  done
  # Snaps: Nextcloud and every other snap that runs services
  local s sn sv sc ss
  for s in "${SNAPS[@]}"; do
    IFS=$'\t' read -r sn sv sc ss <<<"$s"
    if [ "$sn" = nextcloud ]; then found "Cloud / collab" "Nextcloud (snap)" "snap nextcloud ($sc), services: ${ss:-none running}" "$sv" "snap: nextcloud"; continue; fi
    [ -z "$ss" ] && continue
    printf '%s\n' "${FOUND[@]}" | grep -qE "snap: $sn\)|snap\.$sn\.|snap:$sn " && continue
    found "Snap apps" "$sn" "snap ($sc), services: $ss" "$sv" "snap: $sn"
  done
  if [ "$QUICK" = 0 ]; then
    local wp
    wp=$(find /var/www /srv /home -maxdepth 4 -name wp-config.php 2>/dev/null | head -5 | xargs -r -n1 dirname | paste -sd ' ' -)
    [ -n "$wp" ] && found "Cloud / collab" "WordPress (host install)" "$wp" "" "host: $wp"
  fi
  if [ -r /etc/exports ] && grep -qvE '^\s*(#|$)' /etc/exports && ! printf '%s\n' "${FOUND[@]}" | grep -q $'\tNFS server\t'; then
    found "File sharing" "NFS server" "exports configured in /etc/exports (service may be stopped)"
  fi
}

report_warnings() {
  section "WARNINGS — THINGS TO CHECK"
  if [ ${#WARNINGS[@]} -eq 0 ]; then note "No problems found."; return; fi
  local sev area msg col cnt_c=0 cnt_w=0 cnt_i=0
  while IFS=$'\t' read -r sev area msg; do
    case "$sev" in CRIT) col=$RED$B; cnt_c=$((cnt_c+1));; WARN) col=$YEL; cnt_w=$((cnt_w+1));; *) col=$D; cnt_i=$((cnt_i+1));; esac
    printf '  %s%-4s%s %-16s %s\n' "$col" "$sev" "$R" "$area" "$msg"
  done < <(printf '%s\n' "${WARNINGS[@]}" | sort -u | awk -F'\t' '{o=($1=="CRIT")?1:($1=="WARN")?2:3; print o "\t" $0}' | sort -t$'\t' -k1,1n -k3,3 -k4,4 | cut -f2-)
  printf '\n  %s%d critical, %d warnings, %d notes%s\n' "$B" "$cnt_c" "$cnt_w" "$cnt_i" "$R"
}

report_summary() {
  section "SUMMARY — DETECTED SERVER SOFTWARE"
  if [ ${#FOUND[@]} -eq 0 ]; then note "Nothing recognised."; return; fi
  local last="" c n e v w
  printf '  %s%-36s %-16s %s%s\n' "$D" "" "VERSION" "RUNS ON" "$R"
  while IFS=$US read -r c n e v w; do
    if [ "$c" != "$last" ]; then printf '\n  %s%s%s\n' "$B$GRN" "$c" "$R"; last="$c"; fi
    [ ${#n} -gt 34 ] && n="${n:0:33}…"
    printf '    %s✔%s %-34s %s%-16s%s %s\n' "$GRN" "$R" "$n" "$B" "${v:0:16}" "$R" "$w"
    [ "$VERBOSE" = 1 ] && printf '      %s%s%s\n' "$D" "$e" "$R"
  done < <(printf '%s\n' "${FOUND[@]}" | sort -t$'\t' -k1,1 -k2,2 -u | tr '\t' "$US")

  section "UNRECOGNISED LISTENERS (worth a look)"
  local known proto addr proc pn unknown=""
  known=$(printf '%s\n' "${FOUND[@]}" | grep -oE 'process [^ ]+' | sed 's/process //' | tr '/' '\n' | sort -u)
  while IFS=$'\t' read -r proto addr proc; do
    [ -z "$addr" ] && continue
    pn=$(grep -oE '"[^"]+"' <<<"$proc" | head -1 | tr -d '"')
    if [ -z "$pn" ]; then unknown="$unknown$proto $addr (process unknown$NONROOT_HINT)"$'\n'; continue; fi
    grep -qxF "$pn" <<<"$known" && continue
    case "$pn" in systemd|systemd-resolve|systemd-network|systemd-timesyn|init|sshd|docker-proxy|rootlessport|conmon|containerd|dhclient|dhcpcd|NetworkManager|cupsd|avahi-daemon|chronyd|rpcbind|rpc.statd|master|kubelet|kube-proxy) continue ;; esac
    unknown="$unknown$proto $addr  ->  $pn"$'\n'
  done <<<"$LISTEN"
  if [ -n "$unknown" ]; then printf '%s' "$unknown" | sort -u | indent; else note "None — every listening port is accounted for."; fi
}

# =============================================================================
#  JSON output
# =============================================================================
jstr() {
  local s=$1
  s=${s//\\/\\\\}; s=${s//\"/\\\"}; s=${s//$'\n'/\\n}; s=${s//$'\t'/\\t}; s=${s//$'\r'/}
  s=${s//$'\e'/}; s=$(tr -d '\000-\010\013\014\016-\037' <<<"$s")
  printf '"%s"' "$s"
}
# jrows "key1 key2 ..." < tab-separated rows  ->  JSON array of objects
jrows() {
  local -a keys; read -r -a keys <<<"$1"
  local line first=1 i
  local -a f
  printf '['
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    split_row "$line"; f=("${F[@]}")
    [ $first = 1 ] && first=0 || printf ','
    printf '{'
    for i in "${!keys[@]}"; do
      [ "$i" -gt 0 ] && printf ','
      printf '"%s":%s' "${keys[$i]}" "$(jstr "${f[$i]:-}")"
    done
    printf '}'
  done
  printf ']'
}
emit_json() { # $1 = text report
  local cr=0 wr=0 w
  for w in "${WARNINGS[@]}"; do case "${w%%$'\t'*}" in CRIT) cr=$((cr+1));; WARN) wr=$((wr+1));; esac; done
  printf '{"script_version":%s,"generated":%s,"root":%s,' "$(jstr "$VERSION")" "$(jstr "$(date -Is)")" "$([ "$IS_ROOT" = 1 ] && echo true || echo false)"
  printf '"host":%s,' "$(jstr "$(hostname -f 2>/dev/null || cat /proc/sys/kernel/hostname)")"
  printf '"counts":{"critical":%d,"warnings":%d,"services":%d},' "$cr" "$wr" "${#FOUND[@]}"
  printf '"facts":'; printf '%s\n' "${FACTS[@]}" | jrows "section key value"; printf ','
  printf '"services":'; printf '%s\n' "${FOUND[@]}" | sort -u | jrows "category name evidence version where"; printf ','
  printf '"warnings":'; printf '%s\n' "${WARNINGS[@]}" | sort -u | jrows "severity area message"; printf ','
  printf '"listening":'; jrows "proto address process" <<<"$LISTEN"; printf ','
  printf '"containers":'; printf '%s\n' "${CINFO[@]}" | jrows "runtime name image restart health privileged docker_socket mounts image_created version"; printf ','
  printf '"snaps":'; printf '%s\n' "${SNAPS[@]}" | jrows "name version channel services"; printf ','
  printf '"databases":'; printf '%s\n' "${DBS[@]}" | jrows "engine where database size_mb"; printf ','
  printf '"backups":'; printf '%s\n' "${BACKUPS[@]}" | jrows "type job last_run result"; printf ','
  printf '"certificates":'; printf '%s\n' "${CERTS[@]}" | jrows "name file expires days_left"; printf ','
  printf '"report_text":%s}\n' "$(jstr "$1")"
}

# =============================================================================
#  Main
# =============================================================================
main() {
  collect_container_ids
  PROCS=$(collect_procs)
  UNITS=$(collect_units)
  LISTEN=$(collect_listen)
  CONTAINERS=$(collect_containers)
  collect_container_details
  collect_snaps

  report_header
  report_system
  report_updates
  report_disks
  report_listening
  report_containers
  report_snaps
  report_shares
  report_websites
  report_databases
  report_backups
  report_security
  report_scheduled
  report_custom_services
  detect_services
  report_summary
  report_warnings
  printf '\n%sDone.%s Read-only inspection — nothing on this server was changed.\n' "$D" "$R"
}

if [ "$JSON" = 1 ] || [ -n "$OUTFILE" ]; then
  TMP=$(mktemp) || exit 1
  trap 'rm -f "$TMP"' EXIT
  main > "$TMP" 2>&1          # runs in this shell, so the collected data stays available
  if [ -n "$OUTFILE" ]; then sed 's/\x1B\[[0-9;]*[mK]//g' "$TMP" > "$OUTFILE"; fi
  if [ "$JSON" = 1 ]; then emit_json "$(cat "$TMP")"
  else cat "$TMP"; printf 'Report saved to %s\n' "$OUTFILE"; fi
else
  main
fi
exit 0
