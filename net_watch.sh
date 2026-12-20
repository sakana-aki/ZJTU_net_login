#!/bin/sh
# version: 1.1.0
# campus-net watchdog: detect connectivity, auto-recover if offline (OpenWrt/busybox).
# Online == a domestic HTTP 204 succeeds (real data path). Two offline modes are handled:
#   - link/DHCP/auth path broken (no default route, dead gateway ARP, or the portal
#     itself unreachable): re-DHCP the WAN via `ifup wan` (throttled by HEAL_INTERVAL)
#     — a portal login cannot fix a dead local link; the `ifup` triggers a full fw3
#     reload, so OpenClash's transparent-proxy chain is restored right afterwards;
#   - link fine and portal reachable but de-authed: re-login (net_login.sh).
# The campus state at each outage is recorded to error.log; the proxy path is
# intentionally not probed or logged.
# Called by cron every minute (internally throttled to CHECK_INTERVAL); boot runs "once".
# Logs (English, compact): both access.log and error.log live in LOG_DIR (flash on
# OpenWrt, so they survive reboot); both rotated via logrotate.
#
# usage: net_watch.sh [cron|once|check]   (no-arg/check=check now if due; cron=throttled
#                                          minute call; once=force now)
# cron invokes us with a minimal PATH (/usr/bin:/bin); OpenWrt keeps ip/ifup in sbin.
PATH="${PATH:-/usr/bin:/bin}:/usr/sbin:/sbin"
export PATH
DIR=$(cd "$(dirname "$0")" && pwd)
CONF="$DIR/config.json"
LOGIN_SH="$DIR/net_login.sh"

cfg_get() {
    sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"*\([^\",}]*\)\"*.*/\1/p" "$CONF" | head -n 1
}

LOG_DIR=$(cfg_get LOG_DIR);   [ -z "$LOG_DIR" ]   && LOG_DIR="$DIR/logs"
# both logs share LOG_DIR (persistent under the install dir on OpenWrt)
ACCESS_LOG="$LOG_DIR/access.log"
ERROR_LOG="$LOG_DIR/error.log"
CHECK_INTERVAL=$(cfg_get CHECK_INTERVAL); [ -z "$CHECK_INTERVAL" ] && CHECK_INTERVAL=300
ERROR_REPEAT_INTERVAL=$(cfg_get ERROR_REPEAT_INTERVAL); [ -z "$ERROR_REPEAT_INTERVAL" ] && ERROR_REPEAT_INTERVAL=3600
PING_TARGETS=$(cfg_get PING_TARGETS);     [ -z "$PING_TARGETS" ]   && PING_TARGETS="223.5.5.5 114.114.114.114"
PING_COUNT=$(cfg_get PING_COUNT);         [ -z "$PING_COUNT" ]     && PING_COUNT=2
PING_WAIT=$(cfg_get PING_WAIT);           [ -z "$PING_WAIT" ]      && PING_WAIT=2
LOGIN_URL=$(cfg_get LOGIN_URL);           [ -z "$LOGIN_URL" ]      && LOGIN_URL="http://10.18.1.3/gportal/web/login"
# Liveness is decided by a domestic HTTP 204 through the real (DIRECT) data path,
# NOT by ICMP: on a captive/authenticated campus ICMP often still passes while
# TCP/DNS is blocked, so a ping-only check misses de-auth and never re-logins.
HTTP_CHECK_URLS=$(cfg_get HTTP_CHECK_URLS)
[ -z "$HTTP_CHECK_URLS" ] && HTTP_CHECK_URLS="http://wifi.vivo.com.cn/generate_204 http://connectivitycheck.platform.hicloud.com/generate_204"
HTTP_CHECK_CODE=$(cfg_get HTTP_CHECK_CODE); [ -z "$HTTP_CHECK_CODE" ] && HTTP_CHECK_CODE=204
HTTP_TIMEOUT=$(cfg_get HTTP_TIMEOUT);       [ -z "$HTTP_TIMEOUT" ]   && HTTP_TIMEOUT=5

# stamp in /tmp: cleared on reboot => first cron after boot always checks
STAMP="${TMPDIR:-/tmp}/.net_login.last"
STATE="${TMPDIR:-/tmp}/.net_login.state"   # last verdict: ok|campus|l2|linkdown
ERR_STATE="${TMPDIR:-/tmp}/.net_error.state"  # last throttled error: epoch\nmessage
HEAL_STAMP="${TMPDIR:-/tmp}/.net_heal.last"  # last time we re-DHCP'd the WAN
HEAL_INTERVAL=$(cfg_get HEAL_INTERVAL); [ -z "$HEAL_INTERVAL" ] && HEAL_INTERVAL=600
LOCK="${TMPDIR:-/tmp}/.net_watch.lock"  # keep the lock in RAM, not on flash

QUIET=0

ts() { date '+%Y-%m-%d %H:%M:%S'; }

# single-line log (multi-line collapsed), also echoes to stdout unless QUIET
say() {
    file=$1 lv=$2; shift 2
    d=$(dirname "$file"); [ -d "$d" ] || mkdir -p "$d" 2>/dev/null
    msg=$(printf '%s' "$*" | tr '\n' ' ')
    printf '%s %-5s %s\n' "$(ts)" "$lv" "$msg" >> "$file"
    if [ "$QUIET" -ne 1 ]; then
        printf '%s %-5s %s\n' "$(ts)" "$lv" "$msg"
    fi
}
say_access() { say "$ACCESS_LOG" INFO "$@"; }
say_error()  { say "$ERROR_LOG" ERROR "$@"; }

# HTTP status code for a URL, or 000 on any failure.
# 必须绑定 WAN 设备（SO_BINDTODEVICE）：LTE 故障转移后默认路由可能已切到 eth2，
# 不绑定会把“校园网掉认证（302 门户拦截）”误判成 online，导致永不重新登录。
# 同时在 dig 可用时通过校园网源 IP 直连国内 DNS 解析并用 --resolve 固定地址，
# 防止 OpenClash fake-ip（198.18.x.x）或跨口 DNS 串扰。
WANDEV=${WANDEV:-$(uci -q get network.wan.device 2>/dev/null)}

wan_ip() {
    [ -n "$WANDEV" ] || return 0
    ip -4 addr show dev "$WANDEV" 2>/dev/null | sed -n 's/.*inet \([0-9.]*\)\/.*/\1/p' | head -n 1
}

wan_carrier() {
    [ -n "$WANDEV" ] || return 0
    _cf=${WAN_CARRIER_FILE:-/sys/class/net/$WANDEV/carrier}
    [ -r "$_cf" ] && cat "$_cf" 2>/dev/null
}

# Exit 2 = dig unavailable (caller falls back to system DNS).
resolve_wan_ip() {
    command -v dig >/dev/null 2>&1 || return 2
    _bind=
    [ -n "${2:-}" ] && _bind="-b $2"
    # shellcheck disable=SC2086
    _ip=$(dig $_bind @223.5.5.5 +short +time=2 +tries=1 A "$1" 2>/dev/null \
          | grep -E '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' | head -n 1)
    case "$_ip" in
        198.18.*|198.19.*|127.*|0.*) _ip= ;;
    esac
    printf '%s' "$_ip"
    return 0
}

http_code() {
    _u=$1
    if [ -z "$WANDEV" ]; then
        curl -s --noproxy '*' -o /dev/null -m "$HTTP_TIMEOUT" -w '%{http_code}' "$_u" 2>/dev/null
        return
    fi
    _cip=$(wan_ip)
    if [ -z "$_cip" ]; then
        printf '000'
        return
    fi
    _hp=${_u#*://}; _hp=${_hp%%/*}
    _host=${_hp%%:*}
    _port=${_hp#*:}
    if [ "$_port" = "$_hp" ]; then
        case "$_u" in https://*) _port=443 ;; *) _port=80 ;; esac
    fi
    if printf '%s' "$_host" | grep -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}$'; then
        curl -s --noproxy '*' --interface "$WANDEV" -o /dev/null -m "$HTTP_TIMEOUT" -w '%{http_code}' "$_u" 2>/dev/null
        return
    fi
    _rip=$(resolve_wan_ip "$_host" "$_cip")
    _rrc=$?
    if [ "$_rrc" -eq 2 ]; then
        curl -s --noproxy '*' --interface "$WANDEV" -o /dev/null -m "$HTTP_TIMEOUT" -w '%{http_code}' "$_u" 2>/dev/null
    elif [ -n "$_rip" ]; then
        curl -s --noproxy '*' --interface "$WANDEV" --resolve "$_host:$_port:$_rip" \
            -o /dev/null -m "$HTTP_TIMEOUT" -w '%{http_code}' "$_u" 2>/dev/null
    else
        printf '000'
    fi
}

# online if any target answers ping (fallback only, used when curl is missing)
online_ping() {
    for t in $PING_TARGETS; do
        if ping -q -c "$PING_COUNT" -W "$PING_WAIT" ${WANDEV:+-I "$WANDEV"} "$t" >/dev/null 2>&1; then
            return 0
        fi
    done
    return 1
}

# campus path: a domestic URL must return the expected code (204) through DIRECT
online_domestic() {
    command -v curl >/dev/null 2>&1 || { online_ping; return $?; }
    for u in $HTTP_CHECK_URLS; do
        [ "$(http_code "$u")" = "$HTTP_CHECK_CODE" ] && return 0
    done
    return 1
}

# default IPv4 gateway of the WAN link (empty if none)
default_gw() { ip route show default ${WANDEV:+dev "$WANDEV"} 2>/dev/null | sed -n 's/^default via \([0-9.]*\).*/\1/p' | head -n 1; }

# ARP state of a neighbor (empty if there is no entry)
neigh_state() { ip neigh show "$1" 2>/dev/null | awk 'NF{print $NF; exit}'; }

# Link-level reachability of the gateway: INCOMPLETE/FAILED ARP means the access
# layer stopped answering ARP. Sets $GW/$ARP_STATE for the caller (logging).
# Note: a healthy/stale ARP entry does NOT prove the link is usable — the access
# layer can stop forwarding L3 while still answering ARP (2026-10-17 outage).
gw_l2_down() {
    GW=$(default_gw)
    ARP_STATE=
    [ -n "$GW" ] || return 1
    ARP_STATE=$(neigh_state "$GW")
    case "$ARP_STATE" in INCOMPLETE|FAILED) return 0 ;; esac
    return 1
}

# Reachability of the campus portal itself. 000 => the portal cannot be reached,
# so the fault is below the portal (local link/DHCP/access-layer auth), not a
# lost portal session; a login retry cannot fix that.
portal_code() {
    ph=$(printf '%s' "$LOGIN_URL" | sed -n 's#^\([a-z]*://[^/]*\).*#\1#p')
    [ -n "$ph" ] || { printf '000'; return; }
    http_code "$ph"
}

# `ifup wan` makes fw3 reload every rule, which also flushes rules that services
# add to PREROUTING. OpenClash normally restores its transparent-proxy chain from
# /var/etc/openclash.include, but that hook rate-limits itself (10 reloads / 5 min)
# and then silently skips, leaving LAN clients unable to reach anything proxied.
# Put the jump back after a heal if it is gone; no-op without OpenClash.
restore_proxy_fw() {
    [ -x /etc/init.d/openclash ] || return 0
    [ "$(uci -q get openclash.config.enable 2>/dev/null)" = "1" ] || return 0
    _np_lib=/usr/share/openclash/np/np_lib.sh
    if [ -r "$_np_lib" ]; then
        # shellcheck disable=SC1090
        . "$_np_lib"
        # ifup is asynchronous: let netifd/fw3 finish before inspecting chains
        sleep 5
        _i=0
        while [ "$_i" -lt 15 ] && np_openclash_busy; do
            _i=$((_i + 1)); sleep 1
        done
        np_chain_ok_retry && return 0
        /etc/init.d/openclash reload manual >/dev/null 2>&1
        if np_chain_wait 15 up; then
            say_access "restore: OpenClash firewall rules reloaded"
        else
            say_error "restore failed: OpenClash firewall rules still missing"
        fi
        return 0
    fi
    command -v iptables >/dev/null 2>&1 || return 0
    iptables -w 2 -t nat -S PREROUTING >/dev/null 2>&1 || return 0
    # ifup is asynchronous: let netifd finish and fw3 run its reload first
    sleep 8
    _i=0
    while [ "$_i" -lt 15 ] && ps w 2>/dev/null | grep -q '/etc/init.d/[o]penclash'; do
        _i=$((_i + 1)); sleep 1
    done
    iptables -w 2 -t nat -S PREROUTING 2>/dev/null | grep -q -- '-j openclash' && return 0
    /etc/init.d/openclash reload manual >/dev/null 2>&1
    sleep 3
    if iptables -w 2 -t nat -S PREROUTING 2>/dev/null | grep -q -- '-j openclash'; then
        say_access "restore: OpenClash firewall rules reloaded"
    else
        say_error "restore failed: OpenClash firewall rules still missing"
    fi
}

# Re-DHCP the WAN, throttled: recovery is not instant (DHCP + re-auth takes a few
# minutes), so back off HEAL_INTERVAL between attempts instead of hammering ifup.
heal_wan() {
    now=$(date +%s); last=$(cat "$HEAL_STAMP" 2>/dev/null); last=${last:-0}
    [ $((now - last)) -ge "$HEAL_INTERVAL" ] || return 0
    printf '%s' "$now" > "$HEAL_STAMP"
    out=$(ifup wan 2>&1); rc=$?
    # ifup exits 0 even when the interface is missing (bare `exit` in /sbin/ifup),
    # so any output at all is suspicious and worth surfacing.
    if [ -n "$out" ]; then
        say_error_throttled "ifup wan rc=$rc: $(last_line "$out")"
    else
        say_access "re-DHCP: ifup wan"
    fi
    restore_proxy_fw
}

get_state() { cat "$STATE" 2>/dev/null; }

# A state transition clears dedupe history so the first failure in the new
# state is always logged in full.
reset_error_throttle() { rm -f "$ERR_STATE"; }
set_state() {
    old=$(get_state)
    printf '%s' "$1" > "$STATE" 2>/dev/null
    [ "$old" = "$1" ] || reset_error_throttle
}

# Identical repeated failures are logged once, then suppressed for
# ERROR_REPEAT_INTERVAL; after that they reappear as "still: ...".
say_error_throttled() {
    msg=$*
    now=$(date +%s)
    prev_ts=0 prev_msg=
    if [ -f "$ERR_STATE" ]; then
        prev_ts=$(sed -n '1p' "$ERR_STATE")
        prev_msg=$(sed -n '2p' "$ERR_STATE")
    fi
    [ -n "$prev_ts" ] || prev_ts=0
    if [ "$msg" = "$prev_msg" ]; then
        [ $((now - prev_ts)) -ge "$ERROR_REPEAT_INTERVAL" ] || return 0
        say_error "still: $msg"
    else
        say_error "$msg"
    fi
    printf '%s\n%s\n' "$now" "$msg" > "$ERR_STATE"
}

# one-line forensics so the next outage can be classified (campus de-auth vs
# dead WAN) instead of guessed
capture_state() {
    s=""
    for t in $PING_TARGETS; do
        if ping -q -c 1 -W 2 ${WANDEV:+-I "$WANDEV"} "$t" >/dev/null 2>&1; then s="$s $t=ok"; else s="$s $t=no"; fi
    done
    gw=$(default_gw); arp=none
    [ -n "$gw" ] && arp=$(neigh_state "$gw")
    printf 'ping:%s cn_http=%s portal_http=%s gw=%s arp=%s' \
        "$s" \
        "$(http_code "$(printf '%s' "$HTTP_CHECK_URLS" | cut -d' ' -f1)")" \
        "$(portal_code)" \
        "${gw:-none}" "$arp"
}

is_due() {
    if [ ! -f "$STAMP" ]; then return 0; fi
    last=$(cat "$STAMP" 2>/dev/null) || last=0
    [ -z "$last" ] && last=0
    now=$(date +%s)
    [ $((now - last)) -ge "$CHECK_INTERVAL" ]
}

# lock: store PID; if process alive, skip (prevents cron/boot overlap)
acquire_lock() {
    [ -d "$LOG_DIR" ] || mkdir -p "$LOG_DIR" 2>/dev/null || return 1
    if [ -f "$LOCK" ]; then
        pid=$(cat "$LOCK" 2>/dev/null)
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            return 1
        fi
        rm -f "$LOCK"
    fi
    printf '%s' "$$" > "$LOCK"
    trap 'rm -f "$LOCK"' EXIT
    trap 'rm -f "$LOCK"; exit 129' HUP
    trap 'rm -f "$LOCK"; exit 130' INT
    trap 'rm -f "$LOCK"; exit 143' TERM
    return 0
}

last_line() {
    printf '%s\n' "$1" | sed '/^[[:space:]]*$/d' | tail -n 1
}

run_check() {
    if online_domestic; then
        case "$(get_state)" in
            campus)   say_access "recovered" ;;
            l2)       say_access "recovered (L2 link back)" ;;
            linkdown) say_access "recovered (carrier back)" ;;
            ok)
                # Steady-state online: skip flash write; keep stdout for interactive runs
                [ "$QUIET" -ne 1 ] && printf '%s %-5s %s\n' "$(ts)" INFO "online" ;;
            *)        say_access "online" ;;
        esac
        set_state ok
        return 0
    fi
    # Physical carrier lost (cable unplugged / switch down): ifup wan cannot fix
    # L1 and would flush fw3/OpenClash rules while LTE failover is active.
    if [ "$(wan_carrier)" = "0" ]; then
        if [ "$(get_state)" != linkdown ]; then
            say_error "physical link down (dev=$WANDEV carrier=0), skipping ifup/login"
            set_state linkdown
        fi
        return 0
    fi
    # Campus path down. A de-authed client can still reach the portal, so decide
    # by portal reachability: unreachable portal, missing default route, or dead
    # gateway ARP all mean the local link/DHCP path is broken — only a fresh DHCP
    # (ifup wan) can help, and a portal login would just fail for hours.
    gw_l2_down; l2=$?
    pcode=$(portal_code)
    if [ -z "$GW" ] || [ "$l2" -eq 0 ] || [ "$pcode" = 000 ]; then
        if [ "$(get_state)" != l2 ]; then
            say_error "link/DHCP down (gw=${GW:-none} arp=${ARP_STATE:-none} portal=$pcode), re-DHCP: ifup wan"
            set_state l2
        fi
        heal_wan
        return 0
    fi
    # Link fine and portal reachable: snapshot the fault once, then re-login
    if [ "$(get_state)" != campus ]; then
        say_error "offline [$(capture_state)]"
        set_state campus
    fi
    if [ ! -x "$LOGIN_SH" ]; then
        say_error_throttled "login script missing: $LOGIN_SH"
        return 1
    fi
    out=$("$LOGIN_SH" 2>&1)
    rc=$?
    if [ "$rc" -eq 0 ]; then
        case "$out" in
            *"rebind ok"*) say_access "recovered (device rebound)" ;;
            *)             say_access "recovered" ;;
        esac
        set_state ok
    else
        last=$(last_line "$out")
        say_error_throttled "login failed rc=$rc: ${last:-no detail}"
    fi
    return "$rc"
}

run_now() {  # force one check; exit code reflects result
    run_check
    rc=$?
    date +%s > "$STAMP"
    return "$rc"
}

run_tick() {  # cron minute call, throttled
    if is_due; then
        run_now
    fi
}

main() {
    QUIET=0
    case "${1:-}" in
        once|--now|start) : ;;
        cron|""|check)    QUIET=1 ;;
        *)
            echo "usage: net_watch.sh [cron|once|check]"
            echo "  (no-arg/check=check now if due; cron=for minute cron, throttled; once=force now)"
            exit 2 ;;
    esac
    acquire_lock || { say_access "skip(lock)"; exit 0; }
    if [ "${1:-}" = "once" ] || [ "${1:-}" = "--now" ] || [ "${1:-}" = "start" ]; then
        run_now
    else
        run_tick
    fi
}

if [ -z "${NET_WATCH_TEST:-}" ]; then
    main "$@"
fi
