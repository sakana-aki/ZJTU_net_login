#!/bin/sh
# NP_POLICY watchdog
#   np_watchdog.sh         (cron */15) wan1 路由兜底 + 探测/重建
#   np_watchdog.sh chain   (cron * * * *) 只检查 OpenClash nat 链
NP_DIR=/usr/share/openclash/np
STATE=/etc/openclash/np_eth2_nodes.txt
WANDEV=$(uci -q get network.wan.device)
WANDEV=${WANDEV:-eth0}
MAX_AGE_WAN1=10800    # wan1 是默认出口且名单非空时，最多 3 小时复测一次
MAX_AGE=21600         # 其余情况 6 小时
LOG=/var/log/np_watchdog.log
LOCK=/var/run/np_watchdog.lock

log() { logger -t np_policy "$*"; echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >>"$LOG"; }
notify() { [ -x "$NP_DIR/np_notify.sh" ] && "$NP_DIR/np_notify.sh" "$1" "$2" >/dev/null 2>&1; }
diag() { [ -x "$NP_DIR/np_diag.sh" ] && "$NP_DIR/np_diag.sh" 2>/dev/null; }
if [ -f "$LOG" ] && [ "$(wc -c <"$LOG")" -gt 65536 ]; then
  tail -c 32768 "$LOG" >"$LOG.tmp" && mv "$LOG.tmp" "$LOG"
fi

# 注意：多个 cron 实例/GL 任务会同时碰 iptables，xtables 锁竞争时
# `iptables -S` 会 rc=4 且输出为空，直接 grep 会误判为“链没丢”。
# 用 -w 等锁，并最多重试 3 次，避免假告警和无谓的 OpenClash reload。
chain_ok() {
  i=0
  while [ "$i" -lt 3 ]; do
    iptables -w 2 -t nat -S PREROUTING 2>/dev/null | grep -q -- '-j openclash' && return 0
    i=$((i + 1))
    [ "$i" -lt 3 ] && sleep 1
  done
  return 1
}

restore_chain() {
  log "nat chain missing, reload manual"
  /etc/init.d/openclash reload manual >/dev/null 2>&1
  notify "🔧 Apollo · 代理链已自愈" "- **时间**：$(date '+%Y-%m-%d %H:%M:%S')
- **事件**：OpenClash 的 nat/tproxy 链被防火墙重载冲掉
- **处理**：已自动 reload 恢复"
}

[ "$(uci -q get openclash.config.enable)" = 1 ] || exit 0
pidof clash >/dev/null 2>&1 || exit 0

if ! mkdir "$LOCK" 2>/dev/null; then
  lock_age=$(( $(date +%s) - $(date -r "$LOCK" +%s 2>/dev/null || echo 0) ))
  if [ "$lock_age" -gt 300 ]; then
    rm -rf "$LOCK"
    mkdir "$LOCK" 2>/dev/null || exit 0
  else
    exit 0
  fi
fi
trap 'rmdir "$LOCK" 2>/dev/null' EXIT INT TERM

if [ "${1:-}" = "chain" ]; then
  chain_ok || restore_chain
  exit 0
fi

chain_ok || restore_chain

# --- wan1 默认路由兜底 --------------------------------------------------------
# 2026-11-16: GL 的 kmwan（ICMP 探测型多 WAN）把 wan1 默认路由标成 dead，
# 所有流量（包括 GEOIP,CN 直连）静默切到 LTE，一天烧了 ~90GB SIM。kmwan 已停用；
# 这里再兜一层：路由被标 dead 且网关可达时重新下发。
if ip route show default dev "$WANDEV" 2>/dev/null | grep -q 'dead'; then
  GW=$(ip route show default dev "$WANDEV" | awk '{for(i=1;i<=NF;i++) if($i=="via"){print $(i+1); exit}}')
  if [ -n "$GW" ] && ping -c 1 -W 1 "$GW" >/dev/null 2>&1; then
    SRC=$(ip -4 addr show dev "$WANDEV" | sed -n 's/.*inet \([0-9.]*\)\/.*/\1/p' | head -n1)
    MET=$(uci -q get network.wan.metric)
    MET=${MET:-2}
    if [ -n "$SRC" ] && ip route replace default via "$GW" dev "$WANDEV" src "$SRC" metric "$MET"; then
      log "wan1 default route was dead; re-added via $GW src $SRC metric $MET"
      notify "🔧 Apollo · wan1 默认路由已修复" "- **时间**：$(date '+%Y-%m-%d %H:%M:%S')
- **事件**：wan1 默认路由被标记 dead
- **处理**：已重新下发（网关 $GW，源 $SRC，metric $MET）
$(diag)"
    fi
  fi
fi

EFF=$(ip route get 8.8.8.8 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -n1)
[ "$EFF" = "$WANDEV" ] || log "effective default dev=$EFF (want $WANDEV); LTE may be in use"

RT=$(ps w 2>/dev/null | sed -n 's|.*-f \(/etc/openclash/[^ ]*\.yaml\).*|\1|p' | head -n1)
[ -n "$RT" ] && [ -f "$RT" ] || exit 0

now=$(date +%s)
if [ -f "$STATE" ]; then
  mtime=$(date -r "$STATE" +%s 2>/dev/null || echo 0)
else
  mtime=0
fi
cfg_mtime=$(date -r "$RT" +%s 2>/dev/null || echo 0)

age=$((now - mtime))
[ "$EFF" = "$WANDEV" ] && [ -s "$STATE" ] && MAX_AGE=$MAX_AGE_WAN1

if [ "$age" -gt "$MAX_AGE" ] || [ "$cfg_mtime" -gt $((mtime + 120)) ]; then
  "$NP_DIR/np_probe.sh" >/dev/null 2>&1
  exit 0
fi

# 配置被重新生成但没有带上 eth2 绑定（quick start 跳过了 hook）
if [ -s "$STATE" ] && ! grep -q 'interface-name: eth2' "$RT"; then
  touch /etc/openclash/custom/openclash_custom_overwrite.sh
  /etc/init.d/openclash restart >/dev/null 2>&1
fi
