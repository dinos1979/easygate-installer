#!/usr/bin/env bash
# =============================================================================
# EasyGate - remove the gateway configuration (undoes easygate-gateway-setup.sh)
#
# Removes: the WireGuard tunnel, its keys and config, the tunnel watchdog, the local checks,
# the EasyGate firewall/NAT rules (restores the firewall that was there before),
# IP forwarding, the EasyGate SSH rules, and the 'easyadmin' management account.
# The hostname, the network settings and other users are not changed.
#
# Run it on the gateway console or over SSH from the LAN (not over the tunnel).
#
# Usage (as root):
#   sudo bash easygate-gateway-remove.sh [--yes] [--keep-user] [--keep-packages]
#     --yes            do not ask for confirmation
#     --keep-user      keep the easyadmin account (its SSH key and sudo rule are still removed)
#     --keep-packages  keep the wireguard-tools package installed
# =============================================================================
set -uo pipefail
VERSION="0.7.1"
# v0.7.1: wait for the dpkg lock (Ubuntu's automatic updates may hold it; Nissiblu, 2026-12-14)
APT_LOCK=(-o DPkg::Lock::Timeout=900)
ADMIN_USER="easyadmin"
ASSUME_YES=no; KEEP_USER=no; KEEP_PKGS=no

log()  { printf '\e[1;34m[easygate]\e[0m %s\n' "$*"; }
warn() { printf '\e[1;33m[warning]\e[0m %s\n' "$*" >&2; }
die()  { printf '\e[1;31m[error]\e[0m %s\n' "$*" >&2; exit 1; }
usage() { sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --yes)           ASSUME_YES=yes; shift ;;
    --keep-user)     KEEP_USER=yes; shift ;;
    --keep-packages) KEEP_PKGS=yes; shift ;;
    -h|--help)       usage ;;
    *)               die "unknown option: $1 (use --help)" ;;
  esac
done

[[ $EUID -eq 0 ]] || die "run as root (sudo bash $0 ...)"
log "easygate-gateway-remove v${VERSION}"

# ---- Safety checks ----------------------------------------------------------
# Over the tunnel the session would drop half-way, when wg0 goes down.
if [[ -n "${SSH_CONNECTION:-}" ]]; then
  CLIENT_IP="${SSH_CONNECTION%% *}"
  [[ "$CLIENT_IP" =~ ^100\.96\. ]] && die "you are connected over the EasyGate tunnel ($CLIENT_IP). Run this on the gateway console or over SSH from the LAN."
fi
# Deleting the account you are logged in with would leave you without sudo.
if [[ "$KEEP_USER" == no && "${SUDO_USER:-}" == "$ADMIN_USER" ]]; then
  die "you are logged in as $ADMIN_USER. Log in with the site's own admin account, or add --keep-user."
fi
# Make sure another account can still administer this machine after easyadmin is gone.
if [[ "$KEEP_USER" == no ]]; then
  OTHER_ADMINS=$(getent group sudo | cut -d: -f4 | tr ',' '\n' | grep -vx "$ADMIN_USER" | grep -v '^$' | paste -sd' ' -)
  [[ -n "$OTHER_ADMINS" ]] || die "no other account is in the 'sudo' group - removing $ADMIN_USER would leave no admin. Add one first, or use --keep-user."
fi

cat <<EOF

This removes the EasyGate configuration from $(hostname):
  - WireGuard tunnel wg0, its keys and /etc/wireguard (the gateway key is destroyed)
  - the tunnel watchdog (and its restart counter), the TCP 443 fallback client and the wg-quick boot settings
  - the local checks (easygate-localcheck, easygate-report.socket), their device list and the results kept on this gateway
  - the Zabbix proxy (v0.6.0): its settings, key, data and the zabbix-proxy-sqlite3 / zabbix-release packages (and fping, if the installer added it)
  - the gateway's own health (v0.7.0): the easygate-health timer and Zabbix agent 2 (the package only if the installer added it)
  - the syslog / trap collector (v0.7.0): easygate-events, its trap daemon, settings and the messages kept here; rsyslog back to its own settings (rsyslog / snmptrapd removed only if the installer added them)
  - the EasyGate firewall and NAT rules (the previous firewall is restored)
  - IP forwarding and the EasyGate SSH rules
  - the file services (TFTP, HTTP, SFTP / SCP), the 'files' account and the files in /srv/easygate-files
EOF
if [[ "$KEEP_USER" == no ]]; then echo "  - the $ADMIN_USER account and its home folder"
else echo "  - the SSH key and sudo rule of $ADMIN_USER (the account itself is kept)"; fi
[[ "$KEEP_PKGS" == no ]] && echo "  - the wireguard-tools and tftpd-hpa packages"
echo

if [[ "$ASSUME_YES" == no ]]; then
  [[ -r /dev/tty ]] || die "no terminal to confirm on - add --yes"
  read -r -p "Type REMOVE to continue: " ANSWER </dev/tty
  [[ "$ANSWER" == "REMOVE" ]] || die "cancelled - nothing was changed"
fi

FAILED=0
step() {  # step <description> <command...>: run, report, keep going on failure
  local desc="$1"; shift
  if "$@"; then log "$desc"; else warn "$desc - FAILED (continuing)"; FAILED=1; fi
}

# ---- 0a. Syslog and traps (installer v0.7.0): the collector and the trap daemon stopped, their settings and buffer
# removed, rsyslog back to its own settings; rsyslog / snmptrapd purged only when the installer added them. First, while
# /etc/easygate-gateway still says what was added. ----
remove_events() {
  systemctl disable --now easygate-snmptrapd.service easygate-events.service >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/easygate-snmptrapd.service /etc/systemd/system/easygate-events.service /usr/local/sbin/easygate-events
  if [[ -f /etc/rsyslog.d/30-easygate-events.conf ]]; then
    rm -f /etc/rsyslog.d/30-easygate-events.conf
    systemctl restart rsyslog >/dev/null 2>&1 || true
  fi
  rm -rf /var/log/easygate
  rm -f /etc/easygate-gateway/events.conf /etc/easygate-gateway/snmptrapd.conf
  systemctl unmask snmptrapd.service snmptrapd.socket >/dev/null 2>&1 || true
  systemctl daemon-reload
  export DEBIAN_FRONTEND=noninteractive
  local pkgs=() p
  for p in snmptrapd rsyslog; do
    [[ -e /etc/easygate-gateway/.added-$p ]] && dpkg -s "$p" >/dev/null 2>&1 && [[ "${KEEP_PKGS:-}" != yes ]] && pkgs+=("$p")
  done
  [[ ${#pkgs[@]} -gt 0 ]] && apt-get "${APT_LOCK[@]}" purge -y -q "${pkgs[@]}" >/dev/null
  rm -f /etc/easygate-gateway/.added-snmptrapd /etc/easygate-gateway/.added-rsyslog
  return 0
}
[[ -e /usr/local/sbin/easygate-events || -e /etc/systemd/system/easygate-snmptrapd.service ]] && step "Removed the syslog / trap collector, its settings and buffer" remove_events

# ---- 0. Local checks (installer v0.4.9): the loop and its device list, stopped first (its results are in
# /var/lib/easygate-gateway, removed with the watchdog below) ----
remove_localcheck() {
  systemctl disable --now easygate-report.socket >/dev/null 2>&1 || true      # v0.5.0: where the server reads the results
  systemctl disable --now easygate-localcheck.service >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/easygate-localcheck.service /usr/local/sbin/easygate-localcheck
  rm -f /etc/systemd/system/easygate-report.socket /etc/systemd/system/easygate-report@.service
  rm -rf /etc/easygate-gateway
  systemctl daemon-reload
}
[[ -e /usr/local/sbin/easygate-localcheck || -e /etc/systemd/system/easygate-report.socket || -d /etc/easygate-gateway ]] && step "Removed the local checks and their device list" remove_localcheck

# ---- 0b. Zabbix proxy (installer v0.6.0): stopped, its settings, PSK key and data removed, then its packages ----
remove_zabbix() {
  systemctl disable --now zabbix-proxy >/dev/null 2>&1 || true
  # v0.7.0: the gateway's own health (agent 2 and its values timer)
  systemctl disable --now easygate-health.timer zabbix-agent2 >/dev/null 2>&1 || true
  rm -f /usr/local/sbin/easygate-health /etc/systemd/system/easygate-health.service /etc/systemd/system/easygate-health.timer \
    /etc/zabbix/zabbix_agent2.d/easygate-health.conf /run/easygate/health
  rm -f /usr/local/sbin/easygate-zabbix /etc/zabbix/easygate-proxy.psk /etc/easygate-gateway/zabbix.conf
  rm -rf /etc/systemd/system/zabbix-proxy.service.d
  systemctl daemon-reload
  export DEBIAN_FRONTEND=noninteractive
  local pkgs=()
  for p in zabbix-proxy-sqlite3 zabbix-release; do dpkg -s "$p" >/dev/null 2>&1 && pkgs+=("$p"); done
  # v0.6.1: fping only when the installer added it (it was not there before)
  [[ -e /etc/zabbix/.easygate-fping ]] && dpkg -s fping >/dev/null 2>&1 && [[ "${KEEP_PKGS:-}" != yes ]] && pkgs+=(fping)
  # v0.7.0: agent 2 only when the installer added it
  [[ -e /etc/zabbix/.easygate-agent2 ]] && dpkg -s zabbix-agent2 >/dev/null 2>&1 && pkgs+=(zabbix-agent2)
  [[ ${#pkgs[@]} -gt 0 ]] && apt-get "${APT_LOCK[@]}" purge -y -q "${pkgs[@]}" >/dev/null
  rm -f /var/lib/zabbix/zabbix_proxy.db /etc/zabbix/.easygate-fping /etc/zabbix/.easygate-agent2
  return 0
}
[[ -e /usr/local/sbin/easygate-zabbix ]] || dpkg -s zabbix-proxy-sqlite3 >/dev/null 2>&1 && step "Removed the Zabbix proxy, its settings and key" remove_zabbix

# ---- 1. Tunnel watchdog (and the re-resolve timer of installers up to v0.2.4) ----
remove_watchdog() {
  systemctl disable --now easygate-watchdog.timer easygate-reresolve.timer >/dev/null 2>&1 || true
  systemctl stop easygate-watchdog.service easygate-reresolve.service easygate-tcp.service >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/easygate-watchdog.timer /etc/systemd/system/easygate-watchdog.service \
        /usr/local/sbin/easygate-watchdog \
        /etc/systemd/system/easygate-tcp.service /usr/local/sbin/easygate-tcp \
        /etc/systemd/system/easygate-reresolve.timer /etc/systemd/system/easygate-reresolve.service \
        /usr/local/sbin/easygate-reresolve
  rm -rf /var/lib/easygate-gateway
}
step "Removed the tunnel watchdog, its restart counter and the kept local-check results" remove_watchdog

# ---- 1b. File services (installer v0.3.0+): servers, account, jail, uploaded files ----
remove_files() {
  [[ -x /usr/local/sbin/easygate-files ]] && /usr/local/sbin/easygate-files stop >/dev/null 2>&1
  systemctl disable --now easygate-files-reset.service easygate-files-http.service tftpd-hpa >/dev/null 2>&1 || true
  if mountpoint -q /srv/easygate-sftp/files; then umount /srv/easygate-sftp/files || return 1; fi
  sed -i '\#^/srv/easygate-files /srv/easygate-sftp/files #d' /etc/fstab
  pkill -KILL -u files >/dev/null 2>&1 || true
  id files >/dev/null 2>&1 && { userdel files 2>/dev/null || true; }
  getent group files >/dev/null && { groupdel files 2>/dev/null || true; }
  rm -rf /srv/easygate-sftp /srv/easygate-files
  rm -f /etc/systemd/system/easygate-files-reset.service /etc/systemd/system/easygate-files-http.service \
        /usr/local/sbin/easygate-files /etc/easygate-files.tftp-map /etc/ssh/sshd_config.d/85-easygate-files.conf
  rm -rf /run/easygate-files
  systemctl daemon-reload
}
[[ -e /usr/local/sbin/easygate-files || -d /srv/easygate-files ]] && step "Removed the file services (TFTP, HTTP, SFTP / SCP) and their files" remove_files

# ---- 2. WireGuard tunnel ----------------------------------------------------
remove_tunnel() {
  systemctl disable --now wg-quick@wg0 >/dev/null 2>&1 || true
  if ip link show wg0 >/dev/null 2>&1; then ip link delete wg0 || return 1; fi
  rm -rf /etc/systemd/system/wg-quick@wg0.service.d
  rm -rf /etc/wireguard
  systemctl daemon-reload
  systemctl reset-failed wg-quick@wg0 easygate-watchdog.service easygate-reresolve.service >/dev/null 2>&1 || true
}
step "Stopped the tunnel and deleted /etc/wireguard (keys included)" remove_tunnel

# ---- 3. Firewall + NAT ------------------------------------------------------
restore_firewall() {
  nft delete table inet easygate >/dev/null 2>&1 || true
  nft delete table ip easygate_nat >/dev/null 2>&1 || true
  if [[ -f /etc/nftables.conf.pre-easygate ]]; then
    mv -f /etc/nftables.conf.pre-easygate /etc/nftables.conf
    log "Restored the firewall rules from before EasyGate"
  else
    # Ubuntu's default: an empty ruleset that allows everything
    # (plain redirection: the uutils "install" on Ubuntu 26.04 cannot always read /dev/stdin)
    cat > /etc/nftables.conf <<'EOF'
#!/usr/sbin/nft -f

flush ruleset

table inet filter {
	chain input {
		type filter hook input priority filter;
	}
	chain forward {
		type filter hook forward priority filter;
	}
	chain output {
		type filter hook output priority filter;
	}
}
EOF
    chmod 755 /etc/nftables.conf
    systemctl disable nftables >/dev/null 2>&1 || true
    log "No earlier firewall found - restored Ubuntu's default (empty) ruleset"
  fi
  nft -c -f /etc/nftables.conf && nft -f /etc/nftables.conf
}
step "Removed the EasyGate firewall and NAT rules" restore_firewall

# ---- 4. Kernel settings -----------------------------------------------------
remove_sysctl() {
  rm -f /etc/sysctl.d/90-easygate.conf /etc/easygate-gateway.version
  sysctl -q -w net.ipv4.ip_forward=0 >/dev/null
  sysctl --system >/dev/null
}
step "Turned off IP forwarding" remove_sysctl

# ---- 4b. Time source --------------------------------------------------------
remove_time() {
  if [[ -f /etc/chrony/conf.d/easygate.conf ]]; then
    rm -f /etc/chrony/conf.d/easygate.conf /etc/chrony/sources.d/easygate.sources
    systemctl restart chrony || true   # authselectmode back to Ubuntu's default
  elif [[ -f /etc/chrony/sources.d/easygate.sources ]]; then
    rm -f /etc/chrony/sources.d/easygate.sources
    chronyc reload sources >/dev/null 2>&1 || systemctl restart chrony
  fi
  if [[ -f /etc/systemd/timesyncd.conf.d/easygate.conf ]]; then
    rm -f /etc/systemd/timesyncd.conf.d/easygate.conf
    systemctl restart systemd-timesyncd || true
  fi
}
step "Removed the EasyGate time source (Ubuntu's time servers stay)" remove_time

# ---- 5. SSH rules -----------------------------------------------------------
remove_ssh_rules() {
  local f=/etc/ssh/sshd_config.d/80-easygate.conf
  [[ -f "$f" ]] || return 0
  mv "$f" /root/80-easygate.conf.removed
  if sshd -t; then systemctl restart ssh; rm -f /root/80-easygate.conf.removed
  else mv /root/80-easygate.conf.removed "$f"; return 1; fi
}
step "Removed the EasyGate SSH rules" remove_ssh_rules

# ---- 6. Management account --------------------------------------------------
remove_admin() {
  rm -f "/etc/sudoers.d/90-$ADMIN_USER"
  id "$ADMIN_USER" >/dev/null 2>&1 || return 0
  rm -f "/home/$ADMIN_USER/.ssh/authorized_keys"
  if [[ "$KEEP_USER" == yes ]]; then
    gpasswd -d "$ADMIN_USER" sudo >/dev/null 2>&1 || true
    return 0
  fi
  pkill -KILL -u "$ADMIN_USER" >/dev/null 2>&1 || true
  sleep 1
  userdel -r "$ADMIN_USER" 2>/dev/null || userdel "$ADMIN_USER"
}
if [[ "$KEEP_USER" == yes ]]; then
  step "Removed the SSH key and sudo rights of $ADMIN_USER (account kept)" remove_admin
else
  step "Deleted the $ADMIN_USER account" remove_admin
fi

# ---- 7. Packages ------------------------------------------------------------
remove_packages() {
  export DEBIAN_FRONTEND=noninteractive
  local pkgs=()
  for p in wireguard-tools wireguard tftpd-hpa; do dpkg -s "$p" >/dev/null 2>&1 && pkgs+=("$p"); done
  [[ ${#pkgs[@]} -eq 0 ]] && return 0
  apt-get "${APT_LOCK[@]}" purge -y -q "${pkgs[@]}" >/dev/null
}
[[ "$KEEP_PKGS" == no ]] && step "Removed the WireGuard package" remove_packages

logger -t easygate "gateway configuration removed by easygate-gateway-remove.sh v${VERSION}"

# ---- Summary ----------------------------------------------------------------
cat <<EOF

=====================================================================
 EasyGate configuration removed from $(hostname)  ($(date '+%Y-%m-%d %H:%M'))
=====================================================================
 Kept: hostname, network settings, other users, nftables and SSH.

 Tell the EasyGate server administrator, so the server side of this
 customer's tunnel (peer key and site IP) can be removed as well.
=====================================================================
EOF
[[ $FAILED -eq 0 ]] || { warn "some steps failed - see the warnings above"; exit 1; }
