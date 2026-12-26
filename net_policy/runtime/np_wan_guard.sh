#!/bin/sh
# NP_POLICY wan1 健康检查 + LTE 故障转移（cron 每分钟）
#
# 背景：校园网只是“链路在但认证掉线/网关 ARP 失败”时，netifd 不会切默认路由，
# 直连流量会直接失败。这里用 TCP/HTTP 探测（校园网封公网 ICMP，不能用 ping）
# 判断 wan1 是否真能用：连续 FAIL_N 次失败就把默认路由临时压到 eth2，
# 连续 OK_N 次恢复再切回。每次切换都发通知。
#
# 健康检查本身通过“校园网源地址 + 独立路由表”强制走 wan1，不受默认路由影响。
NP_DIR=/usr/share/openclash/np
. "$NP_DIR/np_lib.sh" 2>/dev/null || true
CONF=/etc/openclash/np/np_wan.conf
[ -f "$CONF" ] && . "$CONF"

WANDEV=${WANDEV:-eth0}
LTEDEV=${LTEDEV:-eth2}
CHECK_CODE=${CHECK_CODE:-204}
FAIL_N=${FAIL_N:-3}
OK_N=${OK_N:-3}
LTE_METRIC=${LTE_METRIC:-1}
LTE_ALERT_MB_PER_MIN=${LTE_ALERT_MB_PER_MIN:-200}
STATE=/var/run/np_wan.state
LOG=/var/log/np_wan_guard.log
TBL=17001

log() { logger -t np_wan "$*"; echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >>"$LOG"; }
notify() { [ -x "$NP_DIR/np_notify.sh" ] && "$NP_DIR/np_notify.sh" "$1" "$2" >/dev/null 2>&1; }
diag() { [ -x "$NP_DIR/np_diag.sh" ] && "$NP_DIR/np_diag.sh" 2>/dev/null; }
if [ -f "$LOG" ] && [ "$(wc -c <"$LOG")" -gt 65536 ]; then
  tail -c 32768 "$LOG" >"$LOG.tmp" && mv "$LOG.tmp" "$LOG"
fi

[ "$(uci -q get openclash.config.enable)" = 1 ] || exit 0

# 防重入：慢速故障转移（net_watch 重登 + 通知）可能超过 60 秒，避免 cron 叠加
LOCK=/var/run/np_wan_guard.lock
if ! mkdir "$LOCK" 2>/dev/null; then
  lock_ts=$(date -r "$LOCK" +%s 2>/dev/null) || exit 0
  lock_age=$(( $(date +%s) - lock_ts ))
  if [ "$lock_age" -gt 180 ]; then
    rm -rf "$LOCK"
    mkdir "$LOCK" 2>/dev/null || exit 0
  else
    exit 0
  fi
fi
trap 'rmdir "$LOCK" 2>/dev/null' EXIT
trap 'rmdir "$LOCK" 2>/dev/null; exit 130' INT
trap 'rmdir "$LOCK" 2>/dev/null; exit 143' TERM

CIP=$(ip -4 addr show dev "$WANDEV" 2>/dev/null | sed -n 's/.*inet \([0-9.]*\)\/.*/\1/p' | head -n1)
GW=$(ip route show default dev "$WANDEV" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="via"){print $(i+1); exit}}')
LIP=$(ip -4 addr show dev "$LTEDEV" 2>/dev/null | sed -n 's/.*inet \([0-9.]*\)\/.*/\1/p' | head -n1)
LGW=$(ip route show default dev "$LTEDEV" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="via"){print $(i+1); exit}}')

# --- 校园网源地址策略路由：保证健康检查一定走 wan1 ---------------------------
if [ -n "$CIP" ] && [ -n "$GW" ]; then
  OLD=$(cat /var/run/np_campus_ip 2>/dev/null)
  if [ "$CIP" != "$OLD" ] || ! ip rule show 2>/dev/null | grep -q "from $CIP lookup $TBL" || \
     ! ip route show table "$TBL" 2>/dev/null | grep -q '^default'; then
    [ -n "$OLD" ] && ip rule del from "$OLD" lookup "$TBL" 2>/dev/null
    ip rule del from "$CIP" lookup "$TBL" 2>/dev/null
    # priority 90：在 local(0)/tproxy 标记规则之后、main(32766) 之前
    ip rule add priority 90 from "$CIP" lookup "$TBL" 2>/dev/null
    ip route replace default via "$GW" dev "$WANDEV" src "$CIP" table "$TBL" 2>/dev/null
    echo "$CIP" >/var/run/np_campus_ip
    log "campus policy rule -> $CIP via $GW (table $TBL)"
  fi
fi

# --- 校园网 eth0 黑洞网段直连绕行 LTE ----------------------------------------
# 仅在 LTE 口存在且有网关时生效，不走 Clash 代理；无 LTE 口时自动回落默认路由。
# - 192.200.0.0/24, 199.165.136.0/24: Tailscale 官方控制面/日志（eth0 100% 超时）
# - 8.156.0.0/16: 阿里云成都新段（守望先锋国服对局机房，eth0 100% 黑洞、eth2 直通）
LTE_BYPASS_CIDRS=${LTE_BYPASS_CIDRS:-"192.200.0.0/24 199.165.136.0/24 8.156.0.0/16"}
if [ -n "$LIP" ] && [ -n "$LGW" ]; then
  for _lte_cidr in $LTE_BYPASS_CIDRS; do
    ip route replace "$_lte_cidr" via "$LGW" dev "$LTEDEV" src "$LIP" metric 1 2>/dev/null || true
  done
fi

# --- 物理链路告警兜底（hotplug 未触发时，最多 1 分钟内补发） ------------------
LINKFLAG=/var/run/np_wan_linkdown
CAR=$(cat "/sys/class/net/$WANDEV/carrier" 2>/dev/null)
if [ "$CAR" = 0 ]; then
  if [ ! -f "$LINKFLAG" ]; then
    : >"$LINKFLAG"
    log "wan link down (carrier=0, dev=$WANDEV)"
    notify "⚠️ Apollo · 校园网网线断开" "- **时间**：$(date '+%Y-%m-%d %H:%M:%S')
- **设备**：$WANDEV（WAN 口）
- **原因**：物理链路断开（网线拔出或上游设备断电）
- **影响**：全屋网络自动切到 LTE 备用线路，代理节点不受影响"
  fi
elif [ "$CAR" = 1 ] && [ -f "$LINKFLAG" ]; then
  rm -f "$LINKFLAG"
  log "wan link restored (carrier=1, dev=$WANDEV, ip=${CIP:-none})"
  notify "✅ Apollo · 校园网网线已接回" "- **时间**：$(date '+%Y-%m-%d %H:%M:%S')
- **设备**：$WANDEV（WAN 口）
- **地址**：${CIP:-（未获取到）}
- **出口**：默认路由已回到校园网；若曾切到 LTE，健康检查通过后自动切回"
fi

# --- 读取状态 ----------------------------------------------------------------
MODE=wan1; OKC=0; FAILC=0
[ -f "$STATE" ] && . "$STATE"
case "$MODE" in wan1|lte) ;; *) MODE=wan1 ;; esac

# Resolve via a domestic resolver and pin the address with --resolve, so a
# fake-ip answer can never route this health check through Clash/TUN.  The
# probe must always measure the physical wan1 path (table 17001, source CIP).
# Exit 2 = no dig available (caller may fall back to system DNS).
# Exit 0 with empty output = resolver present but no usable A record; the
# caller must NOT fall back, otherwise a fake-ip answer could send the probe
# through Clash/LTE and report the campus link as healthy.
resolve_ip() {
  command -v dig >/dev/null 2>&1 || return 2
  # 绑定校园网源地址：走 ip rule 90 -> table 17001 -> wan1，不受默认路由/LTE 影响
  _bind=
  [ -n "$CIP" ] && _bind="-b $CIP"
  # shellcheck disable=SC2086
  _ip=$(dig $_bind @223.5.5.5 +short +time=2 +tries=1 A "$1" 2>/dev/null \
        | grep -E '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' | head -n1)
  case "$_ip" in
    198.18.*|198.19.*|127.*|0.*) _ip= ;;   # never accept fake-ip / loopback / sinkhole space
  esac
  printf '%s' "$_ip"
  return 0
}

check_campus() {
  if [ -z "$CIP" ]; then
    if [ "$CAR" = 0 ]; then CHECK_CODE_LAST=link-down; else CHECK_CODE_LAST=no-ip; fi
    return 1
  fi
  for u in $CHECK_URLS; do
    # http://host[:port]/path
    _hp=${u#*://}; _hp=${_hp%%/*}
    _host=${_hp%%:*}
    _port=${_hp#*:}
    [ "$_port" = "$_hp" ] && _port=80
    if printf '%s' "$_host" | grep -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}$'; then
      # IP literal in CHECK_URLS: no DNS lookup, hence no fake-ip risk.
      _ip=$_host
      _rrc=0
    else
      _ip=$(resolve_ip "$_host")
      _rrc=$?
    fi
    if [ "$_rrc" = 2 ]; then
      # No dig on this firmware: keep the old system-DNS behavior.
      code=$(curl -s --noproxy '*' --interface "$CIP" \
             -m 6 -o /dev/null -w '%{http_code}' "$u" 2>/dev/null)
    elif [ -n "$_ip" ]; then
      code=$(curl -s --noproxy '*' --interface "$CIP" --resolve "$_host:$_port:$_ip" \
             -m 6 -o /dev/null -w '%{http_code}' "$u" 2>/dev/null)
    else
      # Resolver present but no usable A record: fail closed instead of
      # risking a fake-ip answer that would be proxied via Clash/LTE.
      code=000
    fi
    [ "$code" = "$CHECK_CODE" ] && return 0
  done
  CHECK_CODE_LAST=${code:-000}
  return 1
}

lte_ready() { [ -n "$LIP" ] && [ -n "$LGW" ] && [ "$(cat /sys/class/net/$LTEDEV/carrier 2>/dev/null)" = 1 ]; }

set_lte()   { ip route replace default via "$LGW" dev "$LTEDEV" metric "$LTE_METRIC" 2>/dev/null; }
clear_lte() { ip route del default via "$LGW" dev "$LTEDEV" metric "$LTE_METRIC" 2>/dev/null; }
save_state() { printf 'MODE=%s\nOKC=%s\nFAILC=%s\n' "$MODE" "$OKC" "$FAILC" > "$STATE"; }

# --- 状态机 ------------------------------------------------------------------
if check_campus; then
  OKC=$((OKC + 1)); FAILC=0
  if [ "$MODE" = lte ] && [ "$OKC" -ge "$OK_N" ]; then
    clear_lte
    MODE=wan1
    save_state
    log "campus recovered after $OKC checks; back to wan1"
    notify "🟢 Apollo · 已切回校园网" "- **时间**：$(date '+%Y-%m-%d %H:%M:%S')
- **条件**：健康检查连续 $OKC 次通过
- **现状**：直连出口已恢复为 $WANDEV，LTE 覆盖路由已移除"
  fi
else
  FAILC=$((FAILC + 1)); OKC=0
  if [ "$MODE" = wan1 ] && [ "$CAR" != 0 ] && [ "$FAILC" -eq $((FAIL_N - 1)) ] && [ -x /root/net_login/net_watch.sh ]; then
    /root/net_login/net_watch.sh once >/dev/null 2>&1 || true
    if check_campus; then
      OKC=1; FAILC=0
      log "campus recovered via net_watch pre-failover re-login"
    fi
  fi
  if [ "$MODE" = wan1 ] && [ "$FAILC" -ge "$FAIL_N" ]; then
    if lte_ready && set_lte; then
      MODE=lte
      save_state
      log "campus check failed ${FAILC}x (code=${CHECK_CODE_LAST:-?}); default -> $LTEDEV"
      notify "🔴 Apollo · 直连流量已切到 LTE" "- **时间**：$(date '+%Y-%m-%d %H:%M:%S')
- **原因**：校园网健康检查连续 $FAILC 次失败（${CHECK_CODE_LAST:-unknown}）
- **现状**：直连出口临时改为 $LTEDEV（LTE），代理节点不受影响
$(diag)
- **恢复**：校园网恢复后自动切回，并再次通知"
    else
      save_state
      log "campus down but LTE not ready (lip=$LIP gw=$LGW)"
      notify "🔴 Apollo · wan1 异常且 LTE 不可用" "- **时间**：$(date '+%Y-%m-%d %H:%M:%S')
- **原因**：校园网健康检查连续失败（${CHECK_CODE_LAST:-unknown}），且 $LTEDEV 无可用地址/网关
- **影响**：直连流量可能中断
- **建议**：检查 LTE 模块与 SIM 状态"
    fi
  fi
fi

# 兜底 1：处于 lte 模式但覆盖路由丢了（重启/netifd 抖动）
if [ "$MODE" = lte ] && lte_ready; then
  ip route show default dev "$LTEDEV" 2>/dev/null | grep -q "metric $LTE_METRIC" || set_lte
fi

# 兜底 2：本应走 wan1，却残留 LTE 覆盖路由（上次运行被中断/状态写入失败）
if [ "$MODE" = wan1 ] && [ -n "$LGW" ] && \
   ip route show default dev "$LTEDEV" 2>/dev/null | grep -q "metric $LTE_METRIC"; then
  clear_lte
  log "removed stray LTE override route (mode=wan1)"
  notify "🟡 Apollo · 已清除残留 LTE 路由" "- **时间**：$(date '+%Y-%m-%d %H:%M:%S')
- **说明**：状态为 wan1，但检测到 $LTEDEV 覆盖路由（metric $LTE_METRIC），已删除
- **现状**：默认出口回到校园网"
fi

save_state

# --- 默认出口静默走 LTE 告警 --------------------------------------------------
# 健康检查走独立路由表，即使主默认路由被切到 eth2 也可能“检查正常”，
# 直连流量就会悄悄用 SIM（2026-11-16 那次 90GB 事故就是这一类）。
EFF=$(ip route get 8.8.8.8 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -n1)
EFF_IS_TUN=0
if [ "$EFF" = "utun" ] && type np_is_tun >/dev/null 2>&1 && np_is_tun; then
  # TUN owns the exit decision; main-table utun is expected, not an LTE leak.
  EFF_IS_TUN=1
fi
EFFC=0; [ -f /var/run/np_effc.state ] && . /var/run/np_effc.state
EFFFLAG=/var/run/np_eff_alert
if [ "$MODE" = wan1 ] && [ -n "$EFF" ] && [ "$EFF" != "$WANDEV" ] && [ "$EFF_IS_TUN" = 0 ] && [ "$FAILC" = 0 ] && [ ! -f "$LINKFLAG" ]; then
  EFFC=$((EFFC + 1))
  if [ "$EFFC" -ge 2 ] && [ ! -f "$EFFFLAG" ]; then
    : >"$EFFFLAG"
    log "default egress $EFF while mode=wan1 (health ok)"
    notify "🟡 Apollo · 直连流量在走 LTE" "- **时间**：$(date '+%Y-%m-%d %H:%M:%S')
- **说明**：健康检查正常，但主默认路由不是 $WANDEV，直连流量可能静默走 $LTEDEV
$(diag)
- **建议**：确认是否为预期；若持续，检查 $WANDEV 的默认路由是否被标记 dead"
  fi
else
  if [ -f "$EFFFLAG" ]; then
    rm -f "$EFFFLAG"
    log "default egress back to $WANDEV"
    notify "🟢 Apollo · 直连出口已回到校园网" "- **时间**：$(date '+%Y-%m-%d %H:%M:%S')
- **现状**：主默认路由已恢复为 $WANDEV"
  fi
  EFFC=0
fi
printf 'EFFC=%s\n' "$EFFC" > /var/run/np_effc.state

# --- LTE 用量异常告警 ---------------------------------------------------------
RX=$(cat "/sys/class/net/$LTEDEV/statistics/rx_bytes" 2>/dev/null)
NOW=$(date +%s)
if [ -n "$RX" ]; then
  if [ -f /var/run/np_lte_sample ]; then
    read -r PT PB < /var/run/np_lte_sample
    if [ -n "$PB" ] && [ "$NOW" -gt "$PT" ]; then
      MB=$(( (RX - PB) / 1048576 ))
      MIN=$(( (NOW - PT) / 60 )); [ "$MIN" -lt 1 ] && MIN=1
      if [ "${LTE_ALERT_MB_PER_MIN:-0}" -gt 0 ] && [ "$MB" -ge "$LTE_ALERT_MB_PER_MIN" ]; then
        log "LTE surge: ${MB}MB in ${MIN}min (mode=$MODE)"
        # 同一次下载节流：默认 10 分钟内最多推一条，避免整段下载刷屏
        THROTTLE=${LTE_SURGE_THROTTLE_MIN:-10}
        SURGE_TS=/var/run/np_lte_surge_ts
        SLAST=0; [ -f "$SURGE_TS" ] && read -r SLAST <"$SURGE_TS" 2>/dev/null
        if [ $(( NOW - ${SLAST:-0} )) -ge $(( THROTTLE * 60 )) ]; then
          notify "📈 Apollo · LTE 流量异常" "- **时间**：$(date '+%Y-%m-%d %H:%M:%S')
- **用量**：最近 $MIN 分钟 $LTEDEV 下载 $MB MB
- **当前模式**：$MODE
$(diag)
- **建议**：如果这不是预期的下载，请检查是否有直连大流量走了 SIM"
          echo "$NOW" >"$SURGE_TS"
        fi
      fi
    fi
  fi
  printf '%s %s\n' "$NOW" "$RX" > /var/run/np_lte_sample

  # --- 慢速泄漏：窗口内累计用量 ----------------------------------------------
  WIN=${LTE_WINDOW_MIN:-30}
  WIN_MB=${LTE_WINDOW_ALERT_MB:-0}
  WINS=/var/run/np_lte_win
  WTS=""; WBASE=""; WALERTED=0
  [ -f "$WINS" ] && read -r WTS WBASE WALERTED <"$WINS" 2>/dev/null
  if [ -z "$WTS" ] || [ "$NOW" -lt "$WTS" ] || [ $(( NOW - WTS )) -ge $(( WIN * 60 )) ] || [ "$RX" -lt "${WBASE:-0}" ]; then
    WTS=$NOW; WBASE=$RX; WALERTED=0
  fi
  WMB=$(( (RX - ${WBASE:-0}) / 1048576 ))
  if [ "${WIN_MB:-0}" -gt 0 ] && [ "$WMB" -ge "$WIN_MB" ] && [ "${WALERTED:-0}" = 0 ]; then
    WALERTED=1
    log "LTE window surge: ${WMB}MB in ${WIN}min (mode=$MODE)"
    notify "📈 Apollo · LTE 累计流量异常" "- **时间**：$(date '+%Y-%m-%d %H:%M:%S')
- **用量**：最近 $WIN 分钟内 $LTEDEV 累计下载 $WMB MB（阈值 ${WIN_MB} MB）
- **当前模式**：$MODE
$(diag)
- **建议**：检查是否有直连大流量走了 SIM"
  fi
  printf '%s %s %s\n' "$WTS" "$WBASE" "$WALERTED" >"$WINS"

  # --- 每日 LTE 用量告警（补慢速泄漏：单分钟/窗口阈值都抓不到的匀速下载） ------
  # 用 ${VAR-default}（不带冒号），这样配置里写空值即可关闭日用量告警
  DAY_MB_LIST=${LTE_DAY_ALERT_MB-2048 5120 10240}
  DAYS=/var/run/np_lte_day
  DTODAY=$(date +%Y%m%d)
  DDATE=""; DBASE=""; DLEVEL=0
  [ -f "$DAYS" ] && read -r DDATE DBASE DLEVEL <"$DAYS" 2>/dev/null
  if [ "$DDATE" != "$DTODAY" ]; then
    DDATE=$DTODAY; DBASE=$RX; DLEVEL=0
  elif [ -z "$DBASE" ] || [ "$RX" -lt "$DBASE" ]; then
    # 累计器归零（模块重新枚举/重启）：以当前值为新基线，保留已发档位避免重复
    DBASE=$RX
  fi
  DMB=$(( (RX - ${DBASE:-0}) / 1048576 ))
  NEWLV=0; THR_HIT=0; I=0
  for THR in $DAY_MB_LIST; do
    I=$((I + 1))
    if [ "$DMB" -ge "$THR" ]; then NEWLV=$I; THR_HIT=$THR; fi
  done
  if [ "$NEWLV" -gt "$DLEVEL" ]; then
    DLEVEL=$NEWLV
    log "LTE daily usage: ${DMB}MB >= ${THR_HIT}MB (mode=$MODE)"
    notify "📈 Apollo · LTE 日流量超限" "- **时间**：$(date '+%Y-%m-%d %H:%M:%S')
- **今日用量**：$DMB MB（已超 ${THR_HIT} MB 档）
- **当前模式**：$MODE
$(diag)
- **建议**：检查是否有代理/直连大流量走了 SIM"
  fi
  printf '%s %s %s\n' "$DDATE" "$DBASE" "$DLEVEL" >"$DAYS"
fi

exit 0
