#!/usr/bin/env bash
# PICASO 4.0.0 - Dual-stack GRE tunnel manager
# Supports IPv4 GRE (outer IPv4) and IPv6 GRE (outer IPv6).
# Every tunnel carries both an IPv4 /30 and an IPv6 /64 inner network.
# Port forwarding supports IPv4 and IPv6 destinations independently.

set -Eeuo pipefail

VERSION="4.0.0"

BASE="/etc/picaso"
TUNNELS="$BASE/tunnels"
PORTS="$BASE/ports"
STATE="$BASE/next_id"
LOG="/var/log/picaso.log"

BIN="/usr/local/bin/picaso"
RESTORE="/usr/local/sbin/picaso-restore"
MONITOR="/usr/local/sbin/picaso-monitor"
RESTORE_UNIT="picaso-restore.service"
MONITOR_UNIT="picaso-monitor.service"

SYSCTL_FORWARD="/etc/sysctl.d/99-picaso-forwarding.conf"
SYSCTL_BBR="/etc/sysctl.d/99-picaso-bbr.conf"
SYSCTL_NET="/etc/sysctl.d/99-picaso-network.conf"

C=$'\033[0;36m'; G=$'\033[0;32m'; Y=$'\033[1;33m'; R=$'\033[0;31m'; X=$'\033[0m'

log(){ mkdir -p "$(dirname "$LOG")"; printf '[%s] %s\n' "$(date '+%F %T')" "$*" >>"$LOG"; }
info(){ printf '%b[INFO]%b %s\n' "$C" "$X" "$*"; }
ok(){ printf '%b[ OK ]%b %s\n' "$G" "$X" "$*"; }
warn(){ printf '%b[WARN]%b %s\n' "$Y" "$X" "$*" >&2; }
err(){ printf '%b[ERROR]%b %s\n' "$R" "$X" "$*" >&2; }
die(){ err "$*"; exit 1; }
pause(){ read -r -p "Press Enter to continue..." _ || true; }
clear_screen(){ command -v clear >/dev/null 2>&1 && clear || true; }

trap 'rc=$?; err "Failed at line $LINENO: $BASH_COMMAND (exit $rc)"; exit "$rc"' ERR

require_root(){ [[ "$EUID" -eq 0 ]] || die "Run this script as root."; }

install_missing(){
    local -a missing=()
    local cmd
    for cmd in ip iptables ip6tables systemctl awk sed grep ping ping6 sysctl; do
        command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
    done
    ((${#missing[@]} == 0)) && return 0
    command -v apt-get >/dev/null 2>&1 || die "Missing commands: ${missing[*]}. Install iproute2 iptables iptables-persistent iputils-ping procps."
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y iproute2 iptables iptables-persistent iputils-ping procps
}
require_commands(){
    local c
    for c in ip iptables ip6tables systemctl awk sed grep ping sysctl; do
        command -v "$c" >/dev/null 2>&1 || die "Required command not found: $c"
    done
}
init(){
    mkdir -p "$BASE" "$TUNNELS" "$PORTS"
    touch "$LOG"
    chmod 700 "$BASE" "$TUNNELS" "$PORTS" 2>/dev/null || true
    [[ -f "$STATE" ]] || echo 1 >"$STATE"
}

valid_ipv4(){
    local ip="$1" IFS=. a b c d
    read -r a b c d <<<"$ip" || return 1
    [[ "$a" =~ ^[0-9]{1,3}$ && "$b" =~ ^[0-9]{1,3}$ && "$c" =~ ^[0-9]{1,3}$ && "$d" =~ ^[0-9]{1,3}$ ]] || return 1
    ((10#$a <= 255 && 10#$b <= 255 && 10#$c <= 255 && 10#$d <= 255))
}
valid_ipv6(){
    [[ "$1" == *:* && "$1" =~ ^[0-9A-Fa-f:]+$ ]] || return 1
    # Let iproute2 perform full IPv6 syntax validation without requiring a route.
    ip -6 route get "$1" >/dev/null 2>&1 || ip -6 addr show >/dev/null 2>&1
}
valid_ip(){
    case "$1" in
        4) valid_ipv4 "$2" ;;
        6) valid_ipv6 "$2" ;;
        *) return 1 ;;
    esac
}
valid_port(){ [[ "$1" =~ ^[0-9]+$ ]] && ((10#$1 >= 1 && 10#$1 <= 65535)); }
valid_proto(){ [[ "$1" == tcp || "$1" == udp ]]; }
valid_id(){ [[ "$1" =~ ^[1-9][0-9]*$ ]] && ((10#$1 <= 100000)); }

wan_iface(){ ip route show default 2>/dev/null | awk 'NR==1{print $5}'; }
wan_iface6(){ ip -6 route show default 2>/dev/null | awk 'NR==1{print $5}'; }
detect_public4(){
    local w a
    w="$(wan_iface || true)"
    if [[ -n "$w" ]]; then
        a="$(ip -4 addr show dev "$w" scope global 2>/dev/null | awk '/inet /{sub("/.*","",$2);print $2;exit}')"
        valid_ipv4 "$a" && { echo "$a"; return 0; }
