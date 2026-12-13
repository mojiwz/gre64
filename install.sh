#!/usr/bin/env bash
set -Eeuo pipefail

VERSION="3.3.0"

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
SYSCTL_FORWARD6="/etc/sysctl.d/99-picaso-forwarding6.conf"
SYSCTL_BBR="/etc/sysctl.d/99-picaso-bbr.conf"
SYSCTL_NET="/etc/sysctl.d/99-picaso-network.conf"

C=$'\033[0;36m'
G=$'\033[0;32m'
Y=$'\033[1;33m'
R=$'\033[0;31m'
X=$'\033[0m'


# ============================================================
# BASIC
# ============================================================

log() {
    mkdir -p "$(dirname "$LOG")"
    printf '[%s] %s\n' "$(date '+%F %T')" "$*" >> "$LOG"
}
info() { printf '%b[INFO]%b %s\n' "$C" "$X" "$*"; }
ok()   { printf '%b[ OK ]%b %s\n' "$G" "$X" "$*"; }
warn() { printf '%b[WARN]%b %s\n' "$Y" "$X" "$*" >&2; }
err()  { printf '%b[ERROR]%b %s\n' "$R" "$X" "$*" >&2; }
die()  { err "$*"; exit 1; }
pause() { read -r -p "Press Enter to continue..." _ || true; }
clear_screen() { command -v clear >/dev/null 2>&1 && clear || true; }

trap 'rc=$?; err "Failed at line $LINENO: $BASH_COMMAND (exit $rc)"; exit $rc' ERR


# ============================================================
# ROOT / DEPENDENCIES
# ============================================================

require_root() { [[ "$EUID" -eq 0 ]] || die "Run this script as root."; }

install_missing() {
    local -a missing=()
    local cmd
    for cmd in ip iptables ip6tables systemctl awk sed grep ping ping6 sysctl; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            missing+=("$cmd")
        fi
    done
    if ((${#missing[@]} == 0)); then return 0; fi
    command -v apt-get >/dev/null 2>&1 ||
        die "Missing commands: ${missing[*]}. Install iproute2 iptables iputils-ping procps."
    info "Installing required packages: iproute2 iptables iputils-ping procps"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y iproute2 iptables iputils-ping procps
}

require_commands() {
    local cmd
    for cmd in ip iptables ip6tables systemctl awk sed grep ping ping6 sysctl; do
        command -v "$cmd" >/dev/null 2>&1 || die "Required command not found: $cmd"
    done
}


# ============================================================
# INITIALIZATION
# ============================================================

init() {
    mkdir -p "$BASE" "$TUNNELS" "$PORTS"
    touch "$LOG"
    chmod 700 "$BASE" "$TUNNELS" "$PORTS" 2>/dev/null || true
    if [[ ! -f "$STATE" ]]; then echo "1" > "$STATE"; fi
}


# ============================================================
# VALIDATION
# ============================================================

valid_ipv4() {
    local ip="$1"
    local IFS=.
    local a b c d
    read -r a b c d <<< "$ip" || return 1
    [[ "$a" =~ ^[0-9]+$ ]] || return 1
    [[ "$b" =~ ^[0-9]+$ ]] || return 1
    [[ "$c" =~ ^[0-9]+$ ]] || return 1
    [[ "$d" =~ ^[0-9]+$ ]] || return 1
    ((a <= 255)); ((b <= 255)); ((c <= 255)); ((d <= 255))
}

valid_ipv6() {
    local ip="$1"
    [[ "$ip" == *:* ]] || return 1
    [[ "$ip" =~ ^[0-9a-fA-F:]+$ ]] || return 1
    local colons="${ip//[^:]/}"
    (( ${#colons} >= 2 && ${#colons} <= 8 ))
    [[ "$ip" != *":::"* ]] || return 1
    return 0
}

valid_port() {
    local port="$1"
    [[ "$port" =~ ^[0-9]+$ ]] || return 1
    ((port >= 1 && port <= 65535))
}

valid_proto() { case "$1" in tcp|udp) return 0;; *) return 1;; esac; }

valid_id() {
    [[ "$1" =~ ^[1-9][0-9]*$ ]] || return 1
    ((10#$1 <= 100000))
}


# ============================================================
# NETWORK INFORMATION
# ============================================================

wan_iface() {
    ip route show default 2>/dev/null | awk 'NR==1 {print $5}'
}
wan_iface6() {
    ip -6 route show default 2>/dev/null | awk 'NR==1 {print $5}'
}

detect_public_ip() {
    local ip="" wan=""
    wan="$(wan_iface || true)"
    if [[ -n "$wan" ]]; then
        ip="$(ip -4 addr show dev "$wan" scope global 2>/dev/null |
              awk '/inet / { sub("/.*","",$2); print $2; exit }' || true)"
        if valid_ipv4 "$ip"; then echo "$ip"; return 0; fi
    fi
    ip="$(ip -4 route get 1.1.1.1 2>/dev/null |
          awk '{ for (i=1;i<=NF;i++) if ($i=="src"){print $(i+1);exit} }' || true)"
    if valid_ipv4 "$ip"; then echo "$ip"; return 0; fi
    return 1
}

detect_public_ip6() {
    local ip="" wan=""
    wan="$(wan_iface6 || true)"
    if [[ -n "$wan" ]]; then
        ip="$(ip -6 addr show dev "$wan" scope global 2>/dev/null |
              awk '/inet6 / { sub("/.*","",$2); print $2; exit }' || true)"
        if valid_ipv6 "$ip"; then echo "$ip"; return 0; fi
    fi
    ip="$(ip -6 route get 2606:4700:4700::1111 2>/dev/null |
          awk '{ for (i=1;i<=NF;i++) if ($i=="src"){print $(i+1);exit} }' || true)"
    if valid_ipv6 "$ip"; then echo "$ip"; return 0; fi
    return 1
}

local_ipv4_exists() {
    local ip="$1"
    ip -4 addr show | awk '{print $2}' | grep -Eq "^${ip}/[0-9]+$"
}

local_ipv6_exists() {
    local ip="$1"
    ip -6 addr show | awk '{print $2}' | grep -Fq "${ip}/"
}


# ============================================================
# ID MANAGEMENT
# ============================================================

next_id() {
    local id
    id="$(cat "$STATE" 2>/dev/null || echo 1)"
    [[ "$id" =~ ^[0-9]+$ ]] || id=1
    while [[ -e "$TUNNELS/${id}.conf" ]]; do ((id++)); done
    echo $((id + 1)) > "$STATE"
    echo "$id"
}

reserve_manual_id() {
    local id="$1" next
    valid_id "$id" || die "Invalid tunnel ID."
    [[ ! -e "$TUNNELS/${id}.conf" ]] || die "Tunnel ID $id already exists."
    next="$(cat "$STATE" 2>/dev/null || echo 1)"
    [[ "$next" =~ ^[0-9]+$ ]] || next=1
    if ((10#$id >= 10#$next)); then echo $((10#$id + 1)) > "$STATE"; fi
}


# ============================================================
# SUBNET ALLOCATION
# ============================================================

# IPv4 subnet (مثل قبل)
subnet_for_id() {
    local id="$1"
    local index=$((10#$id - 1))
    local second block
    second=$((index / 64))
    block=$((index % 64))
    ((second <= 255)) || die "Tunnel ID is too large."
    echo "10.250.${second}.$((block * 4))/30"
}

ip_plus() {
    local subnet="$1" offset="$2"
    awk -F'[./]' -v o="$offset" '{ print $1 "." $2 "." $3 "." ($4 + o) }' <<< "$subnet"
}

# === IPv6 SUPPORT: سابنت IPv6 داخل تانل ===
# هر تانل یک /127 می‌گیرد: fd00:250:X:Y::0/127
# index = id-1 ; X = index / 256 ; Y = index % 256
subnet_for_id_v6() {
    local id="$1"
    local index=$((10#$id - 1))
    local x y
    x=$((index / 256))
    y=$((index % 256))
    ((x <= 65535)) || die "Tunnel ID is too large for IPv6 subnet allocation."
    printf 'fd00:250:%x:%x::/127\n' "$x" "$y"
}

# === IPv6 SUPPORT: محاسبه آدرس داخل /127 با offset 0 یا 1 ===
# ورودی: "fd00:250:x:y::/127" و offset ("0" یا "1")
# خروجی: "fd00:250:x:y::N"
ip_plus_v6() {
    local subnet="$1"
    local offset="$2"
    local base="${subnet%/127}"
    base="${base%::}"     # حذف "::" انتهایی
    # اگر base خالی شد (مثل "::/127")، ولی اینجا همیشه 4 گروه داریم
    printf '%s::%s\n' "$base" "$offset"
}


# ============================================================
# CONFIG
# ============================================================

# فیلدهای جدید:
#   IP_VERSION     : v4 | v6   (نسخه public endpoint تانل)
#   TUN_IP_VERSION : v4 | v6   (نسخه آدرس‌های داخل تانل)
save_cfg() {
    local id="$1"
    local role="$2"
    local ip_version="$3"
    local tun_ip_version="$4"
    local local_public="$5"
    local remote_public="$6"
    local iface="$7"
    local local_tun="$8"
    local remote_tun="$9"
    local subnet="${10}"
    local mtu="${11}"

    cat > "$TUNNELS/${id}.conf" <<EOF
ID=$id
ROLE=$role
IP_VERSION=$ip_version
TUN_IP_VERSION=$tun_ip_version
LOCAL_PUBLIC=$local_public
REMOTE_PUBLIC=$remote_public
INTERFACE=$iface
LOCAL_TUNNEL=$local_tun
REMOTE_TUNNEL=$remote_tun
SUBNET=$subnet
MTU=$mtu
ENABLED=1
EOF
}

load_cfg() {
    local id="$1"
    local file="$TUNNELS/${id}.conf"
    [[ -f "$file" ]] || return 1
    unset ID ROLE IP_VERSION TUN_IP_VERSION LOCAL_PUBLIC REMOTE_PUBLIC INTERFACE \
          LOCAL_TUNNEL REMOTE_TUNNEL SUBNET MTU ENABLED
    # shellcheck disable=SC1090
    source "$file"
    IP_VERSION="${IP_VERSION:-v4}"
    TUN_IP_VERSION="${TUN_IP_VERSION:-v4}"
}

iface_exists() { ip link show "$1" >/dev/null 2>&1; }


# ============================================================
# IPTABLES HELPERS
# ============================================================

delete_rule() { while iptables "$@" 2>/dev/null; do :; done; }
delete_rule6() { while ip6tables "$@" 2>/dev/null; do :; done; }


# ============================================================
# GRE FIREWALL
# ============================================================

gre_fw_add() {
    local ip_version="$1"
    local remote_public="$2"
    local iface="$3"

    if [[ "$ip_version" == "v6" ]]; then
        if ! ip6tables -C INPUT -p 47 -s "$remote_public" \
              -m comment --comment "PICASO GRE6 $iface" -j ACCEPT 2>/dev/null
        then
            ip6tables -I INPUT 1 -p 47 -s "$remote_public" \
                -m comment --comment "PICASO GRE6 $iface" -j ACCEPT
        fi
        if ! ip6tables -C INPUT -i "$iface" \
              -m comment --comment "PICASO TUNNEL $iface" -j ACCEPT 2>/dev/null
        then
            ip6tables -I INPUT 1 -i "$iface" \
                -m comment --comment "PICASO TUNNEL $iface" -j ACCEPT
        fi
    else
        if ! iptables -C INPUT -p 47 -s "$remote_public" \
              -m comment --comment "PICASO GRE $iface" -j ACCEPT 2>/dev/null
        then
            iptables -I INPUT 1 -p 47 -s "$remote_public" \
                -m comment --comment "PICASO GRE $iface" -j ACCEPT
        fi
        if ! iptables -C INPUT -i "$iface" \
              -m comment --comment "PICASO TUNNEL $iface" -j ACCEPT 2>/dev/null
        then
            iptables -I INPUT 1 -i "$iface" \
                -m comment --comment "PICASO TUNNEL $iface" -j ACCEPT
        fi
    fi
}

gre_fw_del() {
    local ip_version="$1"
    local remote_public="$2"
    local iface="$3"

    if [[ "$ip_version" == "v6" ]]; then
        delete_rule6 -D INPUT -p 47 -s "$remote_public" \
            -m comment --comment "PICASO GRE6 $iface" -j ACCEPT
        delete_rule6 -D INPUT -i "$iface" \
            -m comment --comment "PICASO TUNNEL $iface" -j ACCEPT
    else
        delete_rule -D INPUT -p 47 -s "$remote_public" \
            -m comment --comment "PICASO GRE $iface" -j ACCEPT
        delete_rule -D INPUT -i "$iface" \
            -m comment --comment "PICASO TUNNEL $iface" -j ACCEPT
    fi
}


# ============================================================
# GRE CREATION
# ============================================================

create_gre() {
    local id="$1"
    load_cfg "$id" || die "Tunnel $id not found."

    info "Configuring ${INTERFACE} (public=${IP_VERSION}, tun=${TUN_IP_VERSION})..."

    if iface_exists "$INTERFACE"; then
        local details
        details="$(ip -d link show "$INTERFACE" 2>/dev/null || true)"
        if ! grep -qF "remote ${REMOTE_PUBLIC}" <<< "$details" ||
           ! grep -qF "local ${LOCAL_PUBLIC}" <<< "$details"
        then
            warn "${INTERFACE} exists with different endpoints."
            warn "Recreating ${INTERFACE}."
            ip tunnel del "$INTERFACE" 2>/dev/null || true
        fi
    fi

    if ! iface_exists "$INTERFACE"; then
        if [[ "$IP_VERSION" == "v6" ]]; then
            ip -6 tunnel add "$INTERFACE" \
                mode ip6gre \
                local "$LOCAL_PUBLIC" \
                remote "$REMOTE_PUBLIC" \
                ttl 255
        else
            ip tunnel add "$INTERFACE" \
                mode gre \
                local "$LOCAL_PUBLIC" \
                remote "$REMOTE_PUBLIC" \
                ttl 255
        fi
    fi

    ip link set "$INTERFACE" mtu "$MTU"
    ip link set "$INTERFACE" up

    # === IPv6 SUPPORT: آدرس‌دهی داخل تانل بر اساس TUN_IP_VERSION ===
    if [[ "$TUN_IP_VERSION" == "v6" ]]; then
        # داخل تانل IPv6: /127
        if ! ip -6 addr show dev "$INTERFACE" | grep -qF "inet6 ${LOCAL_TUNNEL}/"; then
            ip -6 addr add "${LOCAL_TUNNEL}/127" dev "$INTERFACE"
        fi
    else
        if ! ip addr show dev "$INTERFACE" | grep -qF "inet ${LOCAL_TUNNEL}/"; then
            ip addr add "${LOCAL_TUNNEL}/30" dev "$INTERFACE"
        fi
    fi

    gre_fw_add "$IP_VERSION" "$REMOTE_PUBLIC" "$INTERFACE"

    ok "Tunnel $id: ${INTERFACE} configured (public=${IP_VERSION}, tun=${TUN_IP_VERSION})."
    log "Tunnel $id GRE(public=${IP_VERSION}, tun=${TUN_IP_VERSION}) configured: ${LOCAL_PUBLIC} -> ${REMOTE_PUBLIC}"
}

delete_iface() {
    local iface="$1"
    if iface_exists "$iface"; then
        ip link set "$iface" down 2>/dev/null || true
        ip tunnel del "$iface" 2>/dev/null || true
    fi
}


# ============================================================
# IPV4 / IPV6 FORWARDING
# ============================================================

enable_forwarding() {
    sysctl -w net.ipv4.ip_forward=1 >/dev/null
    printf '%s\n' 'net.ipv4.ip_forward=1' > "$SYSCTL_FORWARD"
}

enable_forwarding6() {
    sysctl -w net.ipv6.conf.all.forwarding=1 >/dev/null
    printf '%s\n' 'net.ipv6.conf.all.forwarding=1' > "$SYSCTL_FORWARD6"
}


# ============================================================
# PORT RULE STORAGE
# ============================================================

rule_exists() {
    local id="$1" proto="$2" public_port="$3" destination_port="$4"
    grep -Fxq "${proto}|${public_port}|${destination_port}" \
        "$PORTS/${id}.rules" 2>/dev/null
}

port_conflict() {
    local id="$1" proto="$2" public_port="$3"
    local file a b c
    for file in "$PORTS"/*.rules; do
        [[ -f "$file" ]] || continue
        [[ "$file" == "$PORTS/${id}.rules" ]] && continue
        while IFS='|' read -r a b c; do
            if [[ "$a" == "$proto" && "$b" == "$public_port" ]]; then
                return 0
            fi
        done < "$file"
    done
    return 1
}


# ============================================================
# PORT RULE REMOVAL
# ============================================================

# === IPv6 SUPPORT: انتخاب ابزار (iptables یا ip6tables) و فرمت آدرس مقصد ===
_flush_port_rules_v4() {
    local id="$1" wan="$2" file="$3"
    local proto public_port destination_port
    while IFS='|' read -r proto public_port destination_port; do
        [[ -n "$proto" ]] || continue
        [[ "$proto" == \#* ]] && continue

        delete_rule -t nat -D PREROUTING -i "$wan" -p "$proto" \
            -d "$LOCAL_PUBLIC" --dport "$public_port" \
            -m comment --comment "PICASO PF $id" -j DNAT \
            --to-destination "${REMOTE_TUNNEL}:${destination_port}"

        delete_rule -D FORWARD -i "$wan" -o "$INTERFACE" -p "$proto" \
            -d "$REMOTE_TUNNEL" --dport "$destination_port" \
            -m conntrack --ctstate NEW,ESTABLISHED,RELATED \
            -m comment --comment "PICASO PF $id" -j ACCEPT

        delete_rule -D FORWARD -i "$INTERFACE" -o "$wan" -s "$REMOTE_TUNNEL" \
            -m conntrack --ctstate ESTABLISHED,RELATED \
            -m comment --comment "PICASO PF $id" -j ACCEPT

        delete_rule -t nat -D POSTROUTING -o "$INTERFACE" -p "$proto" \
            -d "$REMOTE_TUNNEL" --dport "$destination_port" \
            -m comment --comment "PICASO PF $id" -j MASQUERADE
    done < "$file"
}

# در حالت v6 داخل تانل، از ip6tables استفاده می‌کنیم و مقصد با براکت
_flush_port_rules_v6() {
    local id="$1" wan="$2" file="$3"
    local proto public_port destination_port
    while IFS='|' read -r proto public_port destination_port; do
        [[ -n "$proto" ]] || continue
        [[ "$proto" == \#* ]] && continue

        # ورودی از public (v6) روی wan، DNAT به IPv6 داخل تانل
        delete_rule6 -t nat -D PREROUTING -i "$wan" -p "$proto" \
            -d "$LOCAL_PUBLIC" --dport "$public_port" \
            -m comment --comment "PICASO PF $id" -j DNAT \
            --to-destination "[${REMOTE_TUNNEL}]:${destination_port}"

        delete_rule6 -D FORWARD -i "$wan" -o "$INTERFACE" -p "$proto" \
            -d "$REMOTE_TUNNEL" --dport "$destination_port" \
            -m conntrack --ctstate NEW,ESTABLISHED,RELATED \
            -m comment --comment "PICASO PF $id" -j ACCEPT

        delete_rule6 -D FORWARD -i "$INTERFACE" -o "$wan" -s "$REMOTE_TUNNEL" \
            -m conntrack --ctstate ESTABLISHED,RELATED \
            -m comment --comment "PICASO PF $id" -j ACCEPT

        delete_rule6 -t nat -D POSTROUTING -o "$INTERFACE" -p "$proto" \
            -d "$REMOTE_TUNNEL" --dport "$destination_port" \
            -m comment --comment "PICASO PF $id" -j MASQUERADE
    done < "$file"
}

flush_port_rules() {
    local id="$1"
    load_cfg "$id" || return 0
    local file="$PORTS/${id}.rules"
    local wan
    [[ -f "$file" ]] || return 0
    wan="$(wan_iface || true)"
    [[ -n "$wan" ]] || return 0

    if [[ "$TUN_IP_VERSION" == "v6" ]]; then
        _flush_port_rules_v6 "$id" "$wan" "$file"
    else
        _flush_port_rules_v4 "$id" "$wan" "$file"
    fi
}


# ============================================================
# PORT RULE APPLICATION
# ============================================================

_apply_ports_v4() {
    local id="$1" wan="$2" file="$3"
    local proto public_port destination_port

    while IFS='|' read -r proto public_port destination_port; do
        [[ -n "$proto" ]] || continue
        [[ "$proto" == \#* ]] && continue

        if ! iptables -t nat -C PREROUTING -i "$wan" -p "$proto" \
            -d "$LOCAL_PUBLIC" --dport "$public_port" \
            -m comment --comment "PICASO PF $id" -j DNAT \
            --to-destination "${REMOTE_TUNNEL}:${destination_port}" 2>/dev/null
        then
            iptables -t nat -A PREROUTING -i "$wan" -p "$proto" \
                -d "$LOCAL_PUBLIC" --dport "$public_port" \
                -m comment --comment "PICASO PF $id" -j DNAT \
                --to-destination "${REMOTE_TUNNEL}:${destination_port}"
        fi

        if ! iptables -C FORWARD -i "$wan" -o "$INTERFACE" -p "$proto" \
            -d "$REMOTE_TUNNEL" --dport "$destination_port" \
            -m conntrack --ctstate NEW,ESTABLISHED,RELATED \
            -m comment --comment "PICASO PF $id" -j ACCEPT 2>/dev/null
        then
            iptables -A FORWARD -i "$wan" -o "$INTERFACE" -p "$proto" \
                -d "$REMOTE_TUNNEL" --dport "$destination_port" \
                -m conntrack --ctstate NEW,ESTABLISHED,RELATED \
                -m comment --comment "PICASO PF $id" -j ACCEPT
        fi

        if ! iptables -C FORWARD -i "$INTERFACE" -o "$wan" -s "$REMOTE_TUNNEL" \
            -m conntrack --ctstate ESTABLISHED,RELATED \
            -m comment --comment "PICASO PF $id" -j ACCEPT 2>/dev/null
        then
            iptables -A FORWARD -i "$INTERFACE" -o "$wan" -s "$REMOTE_TUNNEL" \
                -m conntrack --ctstate ESTABLISHED,RELATED \
                -m comment --comment "PICASO PF $id" -j ACCEPT
        fi

        if ! iptables -t nat -C POSTROUTING -o "$INTERFACE" -p "$proto" \
            -d "$REMOTE_TUNNEL" --dport "$destination_port" \
            -m comment --comment "PICASO PF $id" -j MASQUERADE 2>/dev/null
        then
            iptables -t nat -A POSTROUTING -o "$INTERFACE" -p "$proto" \
                -d "$REMOTE_TUNNEL" --dport "$destination_port" \
                -m comment --comment "PICASO PF $id" -j MASQUERADE
        fi

        log "Port forwarding: tunnel=$id ${proto} ${public_port}->[v4]${destination_port}"
    done < "$file"
}

_apply_ports_v6() {
    local id="$1" wan="$2" file="$3"
    local proto public_port destination_port

    while IFS='|' read -r proto public_port destination_port; do
        [[ -n "$proto" ]] || continue
        [[ "$proto" == \#* ]] && continue

        if ! ip6tables -t nat -C PREROUTING -i "$wan" -p "$proto" \
            -d "$LOCAL_PUBLIC" --dport "$public_port" \
            -m comment --comment "PICASO PF $id" -j DNAT \
            --to-destination "[${REMOTE_TUNNEL}]:${destination_port}" 2>/dev/null
        then
            ip6tables -t nat -A PREROUTING -i "$wan" -p "$proto" \
                -d "$LOCAL_PUBLIC" --dport "$public_port" \
                -m comment --comment "PICASO PF $id" -j DNAT \
                --to-destination "[${REMOTE_TUNNEL}]:${destination_port}"
        fi

        if ! ip6tables -C FORWARD -i "$wan" -o "$INTERFACE" -p "$proto" \
            -d "$REMOTE_TUNNEL" --dport "$destination_port" \
            -m conntrack --ctstate NEW,ESTABLISHED,RELATED \
            -m comment --comment "PICASO PF $id" -j ACCEPT 2>/dev/null
        then
            ip6tables -A FORWARD -i "$wan" -o "$INTERFACE" -p "$proto" \
                -d "$REMOTE_TUNNEL" --dport "$destination_port" \
                -m conntrack --ctstate NEW,ESTABLISHED,RELATED \
                -m comment --comment "PICASO PF $id" -j ACCEPT
        fi

        if ! ip6tables -C FORWARD -i "$INTERFACE" -o "$wan" -s "$REMOTE_TUNNEL" \
            -m conntrack --ctstate ESTABLISHED,RELATED \
            -m comment --comment "PICASO PF $id" -j ACCEPT 2>/dev/null
        then
            ip6tables -A FORWARD -i "$INTERFACE" -o "$wan" -s "$REMOTE_TUNNEL" \
                -m conntrack --ctstate ESTABLISHED,RELATED \
                -m comment --comment "PICASO PF $id" -j ACCEPT
        fi

        if ! ip6tables -t nat -C POSTROUTING -o "$INTERFACE" -p "$proto" \
            -d "$REMOTE_TUNNEL" --dport "$destination_port" \
            -m comment --comment "PICASO PF $id" -j MASQUERADE 2>/dev/null
        then
            ip6tables -t nat -A POSTROUTING -o "$INTERFACE" -p "$proto" \
                -d "$REMOTE_TUNNEL" --dport "$destination_port" \
                -m comment --comment "PICASO PF $id" -j MASQUERADE
        fi

        log "Port forwarding: tunnel=$id ${proto} ${public_port}->[v6]${destination_port}"
    done < "$file"
}

apply_ports() {
    local id="$1"
    load_cfg "$id" || return 0
    [[ "$ROLE" == "IRAN" ]] || return 0

    local file="$PORTS/${id}.rules"
    local wan
    [[ -f "$file" ]] || return 0
    wan="$(wan_iface || true)"
    [[ -n "$wan" ]] || die "Could not detect WAN interface."

    enable_forwarding

    if [[ "$TUN_IP_VERSION" == "v6" ]]; then
        enable_forwarding6
        _apply_ports_v6 "$id" "$wan" "$file"
    else
        _apply_ports_v4 "$id" "$wan" "$file"
    fi
}


# ============================================================
# ADD / REMOVE PORT
# ============================================================

add_port() {
    local id="$1" proto="$2" public_port="$3" destination_port="$4"

    load_cfg "$id" || die "Tunnel not found."
    [[ "$ROLE" == "IRAN" ]] || die "Port forwarding is configured on the IRAN server."
    valid_proto "$proto" || die "Invalid protocol."
    valid_port "$public_port" || die "Invalid public port."
    valid_port "$destination_port" || die "Invalid destination port."

    if rule_exists "$id" "$proto" "$public_port" "$destination_port"; then
        warn "This forwarding rule already exists."; return
    fi
    if port_conflict "$id" "$proto" "$public_port"; then
        die "Public port ${public_port}/${proto} is already used by another PICASO tunnel."
    fi

    printf '%s|%s|%s\n' "$proto" "$public_port" "$destination_port" \
        >> "$PORTS/${id}.rules"

    apply_ports "$id"
    log "Port forwarding added: tunnel=$id ${proto} ${public_port}->${destination_port}"
    ok "Forwarding added."
}

remove_port() {
    local id="$1" proto="$2" public_port="$3" destination_port="$4"
    [[ -f "$PORTS/${id}.rules" ]] || return 0
    sed -i "/^${proto}|${public_port}|${destination_port}$/d" "$PORTS/${id}.rules"
    flush_port_rules "$id"
    apply_ports "$id"
    log "Port forwarding removed: tunnel=$id ${proto} ${public_port}->${destination_port}"
    ok "Forwarding removed."
}


# ============================================================
# TUNNEL CONTROL
# ============================================================

start_tunnel() {
    local id="$1"
    load_cfg "$id" || die "Tunnel not found."
    sed -i 's/^ENABLED=.*/ENABLED=1/' "$TUNNELS/${id}.conf"
    create_gre "$id"
    if [[ "$ROLE" == "IRAN" ]]; then apply_ports "$id"; fi
    log "Tunnel $id started."
    ok "Tunnel $id started."
}

stop_tunnel() {
    local id="$1"
    load_cfg "$id" || die "Tunnel not found."
    flush_port_rules "$id"
    gre_fw_del "$IP_VERSION" "$REMOTE_PUBLIC" "$INTERFACE"
    delete_iface "$INTERFACE"
    sed -i 's/^ENABLED=.*/ENABLED=0/' "$TUNNELS/${id}.conf"
    log "Tunnel $id stopped."
    ok "Tunnel $id stopped."
}

restart_tunnel() { stop_tunnel "$1"; sleep 1; start_tunnel "$1"; }

delete_tunnel() {
    local id="$1" confirm
    load_cfg "$id" || die "Tunnel not found."
    echo
    warn "This permanently deletes tunnel $id."
    echo
    read -r -p "Type DELETE to continue: " confirm
    [[ "$confirm" == "DELETE" ]] || { warn "Cancelled."; return; }

    flush_port_rules "$id"
    gre_fw_del "$IP_VERSION" "$REMOTE_PUBLIC" "$INTERFACE"
    delete_iface "$INTERFACE"
    rm -f "$TUNNELS/${id}.conf" "$PORTS/${id}.rules"
    log "Tunnel $id deleted."
    ok "Tunnel $id deleted."
}


# ============================================================
# STATUS
# ============================================================

status_tunnel() {
    local id="$1"
    load_cfg "$id" || return 1

    if ! iface_exists "$INTERFACE"; then
        if [[ "${ENABLED:-0}" == "1" ]]; then echo "MISSING"; else echo "STOPPED"; fi
        return
    fi

    # === IPv6 SUPPORT: ping6 برای داخل تانل IPv6 ===
    local ping_ok=0
    if [[ "$TUN_IP_VERSION" == "v6" ]]; then
        if ping6 -I "$INTERFACE" -c 1 -W 1 "$REMOTE_TUNNEL" >/dev/null 2>&1; then
            ping_ok=1
        fi
    else
        if ping -I "$INTERFACE" -c 1 -W 1 "$REMOTE_TUNNEL" >/dev/null 2>&1; then
            ping_ok=1
        fi
    fi

    if [[ "$ping_ok" == "1" ]]; then echo "UP"; else echo "DEGRADED"; fi
}


# ============================================================
# LIST
# ============================================================

list_tunnels() {
    local file
    printf '\n'
    printf '%-4s %-10s %-8s %-4s %-4s %-22s %-22s %s\n' \
        "ID" "STATUS" "ROLE" "PUB" "TUN" "LOCAL_PUBLIC" "REMOTE_PUBLIC" "INTERFACE"

    for file in "$TUNNELS"/*.conf; do
        [[ -f "$file" ]] || continue
        unset ID ROLE IP_VERSION TUN_IP_VERSION LOCAL_PUBLIC REMOTE_PUBLIC INTERFACE \
              LOCAL_TUNNEL REMOTE_TUNNEL SUBNET MTU ENABLED
        # shellcheck disable=SC1090
        source "$file"
        IP_VERSION="${IP_VERSION:-v4}"
        TUN_IP_VERSION="${TUN_IP_VERSION:-v4}"

        printf '%-4s %-10s %-8s %-4s %-4s %-22s %-22s %s\n' \
            "$ID" "$(status_tunnel "$ID")" "$ROLE" \
            "$IP_VERSION" "$TUN_IP_VERSION" \
            "$LOCAL_PUBLIC" "$REMOTE_PUBLIC" "$INTERFACE"
    done
    echo
}


# ============================================================
# TEST
# ============================================================

test_tunnel() {
    local id="$1"
    load_cfg "$id" || die "Tunnel not found."

    echo
    echo "========================================"
    echo " PICASO Tunnel Test - $id"
    echo " public=${IP_VERSION}  tun=${TUN_IP_VERSION}"
    echo "========================================"
    echo

    echo "Interface:"
    ip -d link show "$INTERFACE" || return 0

    echo
    echo "Addresses:"
    ip addr show "$INTERFACE"

    if [[ "$TUN_IP_VERSION" == "v6" ]]; then
        echo
        echo "Route to remote tunnel IPv6:"
        ip -6 route get "$REMOTE_TUNNEL" || true

        echo
        echo "Ping6:"
        ping6 -I "$INTERFACE" -c 3 -W 2 "$REMOTE_TUNNEL" || true
    else
        echo
        echo "Route:"
        ip route get "$REMOTE_TUNNEL" || true

        echo
        echo "Ping:"
        ping -I "$INTERFACE" -c 3 -W 2 "$REMOTE_TUNNEL" || true
    fi

    echo
    echo "Traffic:"
    ip -s link show "$INTERFACE"

    echo
    if [[ "$IP_VERSION" == "v6" ]]; then
        echo "GRE6 capture:"
        echo "tcpdump -ni any 'ip6 proto 47'"
    else
        echo "GRE capture:"
        echo "tcpdump -ni any 'ip proto 47'"
    fi
}


# ============================================================
# DETAILS
# ============================================================

details() {
    local id="$1"
    load_cfg "$id" || die "Tunnel not found."

    echo
    echo "========================================"
    echo " Tunnel $ID"
    echo "========================================"
    echo "Role               : $ROLE"
    echo "Public endpoint    : $IP_VERSION"
    echo "Tunnel inner IP    : $TUN_IP_VERSION"
    echo "Interface          : $INTERFACE"
    echo "Local public       : $LOCAL_PUBLIC"
    echo "Remote public      : $REMOTE_PUBLIC"
    echo "Local GRE IP       : $LOCAL_TUNNEL"
    echo "Remote GRE IP      : $REMOTE_TUNNEL"
    echo "Subnet             : $SUBNET"
    echo "MTU                : $MTU"
    echo "Enabled            : $ENABLED"
    echo
    echo "Port forwarding:"
    if [[ -s "$PORTS/${id}.rules" ]]; then cat "$PORTS/${id}.rules"; else echo "None"; fi
    echo
}

show_traffic() {
    local id="$1"
    load_cfg "$id" || die "Tunnel not found."
    ip -s link show "$INTERFACE" || true
}


# ============================================================
# REPAIR
# ============================================================

repair() {
    local file
    for file in "$TUNNELS"/*.conf; do
        [[ -f "$file" ]] || continue
        unset ID ROLE IP_VERSION TUN_IP_VERSION LOCAL_PUBLIC REMOTE_PUBLIC INTERFACE \
              LOCAL_TUNNEL REMOTE_TUNNEL SUBNET MTU ENABLED
        # shellcheck disable=SC1090
        source "$file"
        IP_VERSION="${IP_VERSION:-v4}"
        TUN_IP_VERSION="${TUN_IP_VERSION:-v4}"
        [[ "${ENABLED:-0}" == "1" ]] || continue

        info "Repairing tunnel $ID (public=${IP_VERSION}, tun=${TUN_IP_VERSION})..."
        create_gre "$ID"
        if [[ "$ROLE" == "IRAN" ]]; then
            flush_port_rules "$ID"
            apply_ports "$ID"
        fi
    done
    ok "Repair completed."
    log "Repair completed."
}

restore_all() { init; repair; }


# ============================================================
# PORT FORWARD MENU
# ============================================================

port_menu() {
    local id="$1"
    load_cfg "$id" || die "Tunnel not found."

    if [[ "$ROLE" != "IRAN" ]]; then
        warn "Port forwarding must be configured on the IRAN server."
        pause
        return
    fi

    local choice proto public_port destination_port
    while true; do
        clear_screen
        echo "========================================"
        echo " PICASO Port Forwarding"
        echo " Tunnel: $id  (public=${IP_VERSION}, tun=${TUN_IP_VERSION})"
        echo "========================================"
        echo
        echo "Foreign tunnel IP: $REMOTE_TUNNEL"
        echo
        echo "1) Add forwarding"
        echo "2) Remove forwarding"
        echo "3) List forwarding"
        echo "4) Re-apply rules"
        echo "0) Back"
        echo
        read -r -p "Select: " choice

        case "$choice" in
            1)
                read -r -p "Protocol (tcp/udp): " proto
                read -r -p "Iran public port: " public_port
                read -r -p "Foreign destination port: " destination_port
                add_port "$id" "$proto" "$public_port" "$destination_port"
                pause ;;
            2)
                read -r -p "Protocol (tcp/udp): " proto
                read -r -p "Iran public port: " public_port
                read -r -p "Foreign destination port: " destination_port
                remove_port "$id" "$proto" "$public_port" "$destination_port"
                pause ;;
            3)
                echo
                if [[ -s "$PORTS/${id}.rules" ]]; then cat "$PORTS/${id}.rules"; else echo "No forwarding rules."; fi
                pause ;;
            4)
                flush_port_rules "$id"; apply_ports "$id"
                ok "Rules re-applied."
                pause ;;
            0) return ;;
            *) warn "Invalid option." ;;
        esac
    done
}


# ============================================================
# MANAGE TUNNEL
# ============================================================

manage() {
    local id="$1" choice
    while true; do
        clear_screen
        details "$id"
        echo
        echo "1) Start"
        echo "2) Stop"
        echo "3) Restart"
        echo "4) Test"
        echo "5) Traffic"
        echo "6) Port Forwarding"
        echo "7) Delete"
        echo "0) Back"
        echo
        read -r -p "Select: " choice

        case "$choice" in
            1) start_tunnel "$id"; pause ;;
            2) stop_tunnel "$id"; pause ;;
            3) restart_tunnel "$id"; pause ;;
            4) test_tunnel "$id"; pause ;;
            5) show_traffic "$id"; pause ;;
            6) port_menu "$id" ;;
            7) delete_tunnel "$id"; pause; return ;;
            0) return ;;
            *) warn "Invalid option." ;;
        esac
    done
}


# ============================================================
# ADD NEW TUNNEL
# ============================================================

add_tunnel() {
    local role_choice role
    local ipver_choice ip_version
    local tun_choice tun_ip_version
    local detected local_public
    local remote_public
    local id iface subnet local_tun remote_tun
    local mtu=1476
    local file confirm

    clear_screen
    echo "========================================"
    echo " PICASO - Add New Connection"
    echo "========================================"
    echo
    echo "1) IRAN"
    echo "2) FOREIGN"
    echo
    read -r -p "Server role: " role_choice

    case "$role_choice" in
        1) role="IRAN" ;;
        2) role="FOREIGN" ;;
        *) die "Invalid role." ;;
    esac

    # انتخاب نسخه IP برای public endpoint
    echo
    echo "Public endpoint IP version:"
    echo "1) IPv4 (GRE)"
    echo "2) IPv6 (GRE6)"
    echo
    read -r -p "Select [1]: " ipver_choice
    ipver_choice="${ipver_choice:-1}"
    case "$ipver_choice" in
        1) ip_version="v4" ;;
        2) ip_version="v6" ;;
        *) die "Invalid IP version." ;;
    esac

    # === IPv6 SUPPORT: انتخاب نسخه IP داخل تانل ===
    if [[ "$ip_version" == "v6" ]]; then
        echo
        echo "Tunnel inner (GRE) IP version:"
        echo "1) IPv4 (10.250.x.x/30) - recommended for Xray/service on IPv4"
        echo "2) IPv6 (fd00:250:x:y::/127) - full IPv6 stack"
        echo
        read -r -p "Select [2]: " tun_choice
        tun_choice="${tun_choice:-2}"
        case "$tun_choice" in
            1) tun_ip_version="v4" ;;
            2) tun_ip_version="v6" ;;
            *) die "Invalid tunnel IP version." ;;
        esac
    else
        # در حالت public=v4، داخل تانل هم v4 (ساده‌تر و سازگار با قبل)
        tun_ip_version="v4"
    fi

    echo
    if [[ "$ip_version" == "v6" ]]; then
        detected="$(detect_public_ip6 || true)"
        if [[ -n "$detected" ]]; then
            echo "Detected local IPv6: $detected"
        else
            warn "Could not automatically detect local IPv6."
        fi
        read -r -p "Local public IPv6 [${detected}]: " local_public
        local_public="${local_public:-$detected}"
        valid_ipv6 "$local_public" || die "Invalid local public IPv6."
        local_ipv6_exists "$local_public" ||
            die "Local public IPv6 $local_public is not assigned to this server."

        read -r -p "Remote server public IPv6: " remote_public
        valid_ipv6 "$remote_public" || die "Invalid remote public IPv6."
    else
        detected="$(detect_public_ip || true)"
        if [[ -n "$detected" ]]; then
            echo "Detected local IPv4: $detected"
        else
            warn "Could not automatically detect local IPv4."
        fi
        read -r -p "Local public IPv4 [${detected}]: " local_public
        local_public="${local_public:-$detected}"
        valid_ipv4 "$local_public" || die "Invalid local public IPv4."
        local_ipv4_exists "$local_public" ||
            die "Local public IPv4 $local_public is not assigned to this server."

        read -r -p "Remote server public IPv4: " remote_public
        valid_ipv4 "$remote_public" || die "Invalid remote public IPv4."
    fi

    [[ "$local_public" != "$remote_public" ]] ||
        die "Local and remote public IP cannot be identical."

    if [[ "$role" == "FOREIGN" ]]; then
        echo
        echo "Enter the SAME Tunnel ID that was created on Iran."
        read -r -p "Iran tunnel ID: " id
        reserve_manual_id "$id"
    else
        id="$(next_id)"
    fi

    for file in "$TUNNELS"/*.conf; do
        [[ -f "$file" ]] || continue
        unset ID ROLE IP_VERSION TUN_IP_VERSION LOCAL_PUBLIC REMOTE_PUBLIC INTERFACE \
              LOCAL_TUNNEL REMOTE_TUNNEL SUBNET MTU ENABLED
        # shellcheck disable=SC1090
        source "$file"
        IP_VERSION="${IP_VERSION:-v4}"
        TUN_IP_VERSION="${TUN_IP_VERSION:-v4}"

        if [[ "$LOCAL_PUBLIC" == "$local_public" &&
              "$REMOTE_PUBLIC" == "$remote_public" &&
              "$IP_VERSION" == "$ip_version" ]]
        then
            die "This exact tunnel already exists."
        fi

        if [[ "$REMOTE_PUBLIC" == "$remote_public" &&
              "$IP_VERSION" == "$ip_version" ]]
        then
            die "Remote public IP $remote_public is already used by tunnel $ID."
        fi
    done

    iface="picaso-gre${id}"

    if [[ "$tun_ip_version" == "v6" ]]; then
        # === IPv6 SUPPORT: سابنت IPv6 داخل تانل ===
        subnet="$(subnet_for_id_v6 "$id")"
        if [[ "$role" == "IRAN" ]]; then
            local_tun="$(ip_plus_v6 "$subnet" 2)"
            remote_tun="$(ip_plus_v6 "$subnet" 1)"
        else
            local_tun="$(ip_plus_v6 "$subnet" 1)"
            remote_tun="$(ip_plus_v6 "$subnet" 2)"
        fi
    else
        subnet="$(subnet_for_id "$id")"
        if [[ "$role" == "IRAN" ]]; then
            local_tun="$(ip_plus "$subnet" 2)"
            remote_tun="$(ip_plus "$subnet" 1)"
        else
            local_tun="$(ip_plus "$subnet" 1)"
            remote_tun="$(ip_plus "$subnet" 2)"
        fi
    fi

    echo
    echo "----------------------------------------"
    echo "Tunnel ID       : $id"
    echo "Role            : $role"
    echo "Public endpoint : $ip_version"
    echo "Tunnel inner IP : $tun_ip_version"
    echo "Interface       : $iface"
    echo "Local public    : $local_public"
    echo "Remote public   : $remote_public"
    echo "GRE subnet      : $subnet"
    echo "Local GRE IP    : $local_tun"
    echo "Remote GRE IP   : $remote_tun"
    echo "MTU             : $mtu"
    echo "----------------------------------------"
    echo
    read -r -p "Create this tunnel? [y/N]: " confirm
    [[ "$confirm" =~ ^[Yy]$ ]] || { warn "Cancelled."; return; }

    save_cfg "$id" "$role" "$ip_version" "$tun_ip_version" \
        "$local_public" "$remote_public" \
        "$iface" "$local_tun" "$remote_tun" "$subnet" "$mtu"

    : > "$PORTS/${id}.rules"

    create_gre "$id"

    if [[ "$role" == "IRAN" ]]; then
        enable_forwarding
        [[ "$tun_ip_version" == "v6" ]] && enable_forwarding6
    fi

    ok "Tunnel $id created successfully."
    echo
    echo "GRE:"
    echo "  Local  : $local_tun"
    echo "  Remote : $remote_tun"
    echo
    echo "For port forwarding configure it on IRAN."
    echo
    log "Tunnel $id created (public=${ip_version}, tun=${tun_ip_version})."
}


# ============================================================
# OPTIMIZATION
# ============================================================

apply_bbr() {
    if ! grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
        warn "BBR is not available in the current kernel."; return 1
    fi
    cat > "$SYSCTL_BBR" <<EOF
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
EOF
    sysctl --system >/dev/null
    ok "BBR configuration applied."
}

apply_network_optimization() {
    cat > "$SYSCTL_NET" <<EOF
net.ipv4.tcp_syncookies=1
net.ipv4.tcp_fin_timeout=15
net.ipv4.tcp_keepalive_time=600
net.ipv4.tcp_keepalive_intvl=60
net.ipv4.tcp_keepalive_probes=5
net.ipv4.tcp_mtu_probing=1
net.core.somaxconn=4096
net.core.netdev_max_backlog=16384
net.ipv4.tcp_max_syn_backlog=8192
net.ipv4.ip_local_port_range=1024 65535
EOF
    sysctl --system >/dev/null
    ok "Network optimization applied."
}

optimization_menu() {
    local choice
    while true; do
        clear_screen
        echo "========================================"
        echo " PICASO - Server Optimization"
        echo "========================================"
        echo
        echo "1) Enable BBR"
        echo "2) Optimize TCP / Network"
        echo "3) Enable IPv4 Forwarding"
        echo "4) Enable IPv6 Forwarding"
        echo "5) Apply All"
        echo "6) Show Current Settings"
        echo "0) Back"
        echo
        read -r -p "Select: " choice

        case "$choice" in
            1) apply_bbr || true; pause ;;
            2) apply_network_optimization; pause ;;
            3) enable_forwarding; ok "IPv4 forwarding enabled."; pause ;;
            4) enable_forwarding6; ok "IPv6 forwarding enabled."; pause ;;
            5) apply_bbr || true; apply_network_optimization; enable_forwarding; enable_forwarding6
               ok "All recommended settings applied."; pause ;;
            6) echo; sysctl net.ipv4.ip_forward; sysctl net.ipv6.conf.all.forwarding
               sysctl net.ipv4.tcp_congestion_control; sysctl net.core.default_qdisc
               echo; cat /proc/sys/net/ipv4/tcp_available_congestion_control; pause ;;
            0) return ;;
            *) warn "Invalid option." ;;
        esac
    done
}


# ============================================================
# SYSTEMD SCRIPTS
# ============================================================

write_services() {
    cat > "$RESTORE" <<'EOF'
#!/usr/bin/env bash
set -u
sleep 2
if [[ -x /usr/local/bin/picaso ]]; then
    /usr/local/bin/picaso --restore
fi
EOF
    chmod 755 "$RESTORE"

    cat > "$MONITOR" <<'EOF'
#!/usr/bin/env bash
set -u
BASE="/etc/picaso"
TUNNELS="$BASE/tunnels"
LOG="/var/log/picaso.log"
declare -A LAST_STATE

while true; do
    for file in "$TUNNELS"/*.conf; do
        [[ -f "$file" ]] || continue
        unset ID ROLE IP_VERSION TUN_IP_VERSION INTERFACE REMOTE_TUNNEL ENABLED
        # shellcheck disable=SC1090
        source "$file"
        IP_VERSION="${IP_VERSION:-v4}"
        TUN_IP_VERSION="${TUN_IP_VERSION:-v4}"
        [[ "${ENABLED:-0}" == "1" ]] || continue

        state="MISSING"
        if ip link show "$INTERFACE" >/dev/null 2>&1; then
            if [[ "$TUN_IP_VERSION" == "v6" ]]; then
                if ping6 -I "$INTERFACE" -c 1 -W 1 "$REMOTE_TUNNEL" >/dev/null 2>&1; then
                    state="UP"
                else
                    state="DEGRADED"
                fi
            else
                if ping -I "$INTERFACE" -c 1 -W 1 "$REMOTE_TUNNEL" >/dev/null 2>&1; then
                    state="UP"
                else
                    state="DEGRADED"
                fi
            fi
        fi
        previous="${LAST_STATE[$ID]:-UNKNOWN}"
        if [[ "$state" != "$previous" ]]; then
            printf '[%s] Tunnel %s (public=%s,tun=%s) state: %s -> %s\n' \
                "$(date '+%F %T')" "$ID" "$IP_VERSION" "$TUN_IP_VERSION" \
                "$previous" "$state" >> "$LOG"
            LAST_STATE[$ID]="$state"
        fi
    done
    sleep 30
done
EOF
    chmod 755 "$MONITOR"

    cat > "/etc/systemd/system/$RESTORE_UNIT" <<EOF
[Unit]
Description=PICASO GRE Restore
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=$RESTORE

[Install]
WantedBy=multi-user.target
EOF

    cat > "/etc/systemd/system/$MONITOR_UNIT" <<EOF
[Unit]
Description=PICASO GRE Monitor
Wants=network-online.target $RESTORE_UNIT
After=network-online.target $RESTORE_UNIT

[Service]
Type=simple
ExecStart=$MONITOR
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable "$RESTORE_UNIT" "$MONITOR_UNIT" >/dev/null
    systemctl restart "$MONITOR_UNIT" >/dev/null 2>&1 || true
}


# ============================================================
# UNINSTALL
# ============================================================

uninstall() {
    local confirm file
    clear_screen
    echo "========================================"
    echo " PICASO COMPLETE UNINSTALL"
    echo "========================================"
    echo
    echo "PICASO will remove:"
    echo " - PICASO GRE / GRE6 interfaces"
    echo " - PICASO port-forward rules"
    echo " - PICASO GRE firewall rules"
    echo " - PICASO systemd services"
    echo " - PICASO configuration / logs / command"
    echo
    read -r -p "Type DELETE to continue: " confirm
    [[ "$confirm" == "DELETE" ]] || { warn "Cancelled."; return; }

    systemctl disable --now "$MONITOR_UNIT" "$RESTORE_UNIT" >/dev/null 2>&1 || true

    for file in "$TUNNELS"/*.conf; do
        [[ -f "$file" ]] || continue
        unset ID ROLE IP_VERSION TUN_IP_VERSION LOCAL_PUBLIC REMOTE_PUBLIC INTERFACE \
              LOCAL_TUNNEL REMOTE_TUNNEL SUBNET MTU ENABLED
        # shellcheck disable=SC1090
        source "$file"
        IP_VERSION="${IP_VERSION:-v4}"
        TUN_IP_VERSION="${TUN_IP_VERSION:-v4}"
        flush_port_rules "$ID" || true
        gre_fw_del "$IP_VERSION" "$REMOTE_PUBLIC" "$INTERFACE" || true
        delete_iface "$INTERFACE" || true
    done

    rm -f \
        "/etc/systemd/system/$RESTORE_UNIT" \
        "/etc/systemd/system/$MONITOR_UNIT" \
        "$RESTORE" "$MONITOR" "$BIN" \
        "$SYSCTL_FORWARD" "$SYSCTL_FORWARD6" \
        "$SYSCTL_BBR" "$SYSCTL_NET"

    systemctl daemon-reload
    rm -rf "$BASE"
    rm -f "$LOG"
    ok "PICASO completely removed."
    exit 0
}


# ============================================================
# MAIN
# ============================================================

main() {
    local choice id
    require_root
    install_missing
    require_commands
    init

    if [[ "${1:-}" == "--restore" ]]; then
        restore_all
        exit 0
    fi

    if [[ "$0" != "$BIN" ]]; then
        if cp "$0" "$BIN" 2>/dev/null; then
            chmod 755 "$BIN"
        else
            warn "Could not copy installer to $BIN."
            warn "Current interactive session will continue."
        fi
    fi

    write_services

    while true; do
        clear_screen
        echo -e "${C}"
        echo "=============================================="
        echo "                 PICASO"
        echo "          Multi GRE Tunnel Manager"
        echo "                 v${VERSION}"
        echo "=============================================="
        echo -e "${X}"

        list_tunnels

        echo "----------------------------------------------"
        echo "1) Add New Connection"
        echo "2) Manage A Connection"
        echo "3) Check All Connections"
        echo "4) Repair / Synchronize"
        echo "5) Server Optimization"
        echo "6) Logs"
        echo "7) Complete Uninstall"
        echo "0) Exit"
        echo "----------------------------------------------"
        echo
        read -r -p "Select: " choice

        case "$choice" in
            1) add_tunnel; pause ;;
            2)
                read -r -p "Tunnel ID: " id
                if valid_id "$id" && [[ -f "$TUNNELS/${id}.conf" ]]; then
                    manage "$id"
                else
                    warn "Tunnel $id not found."; pause
                fi ;;
            3) clear_screen; list_tunnels; pause ;;
            4) clear_screen; repair; pause ;;
            5) optimization_menu ;;
            6)
                clear_screen
                echo "========================================"
                echo " PICASO Logs"
                echo "========================================"
                echo
                if [[ -f "$LOG" ]]; then tail -n 100 "$LOG"; else echo "No logs."; fi
                pause ;;
            7) uninstall ;;
            0) clear_screen; echo "PICASO exited."; exit 0 ;;
            *) warn "Invalid option."; sleep 1 ;;
        esac
    done
}

main "$@"
