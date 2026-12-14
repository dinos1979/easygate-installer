#!/usr/bin/env bash
# =============================================================================
# EasyGate - Gateway setup (Ubuntu Server 26.04 LTS, single network interface)
#
# Installs WireGuard, creates the outbound tunnel to the EasyGate server,
# applies the gateway firewall + NAT, and creates the 'easyadmin' account that
# the server may use (over the tunnel only) to manage this gateway.
#
# Safe to run again: the WireGuard private key is kept, everything else is
# rewritten from the parameters.
#
# Usage (as root):
#   sudo bash easygate-gateway-setup.sh \
#        --server-pubkey <server WireGuard public key for this customer> \
#        [--server easygate.easytech.com.cy] [--tenant 1] [--port 51001] \
#        [--approved "192.168.1.0/24 10.10.0.0/16"] \
#        --admin-key "ssh-ed25519 AAAA... easygate-portal" \
#        [--mgmt-from "10.0.0.0/24"] [--hostname easygate-gw-cust1] \
#        [--no-mgmt-ssh] [--restart-after 180] [--tcp-port 443] \
#        [--retry-every 600] [--retry-then 1200] [--retry-last 3600] \
#        [--retry-count 5] [--udp-check 1800]
#
# --restart-after: restart the tunnel when the server has not answered for this
# many seconds (90-3600, default 180; 0 = never). See section 8.
# --tcp-port: TCP 443 fallback for sites that block UDP (default 443; 0 = off on
# this gateway). Whether it may be used is decided on the server. See section 8a.
# While the server is lost the gateway tries UDP then TCP every --retry-every s
# (120-3600, default 600) for --retry-count tries (1-50, default 5), then every
# --retry-then s (120-7200, default 1200) for as many, then every --retry-last s
# (300-86400, default 3600). --udp-check: on the TCP fallback, check UDP this often
# (300-14400 s, default 1800; doubles up to 4 h while UDP keeps failing). From v0.4.5.
#
# From v0.4.9 the gateway also checks its devices itself while the server cannot
# reach it (easygate-localcheck.service, section 8c) and keeps the results for the
# server. The list of devices and the settings come from the server (portal:
# Administration > Settings > Monitoring > Gateway buffer); nothing to set here.
#
# From v0.5.0 the gateway checks its devices all the time (MODE=always, set by the
# server): the checks stay on the site's LAN and the server only reads the results
# through the tunnel (TCP 9180 on the tunnel address, easygate-report.socket).
#
# From v0.6.0 a Zabbix proxy (8.0 LTS, active) is installed (section 8d). It stays off until the
# server sends its settings (portal: Administration > Settings > Monitoring > Zabbix); then it polls
# the site's switches and receives the Zabbix agents of its servers on TCP 10051 (site subnets only).
# From v0.6.1 fping is installed with it (the ping items of the Zabbix templates need it).
#
# From v0.7.0 the gateway receives the syslog (UDP 514) and SNMPv3 informs (UDP 162) of the site's
# devices (section 8e, rsyslog + snmptrapd), keeps them and the server reads them through the tunnel.
# Off until the server sends its settings (portal: Administration > Settings > Monitoring > Syslog and
# traps); only the site's subnets are let in.
#
# At the end it prints an ENROLLMENT CODE (EG1....) to paste into the portal:
# it carries the gateway WireGuard key, site IP, LAN and the SSH host key.
# =============================================================================
set -euo pipefail
VERSION="0.7.1"   # = the EasyGate server version (same number in both repositories)

# v0.7.1: Ubuntu's automatic updates (unattended-upgrades) may hold the package lock while this runs (Nissiblu,
# 2026-12-14: every "apt-get install" failed at once and Zabbix / syslog were skipped). apt waits for the dpkg lock with
# DPkg::Lock::Timeout; "apt-get update" does not wait for the package lists' lock (tested with apt 3.2), so apt_update
# tries again while that lock is held (and only then: any other failure is reported at once).
APT_LOCK=(-o DPkg::Lock::Timeout=900)
apt_update() {
  local i err
  for ((i = 0; i < 90; i++)); do
    err=$(LC_ALL=C apt-get "${APT_LOCK[@]}" -q update 2>&1 >/dev/null) && return 0
    [[ "$err" == *"Could not get lock"* ]] || { printf '%s\n' "$err" >&2; return 1; }
    (( i )) || echo "waiting for the package lists (another apt, e.g. the automatic updates, is running)..." >&2
    sleep 10
  done
  printf '%s\n' "$err" >&2
  return 1
}
# ---- Defaults ---------------------------------------------------------------
TENANT_ID=1
RESTART_AFTER=180
TCP_PORT=443
RETRY_EVERY=600
RETRY_THEN=1200
RETRY_LAST=3600
RETRY_COUNT=5
UDP_CHECK=1800
TCP_LOCAL=51820   # easygate-tcp listens on 127.0.0.1:$TCP_LOCAL (UDP) for wg0 (section 8a)
PORT=""
SERVER="easygate.easytech.com.cy"
SERVER_ADDR=""
SERVER_PUBKEY=""
APPROVED=""
MGMT_FROM=""
NEW_HOSTNAME=""
MGMT_SSH=yes
ADMIN_USER="easyadmin"
# File services for network devices (section 8b): TFTP / HTTP root, and the SFTP / SCP account locked into its jail
FILES_ROOT="/srv/easygate-files"
FILES_JAIL="/srv/easygate-sftp"
FILES_USER="files"
# Public key(s) allowed to log in as $ADMIN_USER over the tunnel: the EasyGate portal's own
# management key, given by the portal with --admin-key (no key is built into the script).
ADMIN_KEYS=()

log()  { printf '\e[1;34m[easygate]\e[0m %s\n' "$*"; }
warn() { printf '\e[1;33m[warning]\e[0m %s\n' "$*" >&2; }
die()  { printf '\e[1;31m[error]\e[0m %s\n' "$*" >&2; exit 1; }

# File helpers. Ubuntu 26.04 ships the Rust coreutils (uutils), whose "install" cannot read
# /dev/stdin on some versions ("install: No such file or directory"), so files are written
# with plain shell redirection instead.
put() {   # put <mode> <file> [owner:group]  - writes stdin to <file> atomically
  local tmp
  tmp=$(mktemp "$(dirname "$2")/.easygate.XXXXXX")   # created mode 600
  cat > "$tmp"
  chmod "$1" "$tmp"
  if [[ -n "${3:-}" ]]; then chown "$3" "$tmp"; fi
  mv -f "$tmp" "$2"
}
mkd() {   # mkd <mode> <dir> [owner:group]
  mkdir -p "$2"
  chmod "$1" "$2"
  if [[ -n "${3:-}" ]]; then chown "$3" "$2"; fi
}

usage() { sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }

# ---- Arguments --------------------------------------------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --server)         SERVER="${2:-}"; shift 2 ;;
    --server-pubkey)  SERVER_PUBKEY="${2:-}"; shift 2 ;;
    --tenant)         TENANT_ID="${2:-}"; shift 2 ;;
    --port)           PORT="${2:-}"; shift 2 ;;
    --approved)       APPROVED="${2:-}"; shift 2 ;;
    --mgmt-from)      MGMT_FROM="${2:-}"; shift 2 ;;
    --hostname)       NEW_HOSTNAME="${2:-}"; shift 2 ;;
    --admin-key)      ADMIN_KEYS+=("${2:-}"); shift 2 ;;
    --no-mgmt-ssh)    MGMT_SSH=no; shift ;;
    --restart-after)  RESTART_AFTER="${2:-}"; shift 2 ;;
    --tcp-port)       TCP_PORT="${2:-}"; shift 2 ;;
    --retry-every)    RETRY_EVERY="${2:-}"; shift 2 ;;
    --retry-then)     RETRY_THEN="${2:-}"; shift 2 ;;
    --retry-last)     RETRY_LAST="${2:-}"; shift 2 ;;
    --retry-count)    RETRY_COUNT="${2:-}"; shift 2 ;;
    --udp-check)      UDP_CHECK="${2:-}"; shift 2 ;;
    -h|--help)        usage ;;
    *)                die "unknown option: $1 (use --help)" ;;
  esac
done

[[ $EUID -eq 0 ]] || die "run as root (sudo bash $0 ...)"
[[ -n "$SERVER" && -n "$SERVER_PUBKEY" ]] || usage
log "easygate-gateway-setup v${VERSION}"

# ---- Validation -------------------------------------------------------------
is_cidr() {
  python3 - "$1" <<'PY' 2>/dev/null
import ipaddress, sys
n = ipaddress.ip_network(sys.argv[1], strict=True)
sys.exit(0 if n.version == 4 else 1)
PY
}
in_net() {  # in_net <ip> <cidr>
  python3 -c 'import ipaddress,sys; sys.exit(0 if ipaddress.ip_address(sys.argv[1]) in ipaddress.ip_network(sys.argv[2]) else 1)' "$1" "$2" 2>/dev/null
}

[[ "$TENANT_ID" =~ ^[0-9]{1,3}$ ]] && (( TENANT_ID >= 1 && TENANT_ID <= 254 )) || die "--tenant must be 1-254"
[[ -n "$PORT" ]] || PORT=$((51000 + TENANT_ID))
[[ "$PORT" =~ ^[0-9]{4,5}$ ]] && (( PORT >= 1024 && PORT <= 65535 )) || die "--port invalid"
[[ "$SERVER" =~ ^[A-Za-z0-9.-]{1,253}$ ]] || die "--server must be an IPv4 address or DNS name"
if [[ ! "$SERVER" =~ ^[0-9.]+$ ]]; then
  SERVER_ADDR=$(getent ahostsv4 "$SERVER" | awk 'NR==1{print $1}')
  [[ -n "$SERVER_ADDR" ]] || die "cannot resolve $SERVER - check DNS (the name needs an A record)"
fi
[[ "$SERVER_PUBKEY" =~ ^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw480]=$ ]] || die "--server-pubkey is not a WireGuard public key"
[[ "$RESTART_AFTER" =~ ^[0-9]{1,4}$ ]] && (( RESTART_AFTER == 0 || (RESTART_AFTER >= 90 && RESTART_AFTER <= 3600) )) \
  || die "--restart-after must be 0 (never) or 90-3600 seconds"
[[ "$TCP_PORT" =~ ^[0-9]{1,5}$ ]] && (( TCP_PORT <= 65535 )) || die "--tcp-port must be 0 (off) or 1-65535"
[[ "$RETRY_EVERY" =~ ^[0-9]{3,4}$ ]] && (( RETRY_EVERY >= 120 && RETRY_EVERY <= 3600 )) || die "--retry-every must be 120-3600 seconds"
[[ "$RETRY_THEN" =~ ^[0-9]{3,4}$ ]] && (( RETRY_THEN >= 120 && RETRY_THEN <= 7200 )) || die "--retry-then must be 120-7200 seconds"
[[ "$RETRY_LAST" =~ ^[0-9]{3,5}$ ]] && (( RETRY_LAST >= 300 && RETRY_LAST <= 86400 )) || die "--retry-last must be 300-86400 seconds"
[[ "$RETRY_COUNT" =~ ^[0-9]{1,2}$ ]] && (( RETRY_COUNT >= 1 && RETRY_COUNT <= 50 )) || die "--retry-count must be 1-50"
[[ "$UDP_CHECK" =~ ^[0-9]{3,5}$ ]] && (( UDP_CHECK >= 300 && UDP_CHECK <= 14400 )) || die "--udp-check must be 300-14400 seconds"
[[ -z "$NEW_HOSTNAME" || "$NEW_HOSTNAME" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || die "--hostname invalid"
for k in "${ADMIN_KEYS[@]}"; do
  [[ "$k" =~ ^ssh-ed25519\ [A-Za-z0-9+/]{68}(\ [A-Za-z0-9@._-]{1,64})?$ ]] || die "--admin-key is not an ssh-ed25519 public key"
done
if [[ "$MGMT_SSH" == yes && ${#ADMIN_KEYS[@]} -eq 0 ]]; then
  die "--admin-key is required (copy the full command from the EasyGate portal), or use --no-mgmt-ssh"
fi
command -v python3 >/dev/null || die "python3 is required (installed by default on Ubuntu Server)"

# Tunnel /30 of tenant N: consecutive /30s from 100.96.1.0 (tenant 1 = 100.96.1.0/30, tenant 2 = 100.96.1.4/30 …),
# server .1 and gateway .2 of the block. The same rule is on the EasyGate server.
TUN_OFF=$(( (TENANT_ID - 1) * 4 ))
SERVER_TUN="100.96.$(( 1 + (TUN_OFF + 1) / 256 )).$(( (TUN_OFF + 1) % 256 ))"
GW_TUN="100.96.$(( 1 + (TUN_OFF + 2) / 256 )).$(( (TUN_OFF + 2) % 256 ))"

# ---- Detect the single LAN interface ----------------------------------------
LAN_IF=$(ip -4 route show default | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
[[ -n "$LAN_IF" ]] || die "no default route found - configure the network first"
LAN_NET=$(ip -4 route show dev "$LAN_IF" scope link proto kernel | awk 'NR==1{print $1}')
GW_IP=$(ip -4 -o addr show dev "$LAN_IF" | awk 'NR==1{split($4,a,"/"); print a[1]}')
DEF_ROUTER=$(ip -4 route show default | awk 'NR==1{print $3}')
[[ -n "$LAN_NET" && -n "$GW_IP" ]] || die "could not detect LAN subnet/IP on $LAN_IF"
if ip -4 -o addr show dev "$LAN_IF" | grep -q dynamic; then
  warn "$LAN_IF uses DHCP ($GW_IP). Use a DHCP reservation or a static IP so the gateway address never changes."
fi

[[ -n "$APPROVED" ]] || APPROVED="$LAN_NET"
for n in $APPROVED; do
  is_cidr "$n" || die "--approved: '$n' is not a valid IPv4 network (e.g. 192.168.1.0/24)"
  [[ "${n#*/}" -ge 8 ]] || die "--approved: '$n' is too broad (the gateway must never be an internet exit)"
done

# Management sources = LAN subnet + optional extras + the current SSH client (to avoid lock-out)
MGMT_SRCS="$LAN_NET"
for n in $MGMT_FROM; do
  is_cidr "$n" || die "--mgmt-from: '$n' is not a valid IPv4 network"
  MGMT_SRCS="$MGMT_SRCS $n"
done
if [[ -n "${SSH_CONNECTION:-}" ]]; then
  CLIENT_IP="${SSH_CONNECTION%% *}"
  if [[ "$CLIENT_IP" =~ ^[0-9.]+$ ]] && ! in_net "$CLIENT_IP" "$LAN_NET"; then
    warn "your SSH session comes from $CLIENT_IP (outside $LAN_NET) - adding it to management sources"
    MGMT_SRCS="$MGMT_SRCS $CLIENT_IP/32"
  fi
fi

log "Interface:        $LAN_IF ($GW_IP, LAN $LAN_NET, router $DEF_ROUTER)"
log "Server endpoint:  $SERVER:$PORT ${SERVER_ADDR:+($SERVER_ADDR) }(tenant $TENANT_ID, tunnel $GW_TUN -> $SERVER_TUN)"
log "Approved subnets: $APPROVED"
log "Local management: $MGMT_SRCS"
log "Mgmt SSH via VPN: $MGMT_SSH"
log "TCP fallback:     $( (( TCP_PORT > 0 )) && echo "$SERVER:$TCP_PORT when UDP is blocked (if the server allows it)" || echo "off (--tcp-port 0)")"

# ---- 1. Packages ------------------------------------------------------------
log "Installing packages..."
export DEBIAN_FRONTEND=noninteractive
apt_update
apt-get "${APT_LOCK[@]}" install -y -q wireguard-tools nftables openssh-server curl unattended-upgrades tftpd-hpa
systemctl enable --now unattended-upgrades >/dev/null 2>&1 || true
# file services are started only from the portal (section 8b): never at boot
systemctl disable --now tftpd-hpa >/dev/null 2>&1 || true

[[ -n "$NEW_HOSTNAME" ]] && hostnamectl set-hostname "$NEW_HOSTNAME"

# ---- 2. Admin account (key only, no password) -------------------------------
if ! id "$ADMIN_USER" >/dev/null 2>&1; then
  log "Creating user $ADMIN_USER..."
  adduser --disabled-password --comment "EasyGate admin" "$ADMIN_USER" >/dev/null
fi
usermod -aG sudo "$ADMIN_USER"
printf '%s\n' "$ADMIN_USER ALL=(ALL) NOPASSWD:ALL" | put 440 "/etc/sudoers.d/90-$ADMIN_USER"
mkd 700 "/home/$ADMIN_USER/.ssh" "$ADMIN_USER:$ADMIN_USER"
# Replaces any key from an older installer: only the keys given now may log in.
printf '%s\n' "${ADMIN_KEYS[@]}" | put 600 "/home/$ADMIN_USER/.ssh/authorized_keys" "$ADMIN_USER:$ADMIN_USER"
printf '%s\n' "$VERSION" | put 644 /etc/easygate-gateway.version

# ---- 3. WireGuard key (generated here, never leaves this machine) -----------
mkd 700 /etc/wireguard
if [[ ! -s /etc/wireguard/gw.key ]]; then
  log "Generating WireGuard key pair..."
  (umask 077; wg genkey > /etc/wireguard/gw.key)
fi
wg pubkey < /etc/wireguard/gw.key > /etc/wireguard/gw.pub
chmod 600 /etc/wireguard/gw.key; chmod 644 /etc/wireguard/gw.pub
GW_PUBKEY=$(cat /etc/wireguard/gw.pub)

# ---- 4. Tunnel configuration ------------------------------------------------
log "Writing /etc/wireguard/wg0.conf..."
put 600 /etc/wireguard/wg0.conf <<EOF
# EasyGate tunnel - generated $(date -Is) by easygate-gateway-setup.sh
[Interface]
Address = ${GW_TUN}/30
PostUp = wg set %i private-key /etc/wireguard/gw.key
MTU = 1420

[Peer]
# EasyGate server, tenant ${TENANT_ID}
PublicKey = ${SERVER_PUBKEY}
Endpoint = ${SERVER}:${PORT}
# Only the server tunnel IP: the customer LAN is never routed into the tunnel.
AllowedIPs = ${SERVER_TUN}/32
PersistentKeepalive = 25
EOF

# ---- 5. Kernel settings -----------------------------------------------------
put 644 /etc/sysctl.d/90-easygate.conf <<'EOF'
net.ipv4.ip_forward = 1
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
net.ipv6.conf.all.forwarding = 0
EOF
sysctl --system >/dev/null

# ---- 6. Firewall + NAT ------------------------------------------------------
join() { local IFS=", "; echo "$*"; }
# shellcheck disable=SC2086
APPROVED_ELEMS=$(join $APPROVED)
# shellcheck disable=SC2086
MGMT_ELEMS=$(join $MGMT_SRCS)

MGMT_TUNNEL_RULE="# management SSH over the tunnel disabled (--no-mgmt-ssh)"
if [[ "$MGMT_SSH" == yes ]]; then
  MGMT_TUNNEL_RULE="iifname \"wg0\" ip saddr \$SERVER_TUN ip daddr \$GW_TUN tcp dport 22 accept   # server management only"
fi

log "Writing /etc/nftables.conf..."
cat > /etc/nftables.conf.new <<EOF
#!/usr/sbin/nft -f
# EasyGate gateway firewall - generated $(date -Is) by easygate-gateway-setup.sh
flush ruleset

define LAN_IF     = "${LAN_IF}"
define SERVER_TUN = ${SERVER_TUN}
define GW_TUN     = ${GW_TUN}

table inet easygate {
  # Destinations the server may reach. Never 0.0.0.0/0 (no internet exit).
  set approved  { type ipv4_addr; flags interval; elements = { ${APPROVED_ELEMS} } }
  # Sources allowed to manage the gateway locally (SSH / web UI)
  set mgmt_src  { type ipv4_addr; flags interval; elements = { ${MGMT_ELEMS} } }
  # v0.6.0: the site's subnets whose Zabbix agents may send to the proxy on this gateway (section 8d). Filled by
  # easygate-zabbix from the server's settings; empty (closed) until Zabbix is turned on for this site.
  set zabbix_src { type ipv4_addr; flags interval; auto-merge; }
  # v0.7.0: the site's subnets whose devices may send syslog / SNMP informs to this gateway (section 8e). Filled by
  # easygate-events from the server's settings; empty (closed) until syslog and traps are turned on for this site.
  set events_src { type ipv4_addr; flags interval; auto-merge; }

  chain input {
    type filter hook input priority filter; policy drop;
    iif lo accept
    ct state invalid drop
    ct state established,related accept
    iifname "wg0" icmp type echo-request accept
    ${MGMT_TUNNEL_RULE}
    iifname "wg0" ip saddr \$SERVER_TUN ip daddr \$GW_TUN tcp dport 9180 accept   # the server reads the device check results
    iifname "wg0" limit rate 6/minute log prefix "easygate-in-deny: " drop
    iifname \$LAN_IF ip saddr @mgmt_src tcp dport { 22, 443 } accept
    iifname \$LAN_IF ip saddr @mgmt_src icmp type echo-request accept
    iifname \$LAN_IF udp sport 67 udp dport 68 accept              # DHCP replies
    iifname \$LAN_IF jump files_in                                 # file services, only while started (section 8b)
    iifname \$LAN_IF ip saddr @zabbix_src tcp dport 10051 accept   # Zabbix agents (active) send to the proxy (section 8d)
    iifname \$LAN_IF ip saddr @events_src udp dport { 162, 514 } accept   # syslog and SNMP informs of the site's devices (section 8e)
  }

  # Filled by easygate-files start (TFTP / HTTP / SFTP-SCP ports) and emptied by stop. Empty after every boot.
  chain files_in {
  }

  chain forward {
    type filter hook forward priority filter; policy drop;
    ct state invalid drop
    ct state established,related accept
    iifname "wg0" oifname \$LAN_IF ip saddr \$SERVER_TUN ip daddr @approved accept
    iifname "wg0" limit rate 6/minute log prefix "easygate-fwd-deny: " drop
  }

  chain output { type filter hook output priority filter; policy accept; }
}

table ip easygate_nat {
  chain postrouting {
    type nat hook postrouting priority srcnat;
    oifname \$LAN_IF ip saddr \$SERVER_TUN masquerade   # LAN devices see the gateway IP
  }
}
EOF
nft -c -f /etc/nftables.conf.new || die "firewall rules failed validation - nothing applied"
[[ -f /etc/nftables.conf && ! -f /etc/nftables.conf.pre-easygate ]] && cp -a /etc/nftables.conf /etc/nftables.conf.pre-easygate
mv /etc/nftables.conf.new /etc/nftables.conf
chmod 600 /etc/nftables.conf
systemctl enable nftables >/dev/null 2>&1
nft -f /etc/nftables.conf
log "Firewall applied."

# ---- 7. SSH: who may log in from where --------------------------------------
# LAN / management sources: any local user. Over the tunnel: only $ADMIN_USER from the server.
ALLOW=""
for n in $MGMT_SRCS; do ALLOW="$ALLOW *@$n"; done
[[ "$MGMT_SSH" == yes ]] && ALLOW="$ALLOW ${ADMIN_USER}@${SERVER_TUN}"
# the file-services account (section 8b): locked except while the portal has started SFTP / SCP
ALLOW="$ALLOW ${FILES_USER}"
put 644 /etc/ssh/sshd_config.d/80-easygate.conf <<EOF
# EasyGate - generated by easygate-gateway-setup.sh
PermitRootLogin no
X11Forwarding no
AllowUsers${ALLOW}
EOF
# SFTP / SCP for network devices: the '${FILES_USER}' account is locked into ${FILES_JAIL} (password set by the portal at
# each start). Its own file, ending with "Match all": a Match block would otherwise swallow the lines after it.
put 644 /etc/ssh/sshd_config.d/85-easygate-files.conf <<EOF
# EasyGate file services - generated by easygate-gateway-setup.sh
Match User ${FILES_USER}
    ChrootDirectory ${FILES_JAIL}
    PasswordAuthentication yes
    PubkeyAuthentication no
    KbdInteractiveAuthentication no
    AllowTcpForwarding no
    AllowAgentForwarding no
    AllowStreamLocalForwarding no
    PermitTunnel no
    PermitTTY no
    X11Forwarding no
Match all
EOF
sshd -t || { rm -f /etc/ssh/sshd_config.d/80-easygate.conf /etc/ssh/sshd_config.d/85-easygate-files.conf; die "sshd config invalid - reverted"; }
systemctl restart ssh

# ---- 8. Resilience: boot retry + DNS re-resolve -----------------------------
# wg-quick resolves the server name only once. If DNS is not ready at boot it fails,
# and if the server IP changes later the tunnel would stay on the old address.
mkd 755 /etc/systemd/system/wg-quick@wg0.service.d
put 644 /etc/systemd/system/wg-quick@wg0.service.d/easygate.conf <<'EOF'
[Unit]
After=network-online.target nss-lookup.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Restart=on-failure
RestartSec=30
# v0.4.4: the watchdog checks UDP right after every tunnel start (TCP fallback within ~15 s if UDP fails)
ExecStartPost=-/usr/bin/systemctl start --no-block easygate-watchdog.service
EOF

# Tunnel watchdog (replaces the re-resolve timer of installers up to v0.2.4).
systemctl disable --now easygate-reresolve.timer >/dev/null 2>&1 || true
rm -f /etc/systemd/system/easygate-reresolve.timer /etc/systemd/system/easygate-reresolve.service /usr/local/sbin/easygate-reresolve

put 755 /usr/local/sbin/easygate-watchdog <<'EOF'
#!/usr/bin/env bash
# EasyGate tunnel watchdog (run every 30 s by easygate-watchdog.timer).
#  - No handshake for > 135 s: re-resolve the server name (its IP may have changed).
#  - A check = a NEW handshake plus the server's answer to a time request through the tunnel (UDP 123 to .1, allowed
#    by the server), ~15 s. Some firewalls pass WireGuard data but drop the server's handshake reply, so data alone
#    does not count.
#  - Lost (v0.4.5): no reply for > RESTART_AFTER s (on UDP or on the TCP 443 fallback) -> a TRY:
#      1. UDP first: restart the tunnel (new UDP source port, so every firewall on the way builds a fresh session)
#         and check it; with RESTART_AFTER=0 the session is only reloaded, without a restart
#      2. then TCP 443 (TCP_PORT > 0): start easygate-tcp, point wg0 at it (127.0.0.1:TCP_LOCAL) and check it
#      3. both fail: wg0 stays on UDP (WireGuard keeps trying by itself) and the next try comes later: every
#         RETRY_EVERY s (default 600) for RETRY_COUNT tries (default 5), then every RETRY_THEN s (default 1200) for
#         RETRY_COUNT more, then every RETRY_LAST s (default 3600). Any handshake in between ends the wait and the count.
#  - Tunnel just started (Restart tunnel in the portal, update, boot; wg-quick's ExecStartPost runs the watchdog at
#    once): the same UDP-then-TCP try without a restart.
#  - On TCP and working, every PROBE_EVERY s (default 30 min, doubling up to 4 h while UDP keeps failing): check UDP with a fresh session
#    (peer removed and loaded again, TCP client stopped so nothing pulls wg0 back); works -> stay on UDP.
# Every restart is counted in /var/lib/easygate-gateway/watchdog.state, which the portal reads.
set -euo pipefail
IF=wg0; CONF=/etc/wireguard/wg0.conf; UNIT=wg-quick@wg0; TCP_UNIT=easygate-tcp
STATE_DIR=/var/lib/easygate-gateway; STATE=$STATE_DIR/watchdog.state
RESTART_AFTER=${RESTART_AFTER:-180}; RETRY_EVERY=${RETRY_EVERY:-600}; RETRY_THEN=${RETRY_THEN:-1200}
RETRY_LAST=${RETRY_LAST:-3600}; RETRY_COUNT=${RETRY_COUNT:-5}
TCP_PORT=${TCP_PORT:-0}; TCP_LOCAL=${TCP_LOCAL:-51820}
PROBE_EVERY=${PROBE_EVERY:-1800}; BACKOFF_MAX=14400
[[ "$RESTART_AFTER" =~ ^[0-9]{1,4}$ ]] || RESTART_AFTER=180
[[ "$PROBE_EVERY" =~ ^[0-9]{3,5}$ ]] && (( PROBE_EVERY >= 300 && PROBE_EVERY <= 14400 )) || PROBE_EVERY=1800
[[ "$RETRY_EVERY" =~ ^[0-9]{3,4}$ ]] && (( RETRY_EVERY >= 120 && RETRY_EVERY <= 3600 )) || RETRY_EVERY=600
[[ "$RETRY_THEN" =~ ^[0-9]{3,4}$ ]] && (( RETRY_THEN >= 120 && RETRY_THEN <= 7200 )) || RETRY_THEN=1200
[[ "$RETRY_LAST" =~ ^[0-9]{3,5}$ ]] && (( RETRY_LAST >= 300 && RETRY_LAST <= 86400 )) || RETRY_LAST=3600
[[ "$RETRY_COUNT" =~ ^[0-9]{1,2}$ ]] && (( RETRY_COUNT >= 1 && RETRY_COUNT <= 50 )) || RETRY_COUNT=5
LOST_AFTER=$(( RESTART_AFTER > 0 ? RESTART_AFTER : 180 ))
[[ "$TCP_PORT" =~ ^[0-9]{1,5}$ ]] || TCP_PORT=0
[[ "$TCP_LOCAL" =~ ^[0-9]{4,5}$ ]] || TCP_LOCAL=51820
RELAY="127.0.0.1:${TCP_LOCAL}"
[[ -f "$CONF" ]] || exit 0
ip link show "$IF" >/dev/null 2>&1 || exit 0            # down or failed: systemd retries wg-quick itself
systemctl is-active --quiet easygate-upgrade && exit 0   # an installer run restarts the tunnel itself

restarts=0; last_restart=0; last_reason=""; last_silence=0; fails=0
transport=udp; switched=0; fallbacks=0; probe_fails=0; retry_at=0; start_checked=0
if [[ -r "$STATE" ]]; then
  while IFS='=' read -r k v; do
    case "$k" in
      restarts)     if [[ "$v" =~ ^[0-9]{1,9}$ ]]; then restarts=$v; fi ;;
      last_restart) if [[ "$v" =~ ^[0-9]{1,12}$ ]]; then last_restart=$v; fi ;;
      last_reason)  if [[ "$v" =~ ^[a-z-]{1,40}$ ]]; then last_reason=$v; fi ;;
      last_silence) if [[ "$v" =~ ^[0-9]{1,9}$ ]]; then last_silence=$v; fi ;;
      fails)        if [[ "$v" =~ ^[0-9]{1,3}$ ]]; then fails=$v; fi ;;
      transport)    if [[ "$v" == udp || "$v" == tcp ]]; then transport=$v; fi ;;
      switched)     if [[ "$v" =~ ^[0-9]{1,12}$ ]]; then switched=$v; fi ;;
      fallbacks)    if [[ "$v" =~ ^[0-9]{1,9}$ ]]; then fallbacks=$v; fi ;;
      probe_fails)  if [[ "$v" =~ ^[0-9]{1,3}$ ]]; then probe_fails=$v; fi ;;
      retry_at)     if [[ "$v" =~ ^[0-9]{1,12}$ ]]; then retry_at=$v; fi ;;
      start_checked) if [[ "$v" =~ ^[0-9]{1,12}$ ]]; then start_checked=$v; fi ;;
    esac
  done < "$STATE"
fi
save() {
  mkdir -p "$STATE_DIR"; chmod 755 "$STATE_DIR"
  local tmp; tmp=$(mktemp "$STATE_DIR/.watchdog.XXXXXX")
  printf 'restarts=%s\nlast_restart=%s\nlast_reason=%s\nlast_silence=%s\nfails=%s\ntransport=%s\nswitched=%s\nfallbacks=%s\nprobe_fails=%s\nretry_at=%s\nstart_checked=%s\n' \
    "$restarts" "$last_restart" "$last_reason" "$last_silence" "$fails" "$transport" "$switched" "$fallbacks" \
    "$probe_fails" "$retry_at" "$start_checked" > "$tmp"
  chmod 644 "$tmp"; mv -f "$tmp" "$STATE"
}
[[ -f "$STATE" ]] || save

# (keys end in '=', so strip the "Name = " prefix instead of splitting on '=')
PEER=$(awk '/^PublicKey[ \t]*=/{sub(/^PublicKey[ \t]*=[ \t]*/,""); print; exit}' "$CONF")
ENDPOINT=$(awk '/^Endpoint[ \t]*=/{sub(/^Endpoint[ \t]*=[ \t]*/,""); print; exit}' "$CONF")
ALLOWED=$(awk '/^AllowedIPs[ \t]*=/{sub(/^AllowedIPs[ \t]*=[ \t]*/,""); gsub(/[ \t]/,""); print; exit}' "$CONF")
KEEPALIVE=$(awk '/^PersistentKeepalive[ \t]*=/{sub(/^PersistentKeepalive[ \t]*=[ \t]*/,""); print; exit}' "$CONF")
[[ "$KEEPALIVE" =~ ^[0-9]{1,5}$ ]] || KEEPALIVE=25
KEY_FILE=/etc/wireguard/gw.key
[[ -n "$PEER" && -n "$ENDPOINT" && -n "$ALLOWED" ]] || exit 0
NOW=$(date +%s)
LAST=$(wg show "$IF" latest-handshakes 2>/dev/null | awk -v p="$PEER" '$1==p{print $2}' || true)
[[ "$LAST" =~ ^[0-9]{1,12}$ ]] || LAST=0
# When the tunnel (re)started: counts as the start of the silence if there was no handshake since.
STARTED=$(systemctl show --timestamp=unix -P ActiveEnterTimestamp "$UNIT" 2>/dev/null | tr -dc '0-9' || true)
STARTED_OK=1
[[ "$STARTED" =~ ^[0-9]{1,12}$ ]] && (( STARTED > 0 )) || { STARTED=$NOW; STARTED_OK=0; }

REF=$(( LAST > STARTED ? LAST : STARTED ))
SILENCE=$(( NOW - REF ))

# ---- TCP 443 fallback and the lost-server tries ----
CUR=$(wg show "$IF" endpoints 2>/dev/null | awk -v p="$PEER" '$1==p{print $2}' || true)
to_tcp() {
  systemctl start "$TCP_UNIT" >/dev/null 2>&1 || { logger -t easygate-watchdog "TCP fallback: easygate-tcp did not start"; return 1; }
  sleep 2   # the client connects first, so wg0's next packets find it
  wg set "$IF" peer "$PEER" endpoint "$RELAY"
  transport=tcp; switched=$(date +%s); save
}
back_to_udp() {   # TCP client off, wg0 on the server's UDP endpoint (re-resolves the name)
  systemctl stop "$TCP_UNIT" >/dev/null 2>&1 || true
  wg set "$IF" peer "$PEER" endpoint "$ENDPOINT" 2>/dev/null || true
  transport=udp; switched=$(date +%s); save
}
fresh_udp() {   # drop the current session: remove the peer and load it again from wg0.conf (UDP endpoint)
  systemctl stop "$TCP_UNIT" >/dev/null 2>&1 || true
  wg set "$IF" peer "$PEER" remove 2>/dev/null || true
  # addconf, never syncconf: wg0.conf holds no PrivateKey (PostUp sets it from gw.key), and syncconf takes a missing
  # PrivateKey as "no key" - wg0 then cannot send at all until the next restart (v0.4.5 bug: every UDP check cut the
  # tunnel for minutes). The fallback re-adds the peer with everything it needs, not only its endpoint.
  wg addconf "$IF" <(wg-quick strip "$IF") 2>/dev/null \
    || wg set "$IF" peer "$PEER" endpoint "$ENDPOINT" allowed-ips "$ALLOWED" persistent-keepalive "$KEEPALIVE" 2>/dev/null || true
  if [[ -r "$KEY_FILE" ]] && ! wg show "$IF" private-key 2>/dev/null | grep -q '^[A-Za-z0-9+/]\{43\}=$'; then
    wg set "$IF" private-key "$KEY_FILE" 2>/dev/null || true   # never leave wg0 without its key
  fi
}
retry_wait() {   # $1 = failed tries in a row: RETRY_EVERY for the first RETRY_COUNT, RETRY_THEN for the next RETRY_COUNT, then RETRY_LAST
  if (( $1 <= RETRY_COUNT )); then echo "$RETRY_EVERY"; elif (( $1 <= 2 * RETRY_COUNT )); then echo "$RETRY_THEN"; else echo "$RETRY_LAST"; fi
}
backoff() {   # $1 = failed UDP checks so far: PROBE_EVERY, doubling, up to 4 h (never below PROBE_EVERY)
  local w=$PROBE_EVERY i
  for (( i = 1; i < $1 && w < BACKOFF_MAX; i++ )); do w=$(( w * 2 )); done
  (( w > BACKOFF_MAX && PROBE_EVERY <= BACKOFF_MAX )) && w=$BACKOFF_MAX
  echo "$w"
}
# The server's tunnel address (.1 next to the gateway's .2) answers time queries from the gateway (UDP 123).
GW_ADDR=$(awk '/^Address[ \t]*=/{sub(/^Address[ \t]*=[ \t]*/,""); sub(/\/.*/,""); print; exit}' "$CONF")
SRV_TUN=""
if [[ "$GW_ADDR" =~ ^([0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3})\.([0-9]{1,3})$ ]] && (( BASH_REMATCH[2] > 0 )); then
  SRV_TUN="${BASH_REMATCH[1]}.$(( BASH_REMATCH[2] - 1 ))"
fi
server_answers() {   # one NTP request through the tunnel, up to 4 tries of 3 s: 0 = the server answered
  [[ -n "$SRV_TUN" ]] || return 1
  python3 -I - "$SRV_TUN" >/dev/null 2>&1 <<'PY'
import socket, sys
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(3)
for _ in range(4):
    try:
        s.sendto(b"\x1b" + bytes(47), (sys.argv[1], 123)); s.recvfrom(512); sys.exit(0)
    except OSError:
        pass
sys.exit(1)
PY
}
works_since() {   # $1 = time: the server answers AND a handshake at or after $1 completed (data alone does not count)
  server_answers || return 1
  local hs; hs=$(wg show "$IF" latest-handshakes 2>/dev/null | awk -v p="$PEER" '$1==p{print $2}' || true)
  [[ "$hs" =~ ^[0-9]{1,12}$ ]] && (( hs > 0 && hs >= $1 ))
}
SERVER_NAME=$(awk -F: '{print $1}' <<<"$ENDPOINT")
# One TRY: UDP first (the caller has restarted the tunnel or reloaded the session), then TCP 443. $1 = since when a
# handshake counts for UDP. Exits the watchdog.
try_udp_then_tcp() {
  local since=$1 t
  sleep 3   # the first handshake initiation goes out at once; give it a moment
  if works_since "$since"; then
    logger -t easygate-watchdog "UDP works"
    fails=0; retry_at=0; transport=udp; save; exit 0
  fi
  if (( TCP_PORT > 0 )); then
    t=$(date +%s)
    if to_tcp && works_since "$t"; then
      logger -t easygate-watchdog "no reply over UDP: switched to the TCP fallback (${SERVER_NAME}:${TCP_PORT})"
      fallbacks=$(( fallbacks + 1 )); probe_fails=0; fails=0; retry_at=0; save; exit 0
    fi
    back_to_udp
  fi
  fails=$(( fails + 1 )); WAIT=$(retry_wait "$fails"); retry_at=$(( $(date +%s) + WAIT )); save
  logger -t easygate-watchdog "no reply over UDP$( (( TCP_PORT > 0 )) && echo " or TCP ${TCP_PORT}"): next try in ${WAIT}s (failed tries in a row: ${fails})"
  exit 0
}
lost_try() {   # $1 = why. Restart the tunnel (new UDP port) or, with RESTART_AFTER=0, only reload the session; then try.
  local since
  NOW=$(date +%s); last_reason=no-handshake; last_silence=$(( LAST > 0 ? NOW - LAST : SILENCE ))
  if (( RESTART_AFTER > 0 )); then
    restarts=$(( restarts + 1 )); last_restart=$NOW
    systemctl stop "$TCP_UNIT" >/dev/null 2>&1 || true
    transport=udp; switched=$NOW; save
    logger -t easygate-watchdog "$1: restarting the tunnel (restart #${restarts}), trying UDP then TCP"
    systemctl restart "$UNIT"
    STARTED=$(systemctl show --timestamp=unix -P ActiveEnterTimestamp "$UNIT" 2>/dev/null | tr -dc '0-9' || true)
    [[ "$STARTED" =~ ^[0-9]{1,12}$ ]] || STARTED=$NOW
    start_checked=$STARTED; save   # the start check below must not run again for this start
    since=1                        # wg0 was recreated: any handshake is new
  else
    logger -t easygate-watchdog "$1: reloading the tunnel session, trying UDP then TCP"
    since=$(date +%s); fresh_udp; transport=udp; switched=$since; save
  fi
  try_udp_then_tcp "$since"
}

# On TCP, but the endpoint is not the TCP client any more.
if [[ "$CUR" != "$RELAY" && $transport == tcp ]]; then
  if (( STARTED > switched )); then
    # the tunnel restarted (boot, installer, Restart tunnel): wg0 is on UDP again
    systemctl stop "$TCP_UNIT" >/dev/null 2>&1 || true
    transport=udp; switched=$NOW; save
  else
    # Not restarted: a packet from the server came in over UDP and WireGuard moved the endpoint to it (roaming).
    # One stray packet does not mean UDP works (the handshake reply may still be blocked): back to the TCP client.
    logger -t easygate-watchdog "the tunnel endpoint moved off the TCP fallback to ${CUR:-none} (a packet from the server came in over UDP): pointing it back to TCP"
    systemctl start "$TCP_UNIT" >/dev/null 2>&1 || true
    wg set "$IF" peer "$PEER" endpoint "$RELAY" 2>/dev/null || true
    CUR=$RELAY
  fi
fi

MODE_REF=$(( REF > switched ? REF : switched ))
MODE_SILENCE=$(( NOW - MODE_REF ))

if [[ $transport == tcp ]]; then
  if (( TCP_PORT == 0 )); then back_to_udp; exit 0; fi   # fallback switched off on this gateway since
  if (( MODE_SILENCE > LOST_AFTER )); then
    lost_try "no reply over the TCP fallback for ${MODE_SILENCE}s"
  fi
  if (( NOW - switched >= $(backoff $(( probe_fails + 1 ))) )); then
    # Check UDP with a fresh session; the TCP client is stopped first (packets through it would pull wg0 back).
    PROBE_AT=$(date +%s)
    fresh_udp
    sleep 3
    if works_since "$PROBE_AT"; then
      logger -t easygate-watchdog "UDP works again: leaving the TCP fallback"
      probe_fails=0; transport=udp; switched=$(date +%s); save
      exit 0
    fi
    probe_fails=$(( probe_fails + 1 ))
    if to_tcp; then
      server_answers || true   # through TCP: the server moves back to the relay at once
      logger -t easygate-watchdog "UDP still gets no reply: staying on the TCP fallback (next check in $(backoff $(( probe_fails + 1 )))s)"
    else
      back_to_udp
    fi
  fi
  exit 0
fi

# ---- on UDP ----
if (( SILENCE > 135 )); then
  wg set "$IF" peer "$PEER" endpoint "$ENDPOINT" 2>/dev/null || true   # re-resolve the server name
elif systemctl is-active --quiet "$TCP_UNIT"; then
  systemctl stop "$TCP_UNIT" >/dev/null 2>&1 || true                    # working on UDP: no TCP client needed
fi

# The tunnel has just (re)started (Restart tunnel, update, boot) and has had no handshake since: try at once, also
# while waiting for the next try below. (wg0 is recreated at every start, so any handshake it shows is from this
# start; the 30 s margin covers a handshake made while wg-quick was still starting, before systemd noted the time.)
if (( STARTED_OK && LAST < STARTED - 30 && start_checked != STARTED )); then
  start_checked=$STARTED; save
  if (( NOW - STARTED < 5 )); then sleep $(( 5 - (NOW - STARTED) )); fi
  logger -t easygate-watchdog "tunnel started: checking UDP, then TCP"
  try_udp_then_tcp "$(( STARTED - 30 ))"
fi

# Lost and waiting for the next try: a handshake in between ends the wait (WireGuard keeps trying UDP by itself).
if (( retry_at > 0 )); then
  if (( LAST > retry_at - $(retry_wait "$fails") )); then
    logger -t easygate-watchdog "the EasyGate server answers again (UDP)"
    retry_at=0; fails=0; save; exit 0
  fi
  (( NOW >= retry_at )) || exit 0
  lost_try "still no reply from the EasyGate server"
fi

(( RESTART_AFTER > 0 || TCP_PORT > 0 )) || exit 0
(( MODE_SILENCE > LOST_AFTER )) || exit 0
lost_try "no reply from the EasyGate server for ${MODE_SILENCE}s"
EOF

put 644 /etc/systemd/system/easygate-watchdog.service <<EOF
[Unit]
Description=EasyGate - tunnel watchdog
After=wg-quick@wg0.service

[Service]
Type=oneshot
Environment=RESTART_AFTER=${RESTART_AFTER}
Environment=RETRY_EVERY=${RETRY_EVERY}
Environment=RETRY_THEN=${RETRY_THEN}
Environment=RETRY_LAST=${RETRY_LAST}
Environment=RETRY_COUNT=${RETRY_COUNT}
Environment=PROBE_EVERY=${UDP_CHECK}
Environment=TCP_PORT=${TCP_PORT}
Environment=TCP_LOCAL=${TCP_LOCAL}
ExecStart=/usr/local/sbin/easygate-watchdog
EOF

# ---- 8a. TCP 443 fallback client (installer v0.4.0) -------------------------
# For sites that block outbound UDP. Started only by the watchdog when UDP gets no reply: it takes wg0's packets on
# 127.0.0.1:${TCP_LOCAL} (UDP) and carries them inside TLS to ${SERVER}:${TCP_PORT}, where the EasyGate relay passes
# them to this customer's WireGuard port. WireGuard still encrypts and authenticates everything; TLS only makes the
# traffic look like HTTPS. The certificate is not checked on purpose (WireGuard proves the server; firewalls that
# inspect TLS replace the certificate). The server decides whether this customer may use it, from its site IPs only.
put 755 /usr/local/sbin/easygate-tcp <<'EOF'
#!/usr/bin/env python3
"""EasyGate TCP 443 fallback client: wg0 <-> UDP 127.0.0.1:EG_LOCAL <-> TLS EG_SERVER:EG_TCP_PORT (EasyGate relay)."""
import asyncio, os, socket, ssl, struct, sys, time

SERVER = os.environ.get("EG_SERVER", "")
PORT = int(os.environ.get("EG_TCP_PORT", "443"))
TENANT = int(os.environ.get("EG_TENANT", "0"))
LOCAL = int(os.environ.get("EG_LOCAL", "51820"))
MAX_FRAME = 2048          # WireGuard packets on a 1420-byte tunnel are ~1500 bytes
MAX_BUFFER = 512 * 1024   # a stuck TCP connection drops packets instead of queuing them (WireGuard retries)


def log(msg):
    print(msg, file=sys.stderr, flush=True)


class Local(asyncio.DatagramProtocol):
    """The UDP side: wg0 sends here; replies go back to the port wg0 used last."""
    def __init__(self):
        self.transport = None
        self.wg = None
        self.writer = None

    def connection_made(self, transport):
        self.transport = transport

    def datagram_received(self, data, addr):
        self.wg = addr
        w = self.writer
        if w is None or not data or len(data) > MAX_FRAME or w.transport.get_write_buffer_size() > MAX_BUFFER:
            return
        w.write(struct.pack(">H", len(data)) + data)

    def to_wg(self, data):
        if self.wg is not None:
            self.transport.sendto(data, self.wg)


async def session(local):
    ctx = ssl.create_default_context()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    ctx.set_alpn_protocols(["http/1.1"])
    reader, writer = await asyncio.wait_for(
        asyncio.open_connection(SERVER, PORT, ssl=ctx, server_hostname=SERVER), 20)
    sock = writer.get_extra_info("socket")
    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
    for opt, val in (("TCP_KEEPIDLE", 30), ("TCP_KEEPINTVL", 10), ("TCP_KEEPCNT", 3)):
        if hasattr(socket, opt):
            sock.setsockopt(socket.IPPROTO_TCP, getattr(socket, opt), val)
    writer.write(b"EGT1" + bytes([TENANT]))
    await writer.drain()
    log(f"connected to {SERVER}:{PORT} ({writer.get_extra_info('peername')[0]})")
    local.writer = writer
    try:
        while True:
            head = await reader.readexactly(2)
            n = struct.unpack(">H", head)[0]
            if n == 0 or n > MAX_FRAME:
                raise ValueError(f"bad frame length {n}")
            local.to_wg(await reader.readexactly(n))
    finally:
        local.writer = None
        writer.close()


async def main():
    if not SERVER or not 1 <= TENANT <= 254 or not 1 <= PORT <= 65535:
        log("EG_SERVER, EG_TCP_PORT and EG_TENANT must be set")
        sys.exit(2)
    loop = asyncio.get_running_loop()
    _, local = await loop.create_datagram_endpoint(Local, local_addr=("127.0.0.1", LOCAL))
    wait = 5
    while True:
        started = time.monotonic()
        try:
            await session(local)
            log("the server closed the connection")
        except asyncio.IncompleteReadError:
            log(f"{SERVER}:{PORT}: closed by the server (TCP fallback not allowed for this customer or site IP, or switched off)")
        except (OSError, asyncio.TimeoutError, ssl.SSLError, ValueError) as e:
            log(f"{SERVER}:{PORT}: {type(e).__name__}: {e}")
        if time.monotonic() - started > 60:
            wait = 5
        await asyncio.sleep(wait)
        wait = min(wait * 2, 60)


if __name__ == "__main__":
    asyncio.run(main())
EOF

put 644 /etc/systemd/system/easygate-tcp.service <<EOF
[Unit]
Description=EasyGate - tunnel over TCP ${TCP_PORT} (started by the watchdog when UDP is blocked)
After=network-online.target

[Service]
Environment=EG_SERVER=${SERVER}
Environment=EG_TCP_PORT=${TCP_PORT}
Environment=EG_TENANT=${TENANT_ID}
Environment=EG_LOCAL=${TCP_LOCAL}
ExecStart=/usr/bin/python3 /usr/local/sbin/easygate-tcp
Restart=always
RestartSec=5
DynamicUser=yes
NoNewPrivileges=yes
CapabilityBoundingSet=
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
RestrictNamespaces=yes
LockPersonality=yes
EOF
# never at boot: the watchdog starts it only when UDP gets no reply
systemctl disable easygate-tcp >/dev/null 2>&1 || true

put 644 /etc/systemd/system/easygate-watchdog.timer <<'EOF'
[Unit]
Description=EasyGate - tunnel watchdog every 30 seconds

[Timer]
OnBootSec=1min
OnUnitActiveSec=30s
AccuracySec=5s

[Install]
WantedBy=timers.target
EOF
mkd 755 /var/lib/easygate-gateway
systemctl daemon-reload

# ---- 8b. File services for network devices (TFTP, HTTP, SFTP / SCP) ---------
# Devices at the site copy firmware from (and configs to) this gateway. Everything is OFF until an admin starts it in
# the EasyGate portal, which then copies the chosen library files here, opens the ports on the LAN only (firewall chain
# files_in), and sets a new password for the '${FILES_USER}' account. Stop (or the auto-stop timer, or a reboot) closes
# the ports, stops the servers and locks the account. Files stay on the gateway (library copies and what devices
# uploaded into received/) until deleted in the portal (user's choice, v0.3.2).
#   ${FILES_ROOT}            TFTP and HTTP root: library copies (read-only for devices)
#   ${FILES_ROOT}/received   uploads from devices (TFTP / SFTP / SCP); not readable over TFTP or HTTP
#   ${FILES_JAIL}            chroot of '${FILES_USER}' (sh, scp, sftp-server only); ${FILES_ROOT} is bind-mounted at files/
log "File services (off until started in the portal)..."
getent group "$FILES_USER" >/dev/null || groupadd --system "$FILES_USER"
if ! id "$FILES_USER" >/dev/null 2>&1; then
  useradd --system --gid "$FILES_USER" --home-dir /files --no-create-home --shell /bin/sh --comment "EasyGate file services" "$FILES_USER"
fi
usermod --lock "$FILES_USER" >/dev/null
id -nG tftp 2>/dev/null | grep -qw "$FILES_USER" || usermod -aG "$FILES_USER" tftp
mkd 755 "$FILES_ROOT" root:root
mkd 2770 "$FILES_ROOT/received" "root:$FILES_USER"

# The jail: root-owned all the way down (sshd requires it), with only what legacy SCP and SFTP need.
SFTP_SERVER=$(sshd -T 2>/dev/null | awk '$1=="subsystem" && $2=="sftp" {print $3; exit}')
[[ -n "$SFTP_SERVER" && "$SFTP_SERVER" != internal-sftp ]] || SFTP_SERVER=/usr/lib/openssh/sftp-server
rm -rf "${FILES_JAIL:?}/bin" "${FILES_JAIL:?}/usr" "${FILES_JAIL:?}/lib" "${FILES_JAIL:?}/lib64" "${FILES_JAIL:?}/dev" "${FILES_JAIL:?}/etc"
mkd 755 "$FILES_JAIL" root:root
jail_copy() {   # jail_copy <program> [path in the jail]: the program and the libraries it loads
  local src dst lib
  src=$(readlink -f "$1"); dst="$FILES_JAIL${2:-$1}"
  [[ -x "$src" ]] || die "file services: $1 not found"
  mkdir -p "$(dirname "$dst")"; cp -L "$src" "$dst"; chmod 755 "$dst"
  for lib in $(ldd "$src" 2>/dev/null | grep -o '/[^ )]*'); do
    [[ -f "$lib" ]] || continue
    mkdir -p "$FILES_JAIL$(dirname "$lib")"; cp -L "$lib" "$FILES_JAIL$lib"
  done
}
jail_copy /bin/sh /bin/sh
jail_copy /usr/bin/scp
jail_copy "$SFTP_SERVER"
mkd 755 "$FILES_JAIL/dev" root:root
[[ -e "$FILES_JAIL/dev/null" ]] || mknod -m 666 "$FILES_JAIL/dev/null" c 1 3
# scp looks up its own user name: only the 'files' account is known inside the jail (no passwords in it)
mkd 755 "$FILES_JAIL/etc" root:root
printf 'root:x:0:0::/:/usr/sbin/nologin\n%s:x:%s:%s::/files:/bin/sh\n' "$FILES_USER" "$(id -u "$FILES_USER")" "$(id -g "$FILES_USER")" | put 644 "$FILES_JAIL/etc/passwd" root:root
printf 'root:x:0:\n%s:x:%s:\n' "$FILES_USER" "$(id -g "$FILES_USER")" | put 644 "$FILES_JAIL/etc/group" root:root
chown -R root:root "$FILES_JAIL/bin" "$FILES_JAIL/usr" "$FILES_JAIL/dev" "$FILES_JAIL/etc"
[[ -d "$FILES_JAIL/lib" ]] && chown -R root:root "$FILES_JAIL/lib"
[[ -d "$FILES_JAIL/lib64" ]] && chown -R root:root "$FILES_JAIL/lib64"
mkd 755 "$FILES_JAIL/files" root:root
FSTAB_LINE="${FILES_ROOT} ${FILES_JAIL}/files none bind,nodev,nosuid 0 0"
grep -qF "$FSTAB_LINE" /etc/fstab || printf '%s\n' "$FSTAB_LINE" >> /etc/fstab
mountpoint -q "$FILES_JAIL/files" || mount --bind -o nodev,nosuid "$FILES_ROOT" "$FILES_JAIL/files"

# TFTP: root = ${FILES_ROOT}; may create files (devices upload into received/), reads of received/ are refused.
put 644 /etc/easygate-files.tftp-map <<'EOF'
# EasyGate: devices may upload into received/ but never read it over TFTP
rG ^received/.* no-access/denied
rG ^/received/.* no-access/denied
EOF
put 644 /etc/default/tftpd-hpa <<EOF
# EasyGate - generated by easygate-gateway-setup.sh (started only from the portal)
TFTP_USERNAME="tftp"
TFTP_DIRECTORY="${FILES_ROOT}"
TFTP_ADDRESS=":69"
TFTP_OPTIONS="--secure --create --permissive --umask 027 --verbose --map-file /etc/easygate-files.tftp-map"
EOF

# HTTP: a plain file server with folder listing (like HFS), read-only, port set at each start.
put 644 /etc/systemd/system/easygate-files-http.service <<EOF
[Unit]
Description=EasyGate - HTTP file server for network devices (started from the portal)

[Service]
EnvironmentFile=/run/easygate-files/http.env
ExecStart=/usr/bin/python3 -m http.server \${HTTP_PORT} --directory ${FILES_ROOT}
DynamicUser=yes
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ReadOnlyPaths=${FILES_ROOT}
InaccessiblePaths=${FILES_ROOT}/received
RestrictAddressFamilies=AF_INET AF_INET6
EOF

put 755 /usr/local/sbin/easygate-files <<EOF
#!/usr/bin/env bash
# EasyGate file services (TFTP, HTTP, SFTP / SCP) - run by the EasyGate portal over the tunnel (sudo).
#   easygate-files start [--tftp] [--http PORT] [--sftp] --minutes N     (--sftp: the new password on stdin)
#   easygate-files stop | status | list
#   easygate-files put NAME SIZE      (file on stdin, into the library copies)
#   easygate-files get NAME           (a file from received/, to stdout)
#   easygate-files delete lib|received NAME
set -euo pipefail
ROOT="${FILES_ROOT}"; USER_NAME="${FILES_USER}"; STATE=/run/easygate-files/state
die() { echo "\$*" >&2; exit 2; }
name_ok() { [[ "\$1" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]{0,127}\$ ]] || die "invalid file name"; }
fw() { nft "\$@" 2>/dev/null || true; }
EOF
cat >> /usr/local/sbin/easygate-files <<'EOF'
mkdir -p /run/easygate-files; chmod 755 /run/easygate-files

stop_all() {
  fw flush chain inet easygate files_in
  # only the timer: when the auto-stop itself runs this, stopping its own service would end it half-way
  systemctl stop easygate-files-autostop.timer >/dev/null 2>&1 || true
  systemctl stop tftpd-hpa easygate-files-http >/dev/null 2>&1 || true
  usermod --lock "$USER_NAME" >/dev/null 2>&1 || true
  pkill -KILL -u "$USER_NAME" >/dev/null 2>&1 || true
  # files stay: they are removed only with "delete" from the portal; leftovers of an interrupted copy go
  find "$ROOT" -maxdepth 1 -type f -name '.put.*' -delete
  rm -f "$STATE"
}

case "${1:-}" in
  start)
    shift; tftp=0; http=0; sftp=0; minutes=60
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --tftp) tftp=1; shift ;;
        --http) http="${2:-}"; shift 2 ;;
        --sftp) sftp=1; shift ;;
        --minutes) minutes="${2:-}"; shift 2 ;;
        *) die "unknown option $1" ;;
      esac
    done
    [[ "$minutes" =~ ^[0-9]{1,4}$ ]] && (( minutes >= 1 && minutes <= 1440 )) || die "minutes: 1-1440"
    [[ "$http" =~ ^[0-9]{1,5}$ ]] && (( http == 0 || (http >= 1 && http <= 65535 && http != 22 && http != 443 && http != 69) )) || die "invalid HTTP port"
    (( tftp || http || sftp )) || die "nothing to start"
    pw=""
    if (( sftp )); then
      IFS= read -r pw || true
      [[ "$pw" =~ ^[A-Za-z0-9]{12,64}$ ]] || die "invalid password"
    fi
    fw flush chain inet easygate files_in
    systemctl stop easygate-files-autostop.timer >/dev/null 2>&1 || true
    if (( tftp )); then systemctl restart tftpd-hpa; fw add rule inet easygate files_in udp dport 69 accept comment '"easygate tftp"'
    else systemctl stop tftpd-hpa >/dev/null 2>&1 || true; fi
    if (( http )); then
      printf 'HTTP_PORT=%s\n' "$http" > /run/easygate-files/http.env
      systemctl restart easygate-files-http
      fw add rule inet easygate files_in tcp dport "$http" accept comment '"easygate http"'
    else systemctl stop easygate-files-http >/dev/null 2>&1 || true; fi
    if (( sftp )); then
      printf '%s:%s\n' "$USER_NAME" "$pw" | chpasswd
      usermod --unlock "$USER_NAME" >/dev/null
      fw add rule inet easygate files_in tcp dport 22 accept comment '"easygate sftp"'
    else usermod --lock "$USER_NAME" >/dev/null 2>&1 || true; pkill -KILL -u "$USER_NAME" >/dev/null 2>&1 || true; fi
    until=$(( $(date +%s) + minutes * 60 ))
    systemd-run --on-active="${minutes}m" --unit=easygate-files-autostop --collect --quiet /usr/local/sbin/easygate-files stop
    printf 'tftp=%s\nhttp=%s\nsftp=%s\nuntil=%s\n' "$tftp" "$http" "$sftp" "$until" > "$STATE"
    echo started
    ;;
  stop) stop_all; echo stopped ;;
  status)
    if [[ -r "$STATE" ]]; then cat "$STATE"; else printf 'tftp=0\nhttp=0\nsftp=0\nuntil=0\n'; fi
    printf 'tftp_active=%s\nhttp_active=%s\n' "$(systemctl is-active tftpd-hpa 2>/dev/null || true)" "$(systemctl is-active easygate-files-http 2>/dev/null || true)"
    printf 'free=%s\n' "$(df -B1 --output=avail "$ROOT" | tail -1 | tr -dc '0-9')"
    printf 'lan_ip=%s\n' "$(ip -4 -o addr show dev "$(ip -4 route show default | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')" | awk 'NR==1{split($4,a,"/"); print a[1]}')"
    ;;
  list)
    find "$ROOT" -maxdepth 1 -type f -printf 'lib\t%s\t%T@\t%f\n'
    find "$ROOT/received" -maxdepth 1 -type f -printf 'received\t%s\t%T@\t%f\n'
    ;;
  put)
    name="${2:-}"; size="${3:-}"; name_ok "$name"
    [[ "$size" =~ ^[0-9]{1,13}$ ]] || die "invalid size"
    avail=$(df -B1 --output=avail "$ROOT" | tail -1 | tr -dc '0-9')
    (( avail > size + 104857600 )) || die "not enough free space on the gateway ($(( avail / 1048576 )) MB free)"
    tmp=$(mktemp "$ROOT/.put.XXXXXX")
    trap 'rm -f "$tmp"' EXIT
    head -c "$size" > "$tmp"
    [[ $(stat -c %s "$tmp") == "$size" ]] || die "incomplete copy"
    chmod 644 "$tmp"; mv -f "$tmp" "$ROOT/$name"; trap - EXIT
    echo ok
    ;;
  get) name="${2:-}"; name_ok "$name"; [[ -f "$ROOT/received/$name" ]] || die "no such file"; cat "$ROOT/received/$name" ;;
  delete)
    where="${2:-}"; name="${3:-}"; name_ok "$name"
    case "$where" in lib) rm -f "$ROOT/$name" ;; received) rm -f "$ROOT/received/$name" ;; *) die "lib or received" ;; esac
    echo ok
    ;;
  *) die "usage: easygate-files start|stop|status|list|put|get|delete" ;;
esac
EOF
chmod 755 /usr/local/sbin/easygate-files

# Closed after every boot: no ports, servers stopped, account locked (files stay).
put 644 /etc/systemd/system/easygate-files-reset.service <<'EOF'
[Unit]
Description=EasyGate - file services off after boot
After=nftables.service tftpd-hpa.service
Wants=nftables.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/easygate-files stop

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable easygate-files-reset.service >/dev/null 2>&1
/usr/local/sbin/easygate-files stop >/dev/null || warn "file services: reset failed"

# ---- 8c. Local checks while the server cannot reach this gateway (installer v0.4.9) ----
# The user (2026-12-11): "i prefer then the gateway to have a buffer, and ping the devices it itself in case of
# disconnections between the server and the gateway". The EasyGate server writes the site's monitored devices and the
# settings (portal: Settings -> Monitoring -> Gateway buffer) with "easygate-localcheck set". When nothing has come from
# the server for QUIET_AFTER seconds, the gateway checks those devices itself (ping and / or a TCP connect, as the
# server does) and keeps the results; the server reads them ("easygate-localcheck read") once it reaches the gateway
# again. Only addresses in the gateway's own "approved" set are checked. Nothing is sent anywhere by the gateway.
mkd 755 /etc/easygate-gateway
put 755 /usr/local/sbin/easygate-localcheck <<'EOF'
#!/usr/bin/env bash
# EasyGate local checks (installer v0.4.9; MODE=always and serve from v0.5.0). Subcommands:
#   run                 the loop (easygate-localcheck.service)
#   set                 a new list + settings from stdin (the EasyGate server, over SSH with sudo); prints its sha256
#   status              one line: list hash, checking or not, buffer size (read by the server's gateway check)
#   read <after> <max>  the buffered lines after sequence number <after>, at most <max> + 1 (the +1 shows there are more)
#   serve               one request "R <after> <max>" on stdin (easygate-report@.service, the server through the tunnel):
#                       the same lines as read, gzip'ed
# MODE=always: the devices are checked all the time (the server only reads the results); MODE=buffer: only while the
# server has been silent for QUIET_AFTER seconds.
# Buffer lines: "<seq> <epoch> Q" (the gateway starts checking), "<seq> <epoch> H" (it stops: the server is heard again),
#               "<seq> <epoch> C <device id> <ping 1|0|-> <ping ms|-> <port 1|0|-> <port ms|->".
set -uo pipefail
CONF=/etc/easygate-gateway/localcheck.conf
DIR=/var/lib/easygate-gateway
LOG=$DIR/localcheck.log; SEQF=$DIR/localcheck.seq; LOCK=$DIR/localcheck.lock; STATEF=$DIR/localcheck.state
IF=wg0; MAX_DEVICES=2000
LINE_RX='^(#.*|ENABLED=[01]|QUIET_AFTER=[0-9]{2,3}|KEEP_HOURS=[0-9]{1,3}|MAX_MB=[0-9]{1,2}|PARALLEL=[0-9]{1,2}|RECHECK=[0-9]{2,3}|MODE=(always|buffer)|D [0-9]{1,9} [0-9]{1,3}(\.[0-9]{1,3}){3} [01] ([0-9]{1,5}|-) [0-9]{2,4})$'

ENABLED=0; QUIET_AFTER=45; KEEP_HOURS=72; MAX_MB=8; PARALLEL=8; RECHECK=20; MODE=buffer
D_ID=(); D_IP=(); D_PING=(); D_PORT=(); D_IV=()

# Reads a list file into the settings and D_*; 1 when a line is unknown or a value is out of range.
parse_conf() {
  local f=$1 line v bad=0 id ip p port iv o1 o2 o3 o4
  ENABLED=0; QUIET_AFTER=45; KEEP_HOURS=72; MAX_MB=8; PARALLEL=8; RECHECK=20; MODE=buffer
  D_ID=(); D_IP=(); D_PING=(); D_PORT=(); D_IV=()
  [[ -r "$f" ]] || return 0
  grep -Evq "$LINE_RX" "$f" && return 1
  (( $(grep -c '^D ' "$f") <= MAX_DEVICES )) || return 1
  while IFS= read -r line; do
    v=${line#*=}
    case "$line" in
      ENABLED=*)     ENABLED=$v ;;
      QUIET_AFTER=*) if (( 10#$v >= 30 && 10#$v <= 300 )); then QUIET_AFTER=$((10#$v)); else bad=1; fi ;;
      KEEP_HOURS=*)  if (( 10#$v >= 1 && 10#$v <= 168 )); then KEEP_HOURS=$((10#$v)); else bad=1; fi ;;
      MAX_MB=*)      if (( 10#$v >= 1 && 10#$v <= 50 )); then MAX_MB=$((10#$v)); else bad=1; fi ;;
      PARALLEL=*)    if (( 10#$v >= 1 && 10#$v <= 32 )); then PARALLEL=$((10#$v)); else bad=1; fi ;;
      RECHECK=*)     if (( 10#$v >= 10 && 10#$v <= 120 )); then RECHECK=$((10#$v)); else bad=1; fi ;;
      MODE=*)        MODE=$v ;;
      D\ *)
        read -r _ id ip p port iv <<<"$line"
        IFS=. read -r o1 o2 o3 o4 <<<"$ip"
        if (( 10#$o1 > 255 || 10#$o2 > 255 || 10#$o3 > 255 || 10#$o4 > 255 )); then bad=1; continue; fi
        if [[ "$port" != - ]] && (( 10#$port < 1 || 10#$port > 65535 )); then bad=1; continue; fi
        if (( 10#$iv < 30 || 10#$iv > 3600 )); then bad=1; continue; fi
        [[ "$p" == 0 && "$port" == - ]] && continue   # nothing to check
        D_ID+=("$((10#$id))"); D_IP+=("$((10#$o1)).$((10#$o2)).$((10#$o3)).$((10#$o4))"); D_PING+=("$p")
        D_PORT+=("$( [[ "$port" == - ]] && echo - || echo $((10#$port)) )"); D_IV+=("$((10#$iv))") ;;
    esac
  done < "$f"
  return $bad
}

# The loop's list: only the addresses the server may reach through this gateway (its "approved" set).
load_for_run() {
  local i ids=() ips=() ps=() ports=() ivs=()
  parse_conf "$CONF" || { logger -t easygate-localcheck "the list has a wrong line: not used"; ENABLED=0; D_ID=(); return; }
  for i in "${!D_ID[@]}"; do
    if nft get element inet easygate approved "{ ${D_IP[i]} }" >/dev/null 2>&1; then
      ids+=("${D_ID[i]}"); ips+=("${D_IP[i]}"); ps+=("${D_PING[i]}"); ports+=("${D_PORT[i]}"); ivs+=("${D_IV[i]}")
    fi
  done
  D_ID=("${ids[@]}"); D_IP=("${ips[@]}"); D_PING=("${ps[@]}"); D_PORT=("${ports[@]}"); D_IV=("${ivs[@]}")
}

# Lines "<epoch> ..." from stdin into the buffer as "<seq> <epoch> ...", under the lock.
append() {
  (
    flock 9
    local s=0 line
    [[ -r "$SEQF" ]] && read -r s < "$SEQF"
    [[ "$s" =~ ^[0-9]{1,15}$ ]] || s=0
    while IFS= read -r line; do
      [[ -n "$line" ]] || continue
      s=$((s + 1)); printf '%s %s\n' "$s" "$line" >> "$LOG"
    done
    printf '%s\n' "$s" > "$SEQF"
  ) 9>"$LOCK"
}

# Older than KEEP_HOURS, then above MAX_MB (oldest first): dropped.
trim() {
  (
    flock 9
    [[ -s "$LOG" ]] || exit 0
    local cut max first size
    cut=$(( $(date +%s) - KEEP_HOURS * 3600 )); max=$(( MAX_MB * 1024 * 1024 ))
    read -r _ first _ < "$LOG"; size=$(stat -c %s "$LOG")
    (( ${first:-0} < cut || size > max )) || exit 0
    awk -v c="$cut" '$2 + 0 >= c' "$LOG" > "$LOG.tmp"
    if (( $(stat -c %s "$LOG.tmp") > max )); then tail -c "$max" "$LOG.tmp" | tail -n +2 > "$LOG.tmp2"; mv -f "$LOG.tmp2" "$LOG.tmp"; fi
    chmod 644 "$LOG.tmp"; mv -f "$LOG.tmp" "$LOG"
  ) 9>"$LOCK"
}

# One check of device index $1: "<epoch> C <id> <ping> <ping ms> <port> <port ms>". As the server: answered = ping
# answered or the TCP connect worked (refused counts as no answer).
check_one() {
  local i=$1 ip=${D_IP[$1]} p=- pms=- t=- tms=- out t0 t1 at
  at=$(date +%s)
  if [[ "${D_PING[i]}" == 1 ]]; then
    out=$(ping -n -q -c 2 -i 0.2 -W 1 "$ip" 2>/dev/null)
    if [[ "$out" =~ ([0-9]+)\ received ]] && (( BASH_REMATCH[1] > 0 )); then
      p=1; [[ "$out" =~ =\ [0-9.]+/([0-9.]+)/ ]] && pms=${BASH_REMATCH[1]}
    else
      p=0
    fi
  fi
  if [[ "${D_PORT[i]}" != - ]]; then
    t0=$(date +%s%N)
    if timeout 2 bash -c ": </dev/tcp/$ip/${D_PORT[i]}" 2>/dev/null; then
      t1=$(date +%s%N); t=1; tms=$(( (t1 - t0) / 1000000 ))
    else
      t=0
    fi
  fi
  printf '%s C %s %s %s %s %s\n' "$at" "${D_ID[i]}" "$p" "$pms" "$t" "$tms"
}

declare -A DUE=()
# The devices due now, PARALLEL at a time; the next check after the device's interval, or after RECHECK when it did
# not answer (as the server confirms a failure).
checks() {
  local now=$1 i id running=0 tmpd f line answered
  tmpd=$(mktemp -d "${RUNTIME_DIRECTORY:-/tmp}/run.XXXXXX") || return
  for i in "${!D_ID[@]}"; do
    id=${D_ID[i]}
    [[ -n "${DUE[$id]:-}" ]] || DUE[$id]=$(( now + (id * 7) % 30 ))   # the first checks spread over 30 s
    (( now >= DUE[$id] )) || continue
    check_one "$i" > "$tmpd/$i" &
    running=$((running + 1))
    if (( running >= PARALLEL )); then wait -n; running=$((running - 1)); fi
  done
  wait
  local out="" pa ta
  for f in "$tmpd"/*; do   # not in a pipe: DUE must change in this shell
    [[ -s "$f" ]] || continue
    i=${f##*/}; read -r line < "$f"
    read -r _ _ _ pa _ ta _ <<<"$line"
    answered=0; [[ "$pa" == 1 || "$ta" == 1 ]] && answered=1
    DUE[${D_ID[i]}]=$(( now + (answered ? D_IV[i] : RECHECK) ))
    out+="$line"$'\n'
  done
  [[ -n "$out" ]] && printf '%s' "$out" | append
  rm -rf "$tmpd"
}

run() {
  mkdir -p "$DIR"; touch "$LOG"; chmod 644 "$LOG"
  local conf_mtime=x last_rx=-1 heard quiet=0 since=0 now rx m trimmed=0
  heard=$(date +%s)
  while :; do
    now=$(date +%s)
    m=$(stat -c %Y "$CONF" 2>/dev/null || echo 0)
    if [[ "$m" != "$conf_mtime" ]]; then conf_mtime=$m; load_for_run; DUE=(); fi
    # bytes received from the server through the tunnel: they grow every few seconds while the server reaches us
    rx=$(wg show "$IF" transfer 2>/dev/null | awk '{ s += $2 } END { if (NR) print s + 0 }')
    if [[ -n "$rx" ]]; then
      if (( rx > last_rx && last_rx >= 0 )); then heard=$now; fi
      last_rx=$rx                                  # also after a tunnel restart (the counter starts again at 0)
    fi
    if (( quiet )) && { (( heard > since )) || (( ! ENABLED )); }; then
      quiet=0; printf '%s H\n' "$now" | append
    elif (( ! quiet && ENABLED && ${#D_ID[@]} > 0 && now - heard >= QUIET_AFTER )); then
      quiet=1; since=$now; [[ "$MODE" == always ]] || DUE=(); printf '%s Q\n' "$now" | append
    fi
    # MODE=always: all the time (the server only reads the results); buffer: only while the server is silent
    if (( quiet )) || [[ "$MODE" == always ]] && (( ENABLED && ${#D_ID[@]} > 0 )); then checks "$now"; fi
    printf 'quiet=%s since=%s heard=%s devices=%s always=%s\n' "$quiet" "$since" "$heard" "${#D_ID[@]}" "$( [[ $MODE == always ]] && echo 1 || echo 0 )" > "$STATEF.tmp" && mv -f "$STATEF.tmp" "$STATEF"
    if (( now - trimmed >= 60 )); then trim; trimmed=$now; fi
    sleep 10
  done
}

status() {
  local hash=none quiet=0 since=0 seq=0 first=0 lines=0 bytes=0 devices=0 always=0
  [[ -r "$CONF" ]] && hash=$(sha256sum "$CONF" | cut -d' ' -f1)
  if [[ -r "$STATEF" ]]; then
    local k v
    for kv in $(cat "$STATEF"); do k=${kv%%=*}; v=${kv#*=}; [[ "$v" =~ ^[0-9]{1,12}$ ]] || continue
      case "$k" in quiet) quiet=$v ;; since) since=$v ;; devices) devices=$v ;; always) always=$v ;; esac; done
  fi
  [[ -r "$SEQF" ]] && read -r seq < "$SEQF"
  if [[ -s "$LOG" ]]; then read -r first _ < "$LOG"; lines=$(wc -l < "$LOG"); bytes=$(stat -c %s "$LOG"); fi
  systemctl is-active --quiet easygate-localcheck || quiet=0
  printf 'hash=%s quiet=%s since=%s seq=%s first=%s lines=%s bytes=%s devices=%s always=%s\n' \
    "$hash" "$quiet" "$since" "${seq:-0}" "${first:-0}" "$lines" "$bytes" "$devices" "$always"
}

read_log() {
  [[ "${1:-}" =~ ^[0-9]{1,15}$ && "${2:-}" =~ ^[0-9]{1,5}$ ]] || { echo "usage: read <after> <max>" >&2; exit 2; }
  [[ -s "$LOG" ]] || exit 0
  ( flock -s 9; awk -v a="$1" '$1 + 0 > a + 0' "$LOG" | head -n $(( $2 + 1 )) ) 9>"$LOCK"
}

# One request from the server through the tunnel (easygate-report@.service, stdin / stdout = the connection):
# "R <after> <max>" -> the lines of "read", gzip'ed (an empty answer is an empty gzip stream). v0.7.0: "E <after> <max>" -> the
# syslog / trap buffer (easygate-events read), gzip'ed. Anything else: closed.
serve() {
  local req
  IFS= read -r -t 5 req || exit 0
  req=${req%$'\r'}
  # v0.7.0: "E <after> <max>" = the syslog / trap buffer (easygate-events read)
  if [[ "$req" =~ ^E\ ([0-9]{1,15})\ ([0-9]{1,5})$ ]]; then
    [[ -x /usr/local/sbin/easygate-events ]] || exit 0
    /usr/local/sbin/easygate-events read "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" | gzip -c -1
    exit 0
  fi
  [[ "$req" =~ ^R\ ([0-9]{1,15})\ ([0-9]{1,5})$ ]] || exit 0
  ( read_log "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" ) | gzip -c -1
}

set_conf() {
  local tmp
  mkdir -p "${CONF%/*}"
  tmp=$(mktemp "${CONF%/*}/.localcheck.XXXXXX")
  head -c 262144 > "$tmp"
  if ! parse_conf "$tmp"; then rm -f "$tmp"; echo "list refused: a line is unknown or out of range" >&2; exit 3; fi
  chmod 644 "$tmp"; mv -f "$tmp" "$CONF"
  sha256sum "$CONF" | cut -d' ' -f1
}

case "${1:-}" in
  run) run ;;
  set) set_conf ;;
  status) status ;;
  read) read_log "${2:-}" "${3:-}" ;;
  serve) serve ;;
  *) echo "usage: easygate-localcheck run|set|status|read <after> <max>|serve" >&2; exit 2 ;;
esac
EOF

put 644 /etc/systemd/system/easygate-localcheck.service <<'EOF'
[Unit]
Description=EasyGate - checks the site's devices itself while the server cannot reach this gateway
After=wg-quick@wg0.service nftables.service

[Service]
Type=simple
ExecStart=/usr/local/sbin/easygate-localcheck run
Restart=always
RestartSec=10
Nice=10
RuntimeDirectory=easygate-localcheck
ProtectSystem=full
ProtectHome=yes
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable easygate-localcheck.service >/dev/null 2>&1
systemctl restart easygate-localcheck.service || warn "local checks: the service did not start"

# The server reads the results here (v0.5.0): TCP 9180 on the tunnel address only (the firewall allows only the
# server's tunnel address), one short-lived "easygate-localcheck serve" per connection. Nothing listens on the LAN.
put 644 /etc/systemd/system/easygate-report.socket <<EOF
[Unit]
Description=EasyGate - the server reads the device check results here (tunnel address only)
After=wg-quick@wg0.service

[Socket]
ListenStream=${GW_TUN}:9180
FreeBind=yes
Accept=yes
MaxConnections=4

[Install]
WantedBy=sockets.target
EOF
put 644 /etc/systemd/system/easygate-report@.service <<'EOF'
[Unit]
Description=EasyGate - sends the device check results to the server

[Service]
ExecStart=/usr/local/sbin/easygate-localcheck serve
StandardInput=socket
StandardOutput=socket
StandardError=journal
RuntimeMaxSec=15
Nice=10
ProtectSystem=full
ProtectHome=yes
PrivateTmp=yes
EOF
systemctl daemon-reload
systemctl enable easygate-report.socket >/dev/null 2>&1
systemctl restart easygate-report.socket || warn "local checks: the result reader (easygate-report.socket) did not start"

# ---- 8d. Zabbix proxy (v0.6.0) ------------------------------------------------
# The user, 2026-12-12: "I prefer the communication that is related to monitoring snmp or other protocols to be between
# the end devices and the gateway ... keep the throughput to the minimum". An ACTIVE Zabbix proxy runs here: it polls the
# site's switches (SNMP) and receives the Zabbix agents (agent 2, active) of the site's Linux / Windows servers on the
# LAN, keeps the data while the tunnel is down (offline buffer) and sends it compressed to the server's tunnel address
# (TCP 10051 over wg0; the EasyGate server passes it on to the central Zabbix). Installed here, but started only when
# the server sends its settings (portal: Administration > Settings > Monitoring > Zabbix; easygate-zabbix set):
# name, TLS-PSK key, buffer. The LAN opening for the agents (TCP 10051, set zabbix_src) holds only the site's
# subnets, and only while Zabbix is on.
ZBX_SERIES="8.0"
ZBX_RELEASE="zabbix-release_8.0-1+ubuntu26.04_all.deb"
ZBX_RELEASE_SHA256="6d4fe888abea5ff244a9297ea1c68476d384c79160f7d14d9d359f3fbfb16a70"
install_zabbix() {
  if ! dpkg -s zabbix-release >/dev/null 2>&1 || [[ "$(dpkg-query -W -f='${Version}' zabbix-release 2>/dev/null)" != 2:${ZBX_SERIES}* ]]; then
    local deb
    deb=$(mktemp /tmp/zabbix-release.XXXXXX.deb)
    curl -fsSL --max-time 120 -o "$deb" "https://repo.zabbix.com/zabbix/${ZBX_SERIES}/release/ubuntu/pool/main/z/zabbix-release/${ZBX_RELEASE//+/%2B}" || { rm -f "$deb"; return 1; }
    echo "${ZBX_RELEASE_SHA256}  $deb" | sha256sum -c --quiet || { rm -f "$deb"; warn "Zabbix: the repository package does not match its pinned hash"; return 1; }
    apt-get "${APT_LOCK[@]}" install -y -q "$deb" >/dev/null || { rm -f "$deb"; return 1; }
    rm -f "$deb"
    apt_update || return 1
  fi
  # --force-confold: the proxy's settings file is EasyGate's (easygate-zabbix writes it); a package update keeps it
  apt-get "${APT_LOCK[@]}" install -y -q -o Dpkg::Options::=--force-confold zabbix-proxy-sqlite3 >/dev/null || return 1
  install -d -o zabbix -g zabbix -m 750 /var/lib/zabbix
  # v0.6.1: fping for the templates' ping items (icmpping, icmppingloss, icmppingsec); found missing on Flamingo, 2026-12-13.
  # The removal script takes it away again only when this installer added it (the marker).
  if ! command -v fping >/dev/null; then
    apt-get "${APT_LOCK[@]}" install -y -q fping >/dev/null || { warn "Zabbix: fping could not be installed; the ping items stay unsupported"; return 0; }
    : > /etc/zabbix/.easygate-fping
  fi
  # the proxy runs as zabbix: fping must be able to send ICMP for it (unprivileged ICMP, or the raw-socket capability)
  if ! runuser -u zabbix -- fping -q -c1 -t500 127.0.0.1 >/dev/null 2>&1; then
    setcap cap_net_raw+ep "$(command -v fping)" 2>/dev/null || warn "Zabbix: fping cannot send ICMP as the zabbix user"
  fi
  # v0.7.0 (M1 part 6): Zabbix agent 2 for the gateway's own health (disk, memory, units, tunnel). It sends only to this
  # gateway's proxy on 127.0.0.1 and listens on 127.0.0.1 only; off while the proxy is off. Removed again only if added here.
  if ! dpkg -s zabbix-agent2 >/dev/null 2>&1; then
    if apt-get "${APT_LOCK[@]}" install -y -q -o Dpkg::Options::=--force-confold zabbix-agent2 >/dev/null; then
      : > /etc/zabbix/.easygate-agent2
    else
      warn "Zabbix: agent 2 could not be installed; the gateway's own health is not read"
    fi
  fi
  return 0
}

put 755 /usr/local/sbin/easygate-zabbix <<'EOF'
#!/usr/bin/env bash
# EasyGate - the Zabbix proxy of this gateway (installer v0.6.0; fping from v0.6.1). Run by the EasyGate server over the tunnel:
#   set        the settings on stdin (KEY=value lines, below); every line is checked, the proxy's own config test
#              must pass, then the proxy is (re)started or stopped; prints the status line and the settings' hash
#   status     one line: "zabbix hash=<sha256|none> active=0|1 version=x.y.z lan=<gateway LAN address>"
#   firewall   the agents' subnets of the settings into the firewall (zabbix-proxy start, after a firewall reload)
#   rewrite    the proxy's settings file again from the saved settings (the installer, after an upgrade); no restart
#   versions   (v0.7.0) the series and, per Zabbix package, the installed and the newest version of the Zabbix repository
#   upgrade V  (v0.7.0) every Zabbix package to exactly version V of the installed series (chosen by the server); never down
# From v0.7.0 the proxy's settings also start Zabbix agent 2 for the gateway's own health (host eg-gwh-<id>, to this
# proxy on 127.0.0.1); it stops with the proxy.
set -uo pipefail
CONF=/etc/easygate-gateway/zabbix.conf
PROXY_CONF=/etc/zabbix/zabbix_proxy.conf
PSK_FILE=/etc/zabbix/easygate-proxy.psk
AGENT_CONF=/etc/zabbix/zabbix_agent2.conf
die() { echo "$*" >&2; exit 3; }
num() { [[ "$1" =~ ^[0-9]{1,6}$ ]] && (( $1 >= $2 && $1 <= $3 )); }

parse() {   # parse <file>: ENABLED NAME SERVER PSK_IDENTITY PSK OFFLINE_HOURS SEND_SECONDS CONFIG_SECONDS NETS; 1 = a wrong line
  ENABLED=0; NAME=""; SERVER=""; PSK_IDENTITY=""; PSK=""; OFFLINE_HOURS=72; SEND_SECONDS=10; CONFIG_SECONDS=300; NETS=""
  local line k v n
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -z "$line" || "$line" == \#* ]] && continue
    [[ "$line" =~ ^([A-Z_]+)=(.*)$ ]] || return 1
    k=${BASH_REMATCH[1]}; v=${BASH_REMATCH[2]}
    case "$k" in
      ENABLED) [[ "$v" =~ ^[01]$ ]] || return 1; ENABLED=$v ;;
      NAME) [[ "$v" =~ ^eg-gw-[0-9]{1,9}$ ]] || return 1; NAME=$v ;;
      PSK_IDENTITY) [[ "$v" =~ ^eg-gw-[0-9]{1,9}$ ]] || return 1; PSK_IDENTITY=$v ;;
      SERVER) [[ "$v" =~ ^100\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || return 1; SERVER=$v ;;
      PSK) [[ "$v" =~ ^[0-9a-f]{64}$ ]] || return 1; PSK=$v ;;
      OFFLINE_HOURS) num "$v" 1 720 || return 1; OFFLINE_HOURS=$v ;;
      SEND_SECONDS) num "$v" 1 3600 || return 1; SEND_SECONDS=$v ;;
      CONFIG_SECONDS) num "$v" 10 3600 || return 1; CONFIG_SECONDS=$v ;;
      NETS) for n in $v; do [[ "$n" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]{1,2})?$ ]] || return 1; done; NETS=$v ;;
      *) return 1 ;;
    esac
  done < "$1"
  if [[ $ENABLED == 1 ]]; then [[ -n "$NAME" && -n "$SERVER" && -n "$PSK" && "$PSK_IDENTITY" == "$NAME" ]] || return 1; fi
  return 0
}

firewall() {
  nft list set inet easygate zabbix_src >/dev/null 2>&1 || return 0   # a firewall from before v0.6.0: nothing to open
  nft flush set inet easygate zabbix_src
  ENABLED=0; [[ -f "$CONF" ]] && parse "$CONF"
  if [[ $ENABLED == 1 && -n "$NETS" ]]; then nft add element inet easygate zabbix_src "{ ${NETS// /, } }"; fi
  return 0
}

lan_ip() {
  local dev
  dev=$(ip -4 route show default | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
  [[ -n "$dev" ]] && ip -4 -o addr show dev "$dev" | awk 'NR==1{split($4,a,"/"); print a[1]}'
}

status() {
  local h=none active=0 ver lan
  [[ -f "$CONF" ]] && h=$(sha256sum "$CONF" | cut -d' ' -f1)
  systemctl is-active --quiet zabbix-proxy && active=1
  ver=$(zabbix_proxy -V 2>/dev/null | head -n1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1)
  lan=$(lan_ip)
  local agent=0
  systemctl is-active --quiet zabbix-agent2 && agent=1
  echo "zabbix hash=$h active=$active version=${ver:-none} lan=${lan:-none} agent=$agent"
}

write_proxy_conf() {   # write_proxy_conf <file>
  cat > "$1" <<CONF
# EasyGate: written by easygate-zabbix from the EasyGate server's settings. Changes here are overwritten.
ProxyMode=0
Server=${SERVER}
Hostname=${NAME}
LogFile=/var/log/zabbix/zabbix_proxy.log
LogFileSize=10
PidFile=/run/zabbix/zabbix_proxy.pid
SocketDir=/run/zabbix
DBName=/var/lib/zabbix/zabbix_proxy.db
ProxyOfflineBuffer=${OFFLINE_HOURS}
DataSenderFrequency=${SEND_SECONDS}
ProxyConfigFrequency=${CONFIG_SECONDS}
ListenPort=10051
Timeout=4
FpingLocation=$(command -v fping || echo /usr/bin/fping)
LogSlowQueries=3000
StatsAllowedIP=127.0.0.1
TLSConnect=psk
TLSPSKIdentity=${NAME}
TLSPSKFile=${PSK_FILE}
CONF
}

write_agent_conf() {   # write_agent_conf <file>: agent 2 of the gateway itself, to its own proxy only
  cat > "$1" <<CONF
# EasyGate: written by easygate-zabbix. The gateway's own health, sent to this gateway's proxy. Changes here are overwritten.
Hostname=${NAME/eg-gw-/eg-gwh-}
Server=127.0.0.1
ServerActive=127.0.0.1:10051
ListenIP=127.0.0.1
ListenPort=10050
PidFile=/run/zabbix/zabbix_agent2.pid
LogFile=/var/log/zabbix/zabbix_agent2.log
LogFileSize=10
Include=/etc/zabbix/zabbix_agent2.d/plugins.d/*.conf
Include=/etc/zabbix/zabbix_agent2.d/easygate-*.conf
CONF
}

agent_write() {   # the agent's settings file (no restart); nothing when agent 2 is not installed
  command -v zabbix_agent2 >/dev/null || return 0
  local t; t=$(mktemp /etc/zabbix/.easygate-agent.XXXXXX)
  write_agent_conf "$t"; chown root:zabbix "$t"; chmod 640 "$t"; mv -f "$t" "$AGENT_CONF"
}

agent_start() {
  command -v zabbix_agent2 >/dev/null || return 0
  agent_write
  systemctl enable zabbix-agent2 >/dev/null 2>&1
  systemctl restart zabbix-agent2 || echo "warning: Zabbix agent 2 did not start (see /var/log/zabbix/zabbix_agent2.log)" >&2
}

set_conf() {
  local tmp ptmp ktmp out
  mkdir -p "${CONF%/*}"
  tmp=$(mktemp "${CONF%/*}/.zabbix.XXXXXX")
  head -c 8192 > "$tmp"
  parse "$tmp" || { rm -f "$tmp"; die "settings refused: a line is unknown or out of range"; }
  if [[ $ENABLED == 1 ]]; then
    grep -qxF "AllowedIPs = ${SERVER}/32" /etc/wireguard/wg0.conf || { rm -f "$tmp"; die "settings refused: the server address is not this gateway's server"; }
    command -v zabbix_proxy >/dev/null || { rm -f "$tmp"; die "the Zabbix proxy is not installed on this gateway (installer 0.6.0 or later)"; }
    install -d -o zabbix -g zabbix -m 750 /var/lib/zabbix
    ptmp=$(mktemp /etc/zabbix/.easygate-proxy.XXXXXX); ktmp=$(mktemp /etc/zabbix/.easygate-psk.XXXXXX)
    write_proxy_conf "$ptmp"; printf '%s\n' "$PSK" > "$ktmp"
    chown root:zabbix "$ptmp" "$ktmp"; chmod 640 "$ptmp" "$ktmp"
    # the proxy's own check of its settings, where this version has it
    if zabbix_proxy --help 2>&1 | grep -q -- '--test-config'; then
      if ! out=$(runuser -u zabbix -- zabbix_proxy -T -c "$ptmp" 2>&1); then
        rm -f "$tmp" "$ptmp" "$ktmp"; die "settings refused by the Zabbix proxy: $(printf '%s' "$out" | tail -n1)"
      fi
    fi
    mv -f "$ktmp" "$PSK_FILE"; mv -f "$ptmp" "$PROXY_CONF"
    chmod 600 "$tmp"; mv -f "$tmp" "$CONF"
    systemctl enable zabbix-proxy >/dev/null 2>&1
    systemctl restart zabbix-proxy || die "the Zabbix proxy did not start (see /var/log/zabbix/zabbix_proxy.log)"
    agent_start
  else
    systemctl disable --now zabbix-proxy >/dev/null 2>&1 || true
    rm -f "$PSK_FILE"
    systemctl disable --now zabbix-agent2 >/dev/null 2>&1 || true
    chmod 600 "$tmp"; mv -f "$tmp" "$CONF"
  fi
  firewall
  status
  sha256sum "$CONF" | cut -d' ' -f1
}

rewrite() {
  local ptmp
  [[ -f "$CONF" ]] || return 0
  parse "$CONF" || die "the saved settings are not valid; the server sends them again"
  [[ $ENABLED == 1 ]] || return 0
  ptmp=$(mktemp /etc/zabbix/.easygate-proxy.XXXXXX)
  write_proxy_conf "$ptmp"
  chown root:zabbix "$ptmp"; chmod 640 "$ptmp"
  mv -f "$ptmp" "$PROXY_CONF"
  agent_write
}

# v0.7.1: Ubuntu's automatic updates (unattended-upgrades) may hold the package lock while this runs (Nissiblu,
# 2026-12-14: every "apt-get install" failed at once and Zabbix / syslog were skipped). apt waits for the dpkg lock with
# DPkg::Lock::Timeout; "apt-get update" does not wait for the package lists' lock (tested with apt 3.2), so apt_update
# tries again while that lock is held (and only then: any other failure is reported at once).
APT_LOCK=(-o DPkg::Lock::Timeout=900)
apt_update() {
  local i err
  for ((i = 0; i < 90; i++)); do
    err=$(LC_ALL=C apt-get "${APT_LOCK[@]}" -q update 2>&1 >/dev/null) && return 0
    [[ "$err" == *"Could not get lock"* ]] || { printf '%s\n' "$err" >&2; return 1; }
    (( i )) || echo "waiting for the package lists (another apt, e.g. the automatic updates, is running)..." >&2
    sleep 10
  done
  printf '%s\n' "$err" >&2
  return 1
}
# ---- Zabbix package updates (v0.7.0; managed by the EasyGate server: it chooses the version, the user presses Update) ----
zpkgs() { dpkg-query -W -f='${Package} ${Status}\n' 'zabbix-*' 2>/dev/null | awk '$NF=="installed" && $1!="zabbix-release"{print $1}'; }
upstream() { if [[ "${1:-}" =~ ^[0-9]+:([0-9]+\.[0-9]+\.[0-9]+)-[^[:space:]]+$ ]]; then echo "${BASH_REMATCH[1]}"; else echo none; fi; }
series() { local r; r=$(dpkg-query -W -f='${Version}' zabbix-release 2>/dev/null); [[ "$r" =~ ^[0-9]+:([0-9]+\.[0-9]+)- ]] && echo "${BASH_REMATCH[1]}"; }
newest() {   # newest <pkg> [x.y.z]: the full version from the Zabbix repository (the newest, or the one of that upstream version)
  apt-cache madison "$1" 2>/dev/null | awk -F' [|] ' -v p="$1" -v w="${2:-}" '{gsub(/ /,"",$1)} $1==p && $3 ~ /repo\.zabbix\.com\/zabbix\// && (w=="" || index($2, ":" w "-")==index($2, ":")) {print $2; exit}'
}
pkg_lines() { local p; for p in $(zpkgs); do echo "pkg $p installed=$(upstream "$(dpkg-query -W -f='${Version}' "$p" 2>/dev/null)") candidate=$(upstream "$(newest "$p")")"; done; }
versions() {   # "series 8.0", then per package "pkg <name> installed=<x.y.z|none> candidate=<x.y.z|none>"
  apt_update || echo "warning: the package lists could not be read" >&2
  echo "series $(series)"
  pkg_lines
}
upgrade() {    # upgrade <x.y.z>: every Zabbix package here to exactly that version of this gateway's series; never down
  local want=${1:-} s p full cur args=()
  s=$(series)
  [[ -n "$s" && "$want" =~ ^[0-9]+\.[0-9]+\.[0-9]{1,3}$ && "${want%.*}" == "$s" ]] || die "refused: $want is not a version of the installed series ${s:-?}"
  apt_update || die "the package lists could not be read"
  for p in $(zpkgs); do
    full=$(newest "$p" "$want")
    [[ -n "$full" ]] || die "$p $want is not in the Zabbix repository"
    cur=$(dpkg-query -W -f='${Version}' "$p" 2>/dev/null)
    dpkg --compare-versions "$cur" gt "$full" && die "refused: $p $(upstream "$cur") is newer than $want"
    args+=("$p=$full")
  done
  (( ${#args[@]} )) || die "no Zabbix package is installed here"
  DEBIAN_FRONTEND=noninteractive apt-get "${APT_LOCK[@]}" install -y -q -o Dpkg::Options::=--force-confold "${args[@]}" >/dev/null || die "the update failed (apt-get install)"
  for p in zabbix-proxy zabbix-agent2; do
    if systemctl is-enabled --quiet "$p" 2>/dev/null; then systemctl restart "$p" || die "$p did not start after the update"; fi
  done
  echo "series $s"
  pkg_lines
  status
}

case "${1:-}" in
  set) set_conf ;;
  status) status ;;
  firewall) firewall ;;
  rewrite) rewrite ;;
  versions) versions ;;
  upgrade) upgrade "${2:-}" ;;
  *) echo "usage: easygate-zabbix set|status|firewall|rewrite|versions|upgrade <x.y.z>" >&2; exit 2 ;;
esac
EOF

# v0.7.0: the gateway's own health values that need root (the tunnel), written every minute for agent 2 (runs as zabbix)
put 755 /usr/local/sbin/easygate-health <<'EOF'
#!/usr/bin/env bash
# EasyGate - writes /run/easygate/health (key=value) every minute for Zabbix agent 2 (UserParameter easygate.health[key]):
#   version          the installer version of this gateway
#   wg_handshake_age seconds since the tunnel's last handshake (-1 = none yet)
#   events_enabled   1 = the server turned the syslog / traps collector on (its settings), 0 = off
#   events_on        1 = syslog / traps collector on (easygate-events), 0 = off
#   events_age       seconds since the collector's buffer last grew (-1 = empty)
set -uo pipefail
export LC_ALL=C
d=/run/easygate; mkdir -p "$d"; chmod 755 "$d"
now=$(date +%s)
hs=$(wg show wg0 latest-handshakes 2>/dev/null | awk 'BEGIN{m=0} $2>m{m=$2} END{print m+0}')
if [[ -z "$hs" || "$hs" == 0 ]]; then hs=-1; else hs=$((now - hs)); fi
on=0; systemctl is-active --quiet easygate-events && on=1
en=0; grep -qx 'ENABLED=1' /etc/easygate-gateway/events.conf 2>/dev/null && en=1
age=-1; f=/var/lib/easygate-gateway/events.log
[[ -s "$f" ]] && age=$((now - $(stat -c %Y "$f")))
t=$(mktemp "$d/.health.XXXXXX")
printf 'version=%s\nwg_handshake_age=%s\nevents_enabled=%s\nevents_on=%s\nevents_age=%s\n' "$(cat /etc/easygate-gateway.version 2>/dev/null)" "$hs" "$en" "$on" "$age" > "$t"
chmod 644 "$t"; mv -f "$t" "$d/health"
EOF
put 644 /etc/systemd/system/easygate-health.service <<'EOF'
[Unit]
Description=EasyGate gateway health values for Zabbix agent 2
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/easygate-health
EOF
put 644 /etc/systemd/system/easygate-health.timer <<'EOF'
[Unit]
Description=EasyGate gateway health values every minute
[Timer]
OnBootSec=30
OnUnitActiveSec=60
AccuracySec=5
[Install]
WantedBy=timers.target
EOF
mkd 755 /etc/zabbix/zabbix_agent2.d
put 644 /etc/zabbix/zabbix_agent2.d/easygate-health.conf <<'EOF'
# EasyGate: the gateway's own values (written every minute by easygate-health). Keys: version, wg_handshake_age,
# events_enabled, events_on, events_age. The key is a word only (the agent refuses other characters in parameters).
UserParameter=easygate.health[*],sed -n 's/^$1=//p' /run/easygate/health
EOF

mkd 755 /etc/systemd/system/zabbix-proxy.service.d
put 644 /etc/systemd/system/zabbix-proxy.service.d/easygate.conf <<'EOF'
# EasyGate: the agents' LAN opening follows the proxy's settings; started after the firewall and the tunnel
[Unit]
After=nftables.service wg-quick@wg0.service
[Service]
ExecStartPre=/usr/local/sbin/easygate-zabbix firewall
EOF
systemctl daemon-reload
if install_zabbix; then
  ZBX_ON=0
  [[ -f /etc/easygate-gateway/zabbix.conf ]] && grep -qx 'ENABLED=1' /etc/easygate-gateway/zabbix.conf && ZBX_ON=1
  if (( ZBX_ON )); then
    # the proxy's settings file again from the saved settings: a new installer may add lines to it (v0.6.1: FpingLocation)
    /usr/local/sbin/easygate-zabbix rewrite || warn "Zabbix: the proxy's settings could not be rewritten; the server sends them again"
    systemctl restart zabbix-proxy || warn "Zabbix: the proxy did not start (see /var/log/zabbix/zabbix_proxy.log)"
    if command -v zabbix_agent2 >/dev/null; then
      systemctl enable zabbix-agent2 >/dev/null 2>&1
      systemctl restart zabbix-agent2 || warn "Zabbix: agent 2 did not start (see /var/log/zabbix/zabbix_agent2.log)"
    fi
  else
    # installed, but off until the server sends its settings
    systemctl disable --now zabbix-proxy >/dev/null 2>&1 || true
    systemctl disable --now zabbix-agent2 >/dev/null 2>&1 || true
  fi
  /usr/local/sbin/easygate-zabbix firewall || true
  systemctl daemon-reload
  systemctl enable --now easygate-health.timer >/dev/null 2>&1 || warn "the gateway's health values timer did not start"
  ZABBIX_STATE="Zabbix proxy $(zabbix_proxy -V 2>/dev/null | head -n1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1) installed ($( (( ZBX_ON )) && echo running || echo "off until the server turns it on"))"
else
  warn "Zabbix: the proxy could not be installed (repo.zabbix.com reachable?). Everything else works; run the installer again later."
  ZABBIX_STATE="not installed (run the installer again)"
fi

# ---- 8e. Syslog and SNMP traps of the site's devices (v0.7.0) -----------------
# The user, 2026-12-14 (M1 part 5): EasyGate's own collector, SNMPv3 informs, syslog "notice" and above. The site's
# switches send syslog (UDP 514) and SNMPv3 informs (UDP 162) to this gateway's LAN address; only the site's subnets
# are let in (set events_src, filled from the server's settings). rsyslog hands the messages to easygate-events through
# a pipe, snmptrapd hands each inform to it; it numbers them in a buffer (kept KEEP_HOURS / MAX_MB, also while the
# tunnel is down) and the server reads them through the tunnel (easygate-report.socket, "E <after> <max>"). Installed
# here, but off until the server sends its settings (portal: Administration > Settings > Monitoring > Syslog and traps):
# the highest syslog level kept, the buffer, the SNMPv3 users of the customer's SNMP profiles and the engine ID.
EVENTS_STATE="off until the server turns it on"
install_events() {
  local missing=()
  dpkg -s rsyslog >/dev/null 2>&1 || missing+=(rsyslog)
  dpkg -s snmptrapd >/dev/null 2>&1 || missing+=(snmptrapd)
  if (( ${#missing[@]} )); then
    apt-get "${APT_LOCK[@]}" install -y -q "${missing[@]}" >/dev/null || return 1
    # the removal script takes away only what this installer added
    mkdir -p /etc/easygate-gateway
    for p in "${missing[@]}"; do : > "/etc/easygate-gateway/.added-$p"; done
  fi
  # the package's own trap daemon is not used (EasyGate runs its own unit with its own settings)
  systemctl disable --now snmptrapd.service snmptrapd.socket >/dev/null 2>&1 || true
  systemctl mask snmptrapd.service snmptrapd.socket >/dev/null 2>&1 || true
  return 0
}

put 755 /usr/local/sbin/easygate-events <<'EOF'
#!/usr/bin/env bash
# EasyGate - syslog and SNMP traps of the site's devices (installer v0.7.0). Run by the EasyGate server over the tunnel,
# by rsyslog / snmptrapd and by its own service:
#   set                the settings on stdin (KEY=value and USER lines, below); every line is checked; rsyslog and the
#                      trap daemon are set up again only when their part changed; prints the status line and the hash
#   status             one line: "events hash=<sha256|none> on=0|1 syslog=0|1 traps=0|1 seq=<n> lines=<n> bytes=<n> first=<epoch> lan=<LAN address>"
#   firewall           the senders' subnets of the settings into the firewall (set events_src)
#   follow             the loop (easygate-events.service): rsyslog's pipe into the buffer, the buffer trimmed
#   trap               snmptrapd's traphandle: one notification on stdin into the buffer
#   read <after> <max> "L <last number>", then the buffer lines after <after> (at most <max>)
# Buffer lines: "<seq> <epoch> S <ip> <severity> <facility> <message>" and "<seq> <epoch> T <ip> <oid value | oid value ...>".
set -uo pipefail
export LC_ALL=C
CONF=/etc/easygate-gateway/events.conf
DIR=/var/lib/easygate-gateway
LOG=$DIR/events.log; SEQF=$DIR/events.seq; LOCK=$DIR/events.lock
PIPE=/var/log/easygate/events.pipe
RSYSLOG_CONF=/etc/rsyslog.d/30-easygate-events.conf
TRAPD_CONF=/etc/easygate-gateway/snmptrapd.conf
TRAPD_DIR=$DIR/snmptrapd
die() { echo "$*" >&2; exit 3; }
num() { [[ "$1" =~ ^[0-9]{1,6}$ ]] && (( 10#$1 >= $2 && 10#$1 <= $3 )); }

# parse <file>: ENABLED MAX_SEV KEEP_HOURS MAX_MB NETS ENGINE and the USER lines; 1 = a wrong line
parse() {
  ENABLED=0; MAX_SEV=5; KEEP_HOURS=72; MAX_MB=20; NETS=""; ENGINE=""; U_LINES=()
  [[ -r "$1" ]] || return 0
  local line k v n
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -z "$line" || "$line" == \#* ]] && continue
    if [[ "$line" =~ ^USER\ ([A-Za-z0-9._-]{1,32})\ (priv|auth)\ (MD5|SHA|SHA-256)\ ([0-9a-f]{16,254})\ (-|DES|AES|AES-256)\ (-|[0-9a-f]{16,254})$ ]]; then
      [[ ${BASH_REMATCH[2]} == auth || ( ${BASH_REMATCH[5]} != - && ${BASH_REMATCH[6]} != - ) ]] || return 1
      (( ${#U_LINES[@]} < 20 )) || return 1
      U_LINES+=("$line"); continue
    fi
    [[ "$line" =~ ^([A-Z_]+)=(.*)$ ]] || return 1
    k=${BASH_REMATCH[1]}; v=${BASH_REMATCH[2]}
    case "$k" in
      ENABLED) [[ "$v" =~ ^[01]$ ]] || return 1; ENABLED=$v ;;
      MAX_SEV) [[ "$v" =~ ^[0-7]$ ]] || return 1; MAX_SEV=$v ;;
      KEEP_HOURS) num "$v" 1 168 || return 1; KEEP_HOURS=$((10#$v)) ;;
      MAX_MB) num "$v" 1 200 || return 1; MAX_MB=$((10#$v)) ;;
      ENGINE) [[ "$v" =~ ^[a-z0-9-]{4,27}$ ]] || return 1; ENGINE=$v ;;
      NETS) for n in $v; do [[ "$n" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]{1,2})?$ ]] || return 1; done; NETS=$v ;;
      *) return 1 ;;
    esac
  done < "$1"
  if [[ $ENABLED == 1 ]]; then [[ -n "$ENGINE" && -n "$NETS" ]] || return 1; fi
  return 0
}

load() { parse "$CONF" || { logger -t easygate-events "the settings have a wrong line: not used"; ENABLED=0; }; }

firewall() {
  nft list set inet easygate events_src >/dev/null 2>&1 || return 0   # a firewall from before v0.7.0: nothing to open
  nft flush set inet easygate events_src
  load
  if [[ $ENABLED == 1 && -n "$NETS" ]]; then nft add element inet easygate events_src "{ ${NETS// /, } }"; fi
  return 0
}

# Lines "<epoch> ..." from stdin into the buffer as "<seq> <epoch> ...", under the lock.
append() {
  mkdir -p "$DIR"
  (
    flock 9
    local s=0 line
    [[ -r "$SEQF" ]] && read -r s < "$SEQF"
    [[ "$s" =~ ^[0-9]{1,15}$ ]] || s=0
    while IFS= read -r line; do
      [[ -n "$line" ]] || continue
      s=$((s + 1)); printf '%s %s\n' "$s" "$line" >> "$LOG"
    done
    printf '%s\n' "$s" > "$SEQF"
    chmod 600 "$LOG" "$SEQF" 2>/dev/null
  ) 9>"$LOCK"
}

# Older than KEEP_HOURS, then above MAX_MB (oldest first): dropped.
trim() {
  (
    flock 9
    [[ -s "$LOG" ]] || exit 0
    local cut max first size
    cut=$(( $(date +%s) - KEEP_HOURS * 3600 )); max=$(( MAX_MB * 1024 * 1024 ))
    read -r _ first _ < "$LOG"; size=$(stat -c %s "$LOG")
    (( ${first:-0} < cut || size > max )) || exit 0
    awk -v c="$cut" '$2 + 0 >= c' "$LOG" > "$LOG.tmp"
    if (( $(stat -c %s "$LOG.tmp") > max )); then tail -c "$max" "$LOG.tmp" | tail -n +2 > "$LOG.tmp2"; mv -f "$LOG.tmp2" "$LOG.tmp"; fi
    chmod 600 "$LOG.tmp"; mv -f "$LOG.tmp" "$LOG"
  ) 9>"$LOCK"
}

# rsyslog's lines "<epoch> <ip> <severity> <facility> <message>" -> "<epoch> S <ip> <severity> <facility> <message>"
# (checked; control characters made spaces; the message cut at 1000 characters; above MAX_SEV dropped)
syslog_lines() {
  LC_ALL=C awk -v m="$MAX_SEV" '
    $1 ~ /^[0-9]+$/ && length($1) <= 11 && $2 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && $3 ~ /^[0-7]$/ && $3 + 0 <= m + 0 && $4 ~ /^[0-9]+$/ && length($4) <= 2 {
      msg = $0
      for (i = 1; i <= 4; i++) { sub(/^[^ ]* /, "", msg) }
      gsub(/[^ -~]/, " ", msg)
      if (length(msg) > 1000) msg = substr(msg, 1, 1000)
      printf "%s S %s %s %s %s\n", $1, $2, $3, $4, msg
    }'
}

follow() {
  local line batch now last_trim=0
  mkdir -p "$DIR" "${PIPE%/*}"
  [[ -p "$PIPE" ]] || { rm -f "$PIPE"; mkfifo "$PIPE"; }
  # rsyslog writes as its own user (syslog); nobody else may
  chown root:syslog "$PIPE" 2>/dev/null || true; chmod 620 "$PIPE"
  exec 3<>"$PIPE"
  load
  while true; do
    batch=""
    if IFS= read -r -t 5 line <&3; then
      batch=$line$'\n'
      local n=1
      while (( n < 500 )) && IFS= read -r -t 0.2 line <&3; do batch+=$line$'\n'; n=$((n + 1)); done
      [[ $ENABLED == 1 ]] && printf '%s' "$batch" | syslog_lines | append
    fi
    now=$(date +%s)
    if (( now - last_trim >= 600 )); then load; trim; last_trim=$now; fi
  done
}

# snmptrapd's traphandle: host name, "UDP: [a.b.c.d]:port->[...]:162", then "OID value" lines
trap_in() {
  local host addr ip line text="" n=0
  IFS= read -r host || exit 0
  IFS= read -r addr || exit 0
  [[ "$addr" =~ \[([0-9]{1,3}(\.[0-9]{1,3}){3})\] ]] || exit 0
  ip=${BASH_REMATCH[1]}
  while IFS= read -r line; do
    (( n < 40 )) || continue
    line=${line//[^ -~]/ }
    text+="${text:+ | }$line"; n=$((n + 1))
  done
  load
  [[ $ENABLED == 1 ]] || exit 0
  printf '%s T %s %s\n' "$(date +%s)" "$ip" "${text:0:2000}" | append
}

read_log() {
  [[ "${1:-}" =~ ^[0-9]{1,15}$ && "${2:-}" =~ ^[0-9]{1,5}$ ]] || { echo "usage: read <after> <max>" >&2; exit 2; }
  local s=0
  [[ -r "$SEQF" ]] && read -r s < "$SEQF"
  [[ "$s" =~ ^[0-9]{1,15}$ ]] || s=0
  echo "L $s"
  [[ -s "$LOG" ]] || exit 0
  ( flock -s 9; awk -v a="$1" '$1 + 0 > a + 0' "$LOG" | head -n $(( $2 + 1 )) ) 9>"$LOCK"
}

lan_ip() {
  local dev
  dev=$(ip -4 route show default | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
  [[ -n "$dev" ]] && ip -4 -o addr show dev "$dev" | awk 'NR==1{split($4,a,"/"); print a[1]}'
}

status() {
  local h=none on=0 sy=0 tr=0 s=0 lines=0 bytes=0 first=0 lan
  [[ -f "$CONF" ]] && h=$(sha256sum "$CONF" | cut -d' ' -f1)
  load; on=$ENABLED
  [[ -f "$RSYSLOG_CONF" ]] && systemctl is-active --quiet rsyslog && systemctl is-active --quiet easygate-events && sy=1
  systemctl is-active --quiet easygate-snmptrapd && tr=1
  [[ -r "$SEQF" ]] && read -r s < "$SEQF"
  if [[ -s "$LOG" ]]; then lines=$(wc -l < "$LOG"); bytes=$(stat -c %s "$LOG"); read -r _ first _ < "$LOG"; fi
  lan=$(lan_ip)
  echo "events hash=$h on=$on syslog=$sy traps=$tr seq=${s:-0} lines=$lines bytes=$bytes first=${first:-0} lan=${lan:-none}"
}

unhex() { local h=$1 out=""; while [[ -n "$h" ]]; do out+="\\x${h:0:2}"; h=${h:2}; done; printf '%b' "$out"; }
quote() { local v=${1//\\/\\\\}; v=${v//\"/\\\"}; printf '"%s"' "$v"; }

write_rsyslog() {   # write_rsyslog <file>
  cat > "$1" <<CONF
# EasyGate: written by easygate-events from the EasyGate server's settings. Changes here are overwritten.
# The site's devices send syslog here (UDP 514; the firewall lets in only the site's subnets). Levels 0-${MAX_SEV} go to
# easygate-events (its pipe), nothing of it into the gateway's own logs.
module(load="imudp")
template(name="easygate_events" type="string" string="%timegenerated:::date-unixtimestamp% %fromhost-ip% %syslogseverity% %syslogfacility% %rawmsg-after-pri%\n")
ruleset(name="easygate_events") {
  if \$syslogseverity <= ${MAX_SEV} then {
    action(type="ompipe" pipe="${PIPE}" template="easygate_events" queue.type="LinkedList" queue.size="20000" action.resumeRetryCount="-1")
  }
  stop
}
input(type="imudp" port="514" ruleset="easygate_events" rateLimit.interval="10" rateLimit.burst="5000")
CONF
}

write_trapd() {   # write_trapd <file>
  local line name level ap ak pp pk
  {
    echo "# EasyGate: written by easygate-events from the EasyGate server's settings. Changes here are overwritten."
    echo "# SNMPv3 informs only (the users of the customer's SNMP profiles); no community, nothing logged here."
    echo "engineID $ENGINE"
    echo "disableAuthorization no"
    echo "doNotLogTraps yes"
    for line in "${U_LINES[@]}"; do
      read -r _ name level ap ak pp pk <<<"$line"
      if [[ $level == priv ]]; then
        echo "createUser $name $ap $(quote "$(unhex "$ak")") $pp $(quote "$(unhex "$pk")")"
      else
        echo "createUser $name $ap $(quote "$(unhex "$ak")")"
      fi
      echo "authUser execute $name $level"
    done
    echo "traphandle default /usr/local/sbin/easygate-events trap"
  } > "$1"
}

same() { [[ -f "$2" ]] && cmp -s "$1" "$2"; }

set_conf() {
  local tmp rtmp ttmp changed_r=0 changed_t=0
  mkdir -p "${CONF%/*}" "$DIR"
  tmp=$(mktemp "${CONF%/*}/.events.XXXXXX")
  head -c 16384 > "$tmp"
  parse "$tmp" || { rm -f "$tmp"; die "settings refused: a line is unknown or out of range"; }
  if [[ $ENABLED == 1 ]]; then
    command -v rsyslogd >/dev/null && command -v snmptrapd >/dev/null || { rm -f "$tmp"; die "rsyslog / snmptrapd are not installed on this gateway (installer 0.7.0 or later)"; }
    rtmp=$(mktemp /etc/rsyslog.d/.easygate-events.XXXXXX); ttmp=$(mktemp "${CONF%/*}/.snmptrapd.XXXXXX")
    write_rsyslog "$rtmp"; write_trapd "$ttmp"; chmod 644 "$rtmp"; chmod 600 "$ttmp"
    # rsyslog's own check of the new file, before it is used
    if ! rsyslogd -N1 -f "$rtmp" >/dev/null 2>&1; then rm -f "$tmp" "$rtmp" "$ttmp"; die "settings refused by rsyslog (rsyslogd -N1)"; fi
    if same "$rtmp" "$RSYSLOG_CONF"; then rm -f "$rtmp"; else mv -f "$rtmp" "$RSYSLOG_CONF"; changed_r=1; fi
    if same "$ttmp" "$TRAPD_CONF"; then rm -f "$ttmp"; else mv -f "$ttmp" "$TRAPD_CONF"; changed_t=1; fi
    chmod 600 "$tmp"; mv -f "$tmp" "$CONF"
    systemctl enable easygate-events easygate-snmptrapd >/dev/null 2>&1
    systemctl restart easygate-events || die "easygate-events did not start"
    if (( changed_r )) || ! systemctl is-active --quiet rsyslog; then systemctl restart rsyslog || die "rsyslog did not start"; fi
    if (( changed_t )) || ! systemctl is-active --quiet easygate-snmptrapd; then
      systemctl stop easygate-snmptrapd >/dev/null 2>&1
      # users only from the settings: the daemon's saved copies of earlier users are dropped
      rm -f "$TRAPD_DIR/snmptrapd.conf"
      systemctl start easygate-snmptrapd || die "the trap daemon did not start (journalctl -u easygate-snmptrapd)"
    fi
  else
    if [[ -f "$RSYSLOG_CONF" ]]; then rm -f "$RSYSLOG_CONF"; systemctl restart rsyslog >/dev/null 2>&1 || true; fi
    systemctl disable --now easygate-snmptrapd easygate-events >/dev/null 2>&1 || true
    rm -f "$TRAPD_CONF" "$TRAPD_DIR/snmptrapd.conf"
    chmod 600 "$tmp"; mv -f "$tmp" "$CONF"
  fi
  firewall
  status
  sha256sum "$CONF" | cut -d' ' -f1
}

case "${1:-}" in
  set) set_conf ;;
  status) status ;;
  firewall) firewall ;;
  follow) follow ;;
  trap) trap_in ;;
  read) read_log "${2:-}" "${3:-}" ;;
  *) echo "usage: easygate-events set|status|firewall|follow|trap|read <after> <max>" >&2; exit 2 ;;
esac
EOF

put 644 /etc/systemd/system/easygate-events.service <<'EOF'
[Unit]
Description=EasyGate - keeps the syslog of the site's devices for the server
After=nftables.service
Before=rsyslog.service

[Service]
Type=simple
ExecStartPre=/usr/local/sbin/easygate-events firewall
ExecStart=/usr/local/sbin/easygate-events follow
Restart=always
RestartSec=5
Nice=5
ProtectHome=yes
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
EOF
put 644 /etc/systemd/system/easygate-snmptrapd.service <<'EOF'
[Unit]
Description=EasyGate - receives the SNMPv3 informs of the site's devices (UDP 162)
After=network-online.target nftables.service easygate-events.service

[Service]
Type=simple
# its own saved state (engine boots, users) apart from the package's
Environment=SNMP_PERSISTENT_DIR=/var/lib/easygate-gateway/snmptrapd
ExecStartPre=/usr/bin/mkdir -p /var/lib/easygate-gateway/snmptrapd
ExecStart=/usr/sbin/snmptrapd -f -C -c /etc/easygate-gateway/snmptrapd.conf -On -Lsd -p /run/easygate-snmptrapd.pid udp:162
Restart=on-failure
RestartSec=10
ProtectHome=yes
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
if install_events; then
  EV_ON=0
  [[ -f /etc/easygate-gateway/events.conf ]] && grep -qx 'ENABLED=1' /etc/easygate-gateway/events.conf && EV_ON=1
  if (( EV_ON )); then
    systemctl restart easygate-events || warn "syslog / traps: easygate-events did not start"
    systemctl restart easygate-snmptrapd || warn "syslog / traps: the trap daemon did not start"
    EVENTS_STATE="syslog (UDP 514) and SNMPv3 informs (UDP 162) received"
  else
    systemctl disable --now easygate-events easygate-snmptrapd >/dev/null 2>&1 || true
  fi
  /usr/local/sbin/easygate-events firewall || true
else
  warn "syslog / traps: rsyslog / snmptrapd could not be installed. Everything else works; run the installer again later."
  EVENTS_STATE="not installed (run the installer again)"
fi

# ---- 9. Start tunnel --------------------------------------------------------
log "Starting tunnel..."
systemctl enable wg-quick@wg0 >/dev/null 2>&1
# the tunnel starts on UDP; the watchdog switches to the TCP fallback again if UDP is still blocked
systemctl stop easygate-tcp >/dev/null 2>&1 || true
systemctl restart wg-quick@wg0
systemctl enable --now easygate-watchdog.timer >/dev/null 2>&1
if (( RESTART_AFTER > 0 )); then
  log "Watchdog:         no reply for ${RESTART_AFTER}s: restart, try UDP then TCP"
else
  log "Watchdog:         no restarts (--restart-after 0); tries UDP then TCP when the server is lost"
fi
log "Retries if lost:  every ${RETRY_EVERY}s x ${RETRY_COUNT}, then every ${RETRY_THEN}s x ${RETRY_COUNT}, then every ${RETRY_LAST}s"
(( TCP_PORT > 0 )) && log "UDP check on TCP: every ${UDP_CHECK}s (doubling up to 4 h while UDP fails)"

# ---- 9b. Time: the EasyGate server over the VPN first, Ubuntu's servers as fallback ----
# The server answers time requests on its tunnel address only to this gateway.
TIME_SYNC="not configured"
if command -v chronyc >/dev/null 2>&1 && [[ -d /etc/chrony ]]; then
  mkd 755 /etc/chrony/sources.d
  put 644 /etc/chrony/sources.d/easygate.sources <<EOF
# EasyGate server over the VPN (generated by easygate-gateway-setup.sh). Ubuntu's own sources stay as fallback.
server ${SERVER_TUN} iburst prefer minpoll 6 maxpoll 10
EOF
  # Ubuntu's sources use NTS; chrony's default (authselectmode mix) then selects an unauthenticated source only
  # together with an authenticated one, so at a site that blocks NTS the EasyGate server was never used and the clock
  # ran free (2026-12-01). The EasyGate source is protected by the WireGuard tunnel, so selection ignores NTS:
  # the server (prefer) is used whenever it answers, Ubuntu's servers otherwise.
  mkd 755 /etc/chrony/conf.d
  want='# EasyGate (generated by easygate-gateway-setup.sh): the EasyGate server over the VPN is authenticated by WireGuard.
authselectmode ignore'
  if [[ "$(cat /etc/chrony/conf.d/easygate.conf 2>/dev/null)" != "$want" ]]; then
    printf '%s\n' "$want" | put 644 /etc/chrony/conf.d/easygate.conf
    systemctl restart chrony   # a directive: needs a restart, not a reload
  else
    chronyc reload sources >/dev/null 2>&1 || systemctl restart chrony
  fi
  TIME_SYNC="chrony: ${SERVER_TUN} (EasyGate server, preferred), Ubuntu servers as fallback"
elif systemctl cat systemd-timesyncd.service >/dev/null 2>&1; then
  mkd 755 /etc/systemd/timesyncd.conf.d
  put 644 /etc/systemd/timesyncd.conf.d/easygate.conf <<EOF
# EasyGate server over the VPN (generated by easygate-gateway-setup.sh)
[Time]
NTP=${SERVER_TUN}
FallbackNTP=ntp.ubuntu.com
EOF
  systemctl restart systemd-timesyncd
  TIME_SYNC="systemd-timesyncd: ${SERVER_TUN} (EasyGate server), ntp.ubuntu.com as fallback"
else
  warn "neither chrony nor systemd-timesyncd is installed: the gateway clock is not synchronised"
fi
log "Time sync:        $TIME_SYNC"
log "Zabbix:           $ZABBIX_STATE"

PUBLIC_IP=$(curl -4 -s --max-time 8 https://api.ipify.org || true)
[[ "$PUBLIC_IP" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || PUBLIC_IP=""

# ---- 10. Enrollment code ----------------------------------------------------
# EG1.<base64url JSON>.<first 8 hex of sha256(base64 part)>: one paste gives the portal the
# WireGuard key, site IP, LAN and the SSH host key it pins (no "trust on first use").
[[ -s /etc/ssh/ssh_host_ed25519_key.pub ]] || ssh-keygen -A >/dev/null
HOST_KEY=$(awk '{print $1" "$2}' /etc/ssh/ssh_host_ed25519_key.pub)
[[ "$HOST_KEY" =~ ^ssh-ed25519\ AAAAC3NzaC1lZDI1NTE5AAAAI[A-Za-z0-9+/]{43}$ ]] || die "unexpected SSH host key format in /etc/ssh/ssh_host_ed25519_key.pub"
[[ "$GW_PUBKEY" =~ ^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw480]=$ ]] || die "unexpected WireGuard public key format"
THIS_HOST=$(hostname)
[[ "$THIS_HOST" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || THIS_HOST=""
# every value is validated above, so plain printf builds valid JSON
PAYLOAD=$(printf '{"v":1,"t":%d,"k":"%s","ip":"%s","lan":"%s","h":"%s","hk":"%s","ver":"%s"}' \
  "$TENANT_ID" "$GW_PUBKEY" "$PUBLIC_IP" "$LAN_NET" "$THIS_HOST" "$HOST_KEY" "$VERSION")
B64=$(printf '%s' "$PAYLOAD" | base64 -w0 | tr '+/' '-_' | tr -d '=')
SUM=$(printf '%s' "$B64" | sha256sum | cut -c1-8)
ENROLL_CODE="EG1.${B64}.${SUM}"
HOST_FP=$(ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub | awk '{print $2}')

# ---- Summary ----------------------------------------------------------------
cat <<EOF

=====================================================================
 EasyGate gateway configured  v${VERSION}  (${THIS_HOST:-$(hostname)}, $(date '+%Y-%m-%d %H:%M'))
=====================================================================
 Gateway LAN:          $LAN_IF  $GW_IP  ($LAN_NET via $DEF_ROUTER)
 Tunnel:               $GW_TUN -> $SERVER_TUN  ($SERVER:$PORT)
 Approved subnets:     $APPROVED
 Site public IP:       ${PUBLIC_IP:-unknown - check with your router}
 SSH host key:         $HOST_FP
 Time sync:            $TIME_SYNC
 Zabbix:               $ZABBIX_STATE
 Syslog / traps:       $EVENTS_STATE
 Tunnel watchdog:      $( (( RESTART_AFTER > 0 )) && echo "restart after ${RESTART_AFTER}s without reply" || echo "no restarts"), retries ${RETRY_EVERY}s/${RETRY_THEN}s (x${RETRY_COUNT} each) then ${RETRY_LAST}s, UDP check every ${UDP_CHECK}s
 TCP fallback:         $( (( TCP_PORT > 0 )) && echo "TLS to $SERVER:$TCP_PORT when UDP is blocked (if the server allows it)" || echo "off")

 >>> Paste this ENROLLMENT CODE into the EasyGate portal <<<
     (customer page -> Setup instructions -> Paste the enrollment code)

EOF
printf '%s\n' "$ENROLL_CODE"
cat <<EOF

 The tunnel connects as soon as the portal accepts the code.
 Check with:   sudo wg show
 (Older portal? The gateway public key is: $GW_PUBKEY)
=====================================================================
EOF
