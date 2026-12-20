#!/bin/sh
# Single-device egress masquerade / normalization for campus OpenWrt routers.
# Managed alongside net_login (installed by install.sh, toggled by net_switch.sh,
# and completely removed by `net_masquerade.sh off` or `install.sh uninstall`).
#
# What it normalizes (all kernel-native, zero third-party kmods, 100% reversible):
#   1. Fixed IPv4 TTL on campus WAN egress (`mangle POSTROUTING` -> `net_login_masq`)
#   2. LAN UDP/123 NTP redirect to the router's own NTP daemon (`nat PREROUTING` -> `net_login_masq_nat`)
#      — only enabled when the router itself is listening on UDP/123
#   3. Disable `net.ipv4.tcp_timestamps` via `/etc/sysctl.d/99-net_login-masq.conf`
#      (original value backed up and restored on `off` / `uninstall`)
#   4. Persist across `fw3 reload` via UCI `firewall.net_login_masq` -> `/etc/firewall.net_login_masq`
#
# Deliberately NOT touched (shown read-only in `status`):
#   - WAN MAC clone, DHCP hostname, IPv6 toggle, OpenClash chains, LTE (`eth2`) egress
#
# usage (as root): net_masquerade.sh on|off|apply|status|help
set -u
PATH="${PATH:-/usr/bin:/bin}:/usr/sbin:/sbin"
export PATH

DEST=$(cd "$(dirname "$0")" && pwd)
CONF="$DEST/config.json"

FW_WRAPPER=${MASQ_FW_WRAPPER:-/etc/firewall.net_login_masq}
SYSCTL_CONF=${MASQ_SYSCTL_CONF:-/etc/sysctl.d/99-net_login-masq.conf}
ORIG_STATE=${MASQ_ORIG_STATE:-$DEST/.masq_orig}
PROC_UDP=${MASQ_PROC_UDP:-/proc/net/udp}
PROC_UDP6=${MASQ_PROC_UDP6:-/proc/net/udp6}
MANGLE_CHAIN=net_login_masq
NAT_CHAIN=net_login_masq_nat

cfg_get() {
    [ -f "$CONF" ] || return 0
    sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"*\([^\",}]*\)\"*.*/\1/p" "$CONF" | head -n 1
}

info() { printf '[net_masq] %s\n' "$@"; }
warn() { printf '[net_masq][WARN] %s\n' "$@"; }
die()  { printf '[net_masq][ERROR] %s\n' "$@"; exit 1; }

need_root() {
    [ "${NET_MASQ_TEST:-0}" = 1 ] && return 0
    [ "$(id -u)" -eq 0 ] || die "need root, run as root"
}

MASQUERADE_ENABLE=$(cfg_get MASQUERADE_ENABLE); [ -z "$MASQUERADE_ENABLE" ] && MASQUERADE_ENABLE=1
MASQ_TTL=$(cfg_get MASQ_TTL);                   [ -z "$MASQ_TTL" ] && MASQ_TTL=64
MASQ_NTP_REDIRECT=$(cfg_get MASQ_NTP_REDIRECT); [ -z "$MASQ_NTP_REDIRECT" ] && MASQ_NTP_REDIRECT=1
MASQ_DISABLE_TCP_TS=$(cfg_get MASQ_DISABLE_TCP_TS); [ -z "$MASQ_DISABLE_TCP_TS" ] && MASQ_DISABLE_TCP_TS=1

# Validate TTL strictly (1..255)
case "$MASQ_TTL" in
    ''|*[!0-9]*)
        warn "invalid MASQ_TTL='$MASQ_TTL', falling back to 64"
        MASQ_TTL=64 ;;
    *)
        if [ "$MASQ_TTL" -lt 1 ] || [ "$MASQ_TTL" -gt 255 ]; then
            warn "out-of-range MASQ_TTL='$MASQ_TTL', falling back to 64"
            MASQ_TTL=64
        fi ;;
esac

detect_wan_dev() {
    if [ -n "${WANDEV:-}" ]; then
        printf '%s' "$WANDEV"
        return 0
    fi
    d=
    if command -v uci >/dev/null 2>&1; then
        d=$(uci -q get network.wan.device 2>/dev/null)
        [ -z "$d" ] && d=$(uci -q get network.wan.ifname 2>/dev/null)
        proto=$(uci -q get network.wan.proto 2>/dev/null)
        [ "$proto" = "pppoe" ] && d="pppoe-wan"
    fi
    [ -z "$d" ] && d=eth0
    printf '%s' "$d"
}

detect_lan_dev() {
    if [ -n "${LANDEV:-}" ]; then
        printf '%s' "$LANDEV"
        return 0
    fi
    d=
    if command -v uci >/dev/null 2>&1; then
        d=$(uci -q get network.lan.device 2>/dev/null)
        [ -z "$d" ] && d=$(uci -q get network.lan.ifname 2>/dev/null)
    fi
    [ -z "$d" ] && d=br-lan
    printf '%s' "$d"
}

detect_lan_ip() {
    if [ -n "${LAN_IP:-}" ]; then
        printf '%s' "$LAN_IP"
        return 0
    fi
    ip_val=
    if command -v uci >/dev/null 2>&1; then
        ip_val=$(uci -q get network.lan.ipaddr 2>/dev/null)
    fi
    if [ -z "$ip_val" ] && command -v ip >/dev/null 2>&1; then
        lan_d=$(detect_lan_dev)
        ip_val=$(ip -4 addr show dev "$lan_d" 2>/dev/null | sed -n 's/.*inet \([0-9.]*\)\/.*/\1/p' | head -n 1)
    fi
    printf '%s' "$ip_val"
}

ntp_listening() {
    # Check both IPv4 (/proc/net/udp) and dual-stack IPv6 (/proc/net/udp6),
    # excluding loopback-only listeners (127.0.0.1:123 / [::1]:123).
    if [ -r "$PROC_UDP" ] && awk '$2 ~ /:007B$/ && $2 != "0100007F:007B" {found=1; exit} END {exit !found}' "$PROC_UDP" 2>/dev/null; then
        return 0
    fi
    if [ -r "$PROC_UDP6" ] && awk '$2 ~ /:007B$/ && $2 != "00000000000000000000000001000000:007B" {found=1; exit} END {exit !found}' "$PROC_UDP6" 2>/dev/null; then
        return 0
    fi
    return 1
}

clear_mangle_chain() {
    command -v iptables >/dev/null 2>&1 || return 0
    while iptables -w 2 -t mangle -D POSTROUTING -j "$MANGLE_CHAIN" 2>/dev/null; do :; done
    iptables -w 2 -t mangle -F "$MANGLE_CHAIN" 2>/dev/null || true
    iptables -w 2 -t mangle -X "$MANGLE_CHAIN" 2>/dev/null || true
}

clear_nat_chain() {
    command -v iptables >/dev/null 2>&1 || return 0
    while iptables -w 2 -t nat -D PREROUTING -j "$NAT_CHAIN" 2>/dev/null; do :; done
    iptables -w 2 -t nat -F "$NAT_CHAIN" 2>/dev/null || true
    iptables -w 2 -t nat -X "$NAT_CHAIN" 2>/dev/null || true
}

apply_fw() {
    if ! command -v iptables >/dev/null 2>&1; then
        warn "iptables not found, skipping firewall masquerade rules"
        return 0
    fi
    wdev=$(detect_wan_dev)
    ldev=$(detect_lan_dev)
    lip=$(detect_lan_ip)

    # 1) Fixed IPv4 TTL on campus WAN egress (leaves eth2/tailscale0/br-lan untouched)
    command -v modprobe >/dev/null 2>&1 && modprobe xt_HL >/dev/null 2>&1 || true
    iptables -w 2 -t mangle -N "$MANGLE_CHAIN" 2>/dev/null || true
    iptables -w 2 -t mangle -F "$MANGLE_CHAIN" 2>/dev/null || true
    if iptables -w 2 -t mangle -A "$MANGLE_CHAIN" -o "$wdev" -j TTL --ttl-set "$MASQ_TTL" 2>/dev/null; then
        if ! iptables -w 2 -t mangle -C POSTROUTING -j "$MANGLE_CHAIN" 2>/dev/null; then
            iptables -w 2 -t mangle -A POSTROUTING -j "$MANGLE_CHAIN"
        fi
    else
        warn "xt_HL / TTL target unavailable on this kernel, skipping WAN TTL normalization"
        clear_mangle_chain
    fi

    # 2) LAN NTP (UDP/123) redirect to router's local NTP server (only when listening)
    #    - Skip OpenClash TPROXY-marked packets (0x162) so mangle TPROXY & nat REDIRECT never collide.
    #    - Insert at top of nat PREROUTING (-I 1) so OpenClash's chain stays last (no watchdog reload).
    if [ "$MASQ_NTP_REDIRECT" = 1 ] && ntp_listening; then
        iptables -w 2 -t nat -N "$NAT_CHAIN" 2>/dev/null || true
        iptables -w 2 -t nat -F "$NAT_CHAIN" 2>/dev/null || true
        _nat_ok=0
        if [ -n "$lip" ]; then
            iptables -w 2 -t nat -A "$NAT_CHAIN" -i "$ldev" -p udp --dport 123 ! -d "$lip" \
                -m mark ! --mark 0x162 -j REDIRECT --to-ports 123 2>/dev/null && _nat_ok=1
        else
            iptables -w 2 -t nat -A "$NAT_CHAIN" -i "$ldev" -p udp --dport 123 \
                -m addrtype ! --dst-type LOCAL -m mark ! --mark 0x162 -j REDIRECT --to-ports 123 2>/dev/null && _nat_ok=1
        fi
        if [ "$_nat_ok" = 1 ]; then
            if ! iptables -w 2 -t nat -C PREROUTING -j "$NAT_CHAIN" 2>/dev/null; then
                iptables -w 2 -t nat -I PREROUTING 1 -j "$NAT_CHAIN"
            fi
        else
            warn "failed to install LAN NTP redirect rule, skipping"
            clear_nat_chain
        fi
    else
        clear_nat_chain
    fi
}

install_fw_hook() {
    command -v uci >/dev/null 2>&1 || return 0
    mkdir -p "$(dirname "$FW_WRAPPER")" 2>/dev/null || true
    cat > "$FW_WRAPPER" <<EOF
#!/bin/sh
# Managed by net_login (net_masquerade.sh) — removed automatically on off/uninstall.
if [ -x "$DEST/net_masquerade.sh" ]; then
    "$DEST/net_masquerade.sh" apply
fi
EOF
    chmod 755 "$FW_WRAPPER"

    uci -q delete firewall.net_login_masq >/dev/null 2>&1 || true
    uci set firewall.net_login_masq=include
    uci set firewall.net_login_masq.type='script'
    uci set firewall.net_login_masq.path="$FW_WRAPPER"
    uci set firewall.net_login_masq.reload='1'
    uci commit firewall
}

remove_fw_hook() {
    rm -f "$FW_WRAPPER"
    if command -v uci >/dev/null 2>&1; then
        if uci -q get firewall.net_login_masq >/dev/null 2>&1; then
            uci -q delete firewall.net_login_masq
            uci commit firewall
        fi
    fi
}

apply_sysctl() {
    if [ "$MASQ_DISABLE_TCP_TS" != 1 ]; then
        restore_sysctl
        return 0
    fi
    command -v sysctl >/dev/null 2>&1 || return 0
    if [ ! -f "$ORIG_STATE" ]; then
        orig=$(sysctl -n net.ipv4.tcp_timestamps 2>/dev/null)
        case "$orig" in 0|1) ;; *) orig=1 ;; esac
        printf 'ORIG_TCP_TS=%s\n' "$orig" > "$ORIG_STATE"
    fi
    mkdir -p "$(dirname "$SYSCTL_CONF")" 2>/dev/null || true
    cat > "$SYSCTL_CONF" <<'EOF'
# Managed by net_login (net_masquerade.sh) — removed automatically on off/uninstall.
net.ipv4.tcp_timestamps = 0
EOF
    chmod 644 "$SYSCTL_CONF"
    sysctl -w net.ipv4.tcp_timestamps=0 >/dev/null 2>&1 || true
}

restore_sysctl() {
    rm -f "$SYSCTL_CONF"
    if command -v sysctl >/dev/null 2>&1; then
        orig=1
        if [ -f "$ORIG_STATE" ]; then
            # shellcheck disable=SC1090
            . "$ORIG_STATE" 2>/dev/null || true
            orig=${ORIG_TCP_TS:-1}
        fi
        case "$orig" in 0|1) ;; *) orig=1 ;; esac
        sysctl -w "net.ipv4.tcp_timestamps=$orig" >/dev/null 2>&1 || true
    fi
    rm -f "$ORIG_STATE"
}

do_on() {
    need_root
    if [ "$MASQUERADE_ENABLE" = 0 ]; then
        info "MASQUERADE_ENABLE=0 in config.json; ensuring rules are cleared"
        do_off
        return 0
    fi
    apply_sysctl
    install_fw_hook
    apply_fw
    wdev=$(detect_wan_dev)
    info "enabled: WAN($wdev) TTL=$MASQ_TTL, NTP_redirect=$MASQ_NTP_REDIRECT, disable_tcp_ts=$MASQ_DISABLE_TCP_TS"
}

do_off() {
    need_root
    clear_mangle_chain
    clear_nat_chain
    remove_fw_hook
    restore_sysctl
    info "disabled and cleaned: chains, fw3 include hook, and sysctl.d entry removed"
}

do_apply() {
    need_root
    if [ "$MASQUERADE_ENABLE" = 0 ]; then
        clear_mangle_chain
        clear_nat_chain
        return 0
    fi
    apply_fw
}

do_status() {
    wdev=$(detect_wan_dev)
    ttl_on=no; ttl_info="inactive"
    ntp_on=no; ntp_info="inactive"
    if command -v iptables >/dev/null 2>&1; then
        if iptables -w 2 -t mangle -C POSTROUTING -j "$MANGLE_CHAIN" 2>/dev/null; then
            line=$(iptables -w 2 -t mangle -nvL "$MANGLE_CHAIN" 2>/dev/null | awk '/TTL set/ {print $1 " pkts, " $0; exit}')
            if [ -n "$line" ]; then
                ttl_on=yes
                ttl_pkts=$(printf '%s' "$line" | awk '{print $1}')
                ttl_val=$(iptables -w 2 -t mangle -S "$MANGLE_CHAIN" 2>/dev/null | sed -n 's/.*--ttl-set \([0-9]*\).*/\1/p' | head -n 1)
                ttl_info="active ($wdev -> TTL=${ttl_val:-?}, ${ttl_pkts:-0} pkts)"
            fi
        fi
        if iptables -w 2 -t nat -C PREROUTING -j "$NAT_CHAIN" 2>/dev/null; then
            ntp_pkts=$(iptables -w 2 -t nat -nvL "$NAT_CHAIN" 2>/dev/null | awk '/redir ports 123/ {print $1; exit}')
            if [ -n "$ntp_pkts" ]; then
                ntp_on=yes
                ntp_info="active (udp/123 -> local, ${ntp_pkts} pkts)"
            fi
        fi
    fi

    hook_state=none
    if [ -f "$FW_WRAPPER" ]; then
        if command -v uci >/dev/null 2>&1 && uci -q get firewall.net_login_masq >/dev/null 2>&1; then
            hook_state="enabled ($FW_WRAPPER)"
        else
            hook_state="file present, uci missing ($FW_WRAPPER)"
        fi
    fi

    ts_cur=$(sysctl -n net.ipv4.tcp_timestamps 2>/dev/null || echo "?")
    ts_cfg=$([ -f "$SYSCTL_CONF" ] && echo "sysctl.d present" || echo "default")

    overall=OFF
    if [ "$ttl_on" = yes ] || [ "$ntp_on" = yes ] || [ -f "$FW_WRAPPER" ] || [ -f "$SYSCTL_CONF" ]; then
        overall=ON
    fi

    echo "masquerade state : $overall (config MASQUERADE_ENABLE=$MASQUERADE_ENABLE)"
    echo "  wan TTL rule   : $ttl_info"
    echo "  lan NTP redir  : $ntp_info"
    echo "  tcp_timestamps : $ts_cur ($ts_cfg)"
    echo "  fw3 hook       : $hook_state"

    if command -v uci >/dev/null 2>&1; then
        w_host=$(uci -q get network.wan.hostname 2>/dev/null)
        w_v6=$(uci -q get network.wan.ipv6 2>/dev/null)
        w_mac=$(ip link show dev "$wdev" 2>/dev/null | awk '/link\/ether/ {print $2; exit}')
        echo "  wan hygiene(RO): dev=$wdev mac=${w_mac:-?} hostname=${w_host:-unset} ipv6=${w_v6:-unset}"
    fi
}

do_help() {
    sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'
}

case "${1:-status}" in
    on|start|enable)  do_on ;;
    off|stop|disable) do_off ;;
    apply|reload)     do_apply ;;
    status)           do_status ;;
    help|-h|--help)   do_help ;;
    *) echo "usage: net_masquerade.sh {on|off|apply|status|help}" >&2; exit 2 ;;
esac
