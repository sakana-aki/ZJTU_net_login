#!/bin/sh
# NP_POLICY watchdog
#   np_watchdog.sh         (cron */15) wan1 路由兜底 + 探测/重建
#   np_watchdog.sh chain   (cron * * * *) 只检查 OpenClash 代理链（兼容 TUN）
NP_DIR=/usr/share/openclash/np
. "$NP_DIR/np_lib.sh" 2>/dev/null || true
STATE=/etc/openclash/np_eth2_nodes.txt
WANDEV=$(uci -q get network.wan.device)
WANDEV=${WANDEV:-eth0}
MAX_AGE_WAN1=10800    # wan1 是默认出口且名单非空时，最多 3 小时复测一次
MAX_AGE=21600         # 其余情况 6 小时
MAX_AGE_ALL_ETH2=43200 # 连续多轮全节点均需走 eth2 时退避至 12 小时（订阅更新仍即时复测）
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
  # Mode-aware: fake-ip/redir use the nat openclash chain; TUN modes use
  # utun + the mangle chain and intentionally have no nat chain.
  if type np_chain_ok_retry >/dev/null 2>&1; then
    np_chain_ok_retry
    return $?
  fi
  # Fallback for an older deployment that predates np_lib.sh.
  i=0
  while [ "$i" -lt 3 ]; do
    iptables -w 2 -t nat -S PREROUTING 2>/dev/null | grep -q -- '-j openclash' && return 0
    i=$((i + 1))
    [ "$i" -lt 3 ] && sleep 1
  done
  return 1
}

restore_chain() {
  log "proxy chain missing ($(np_en_mode 2>/dev/null || echo unknown) mode), reload manual"
  /etc/init.d/openclash reload manual >/dev/null 2>&1
  notify "🔧 Apollo · 代理链已自愈" "- **时间**：$(date '+%Y-%m-%d %H:%M:%S')
- **事件**：OpenClash 的代理链/路由被防火墙重载冲掉（当前模式 $(np_en_mode 2>/dev/null || echo unknown)）
- **处理**：已自动 reload 恢复"
}

[ "$(uci -q get openclash.config.enable)" = 1 ] || exit 0
pidof clash >/dev/null 2>&1 || exit 0

if ! mkdir "$LOCK" 2>/dev/null; then
  lock_ts=$(date -r "$LOCK" +%s 2>/dev/null) || exit 0
  lock_age=$(( $(date +%s) - lock_ts ))
  if [ "$lock_age" -gt 300 ]; then
    rm -rf "$LOCK"
    mkdir "$LOCK" 2>/dev/null || exit 0
  else
    exit 0
  fi
fi
trap 'rmdir "$LOCK" 2>/dev/null' EXIT
trap 'rmdir "$LOCK" 2>/dev/null; exit 130' INT
trap 'rmdir "$LOCK" 2>/dev/null; exit 143' TERM

# --- probe 残留自愈 ----------------------------------------------------------
# probe 若被 SIGKILL（kill -9/OOM 等不可捕获终止），会留下 stale 锁和
# 占着 19090 的 /tmp/np_probe 临时内核，导致之后的 probe 报
# "another probe is running" 或端口冲突。锁超过 2 分钟且没有 np_probe
# 进程时，判定为残留：清锁、删临时文件、杀掉孤儿内核。
PROBE_LOCK=/var/run/np_probe.lock
if [ -d "$PROBE_LOCK" ]; then
  if probe_ts=$(date -r "$PROBE_LOCK" +%s 2>/dev/null); then
    probe_age=$(( $(date +%s) - probe_ts ))
    if [ "$probe_age" -gt 120 ] && ! ps w 2>/dev/null | grep -q '[n]p_probe\.sh'; then
      rm -rf "$PROBE_LOCK" /tmp/np_probe /tmp/np_proxies.json /tmp/np_names.txt \
             /tmp/np_results.tsv /tmp/np_part_*
      for p in $(ps w 2>/dev/null | awk '/[c]lash_meta -d \/tmp\/np_probe/ {print $1}'); do
        kill -9 "$p" 2>/dev/null
      done
      log "cleaned stale np_probe lock and orphan probe core"
    fi
  fi
fi

reloading() {
  if type np_openclash_busy >/dev/null 2>&1; then
    np_openclash_busy
    return $?
  fi
  ps w 2>/dev/null | grep -q '/etc/init.d/[o]penclash'
}

if [ "${1:-}" = "chain" ]; then
  # utun/mangle and nat chains are transient during a reload; let the next
  # tick do the check instead of stacking another reload.
  reloading && exit 0
  chain_ok || restore_chain
  # 换机场/改配置后 runtime config 会比节点名单新。15 分钟的 watchdog
  # 可能正好被 OpenClash 重启打断而错过一轮，这里每分钟兜一次：发现配置
  # 更新则后台启动 probe（10 分钟内不重复尝试，probe 自己也会加锁）。
  CRT=$(ps w 2>/dev/null | sed -n 's|.*-f \(/etc/openclash/[^ ]*\.yaml\).*|\1|p' | head -n1)
  if [ -n "$CRT" ] && [ -f "$CRT" ] && [ ! -d /var/run/np_probe.lock ]; then
    cm=$(date -r "$CRT" +%s 2>/dev/null || echo 0)
    sm=0
    [ -f "$STATE" ] && sm=$(date -r "$STATE" +%s 2>/dev/null || echo 0)
    if [ "$cm" -gt $((sm + 120)) ]; then
      STAMP=/var/run/np_probe_attempt
      la=0
      [ -f "$STAMP" ] && la=$(date -r "$STAMP" +%s 2>/dev/null || echo 0)
      if [ $(( $(date +%s) - la )) -gt 600 ]; then
        rm -f /var/run/np_probe_all_eth2
        touch "$STAMP"
        /usr/bin/nohup "$NP_DIR/np_probe.sh" >>/var/log/np_probe.log 2>&1 </dev/null &
        log "probe auto-started: runtime config newer than node map"
      fi
    fi
  fi
  exit 0
fi

reloading || { chain_ok || restore_chain; }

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

WMODE=wan1
[ -f /var/run/np_wan.state ] && WMODE=$(sed -n 's/^MODE=//p' /var/run/np_wan.state | head -n1)

EFF=$(ip route get 8.8.8.8 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -n1)
# In TUN mode the main table may legitimately resolve to utun; the real
# exit is decided inside Clash, so do not report it as an LTE takeover.
# In expected LTE failover (WMODE=lte), skip repetitive log noise.
if [ "$EFF" = "utun" ] && type np_is_tun >/dev/null 2>&1 && np_is_tun; then
  :
elif [ "$EFF" != "$WANDEV" ] && [ "${WMODE:-wan1}" != "lte" ]; then
  log "effective default dev=$EFF (want $WANDEV); LTE may be in use"
fi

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
if [ -s "$STATE" ] && [ "${WMODE:-wan1}" = "wan1" ] && \
   { [ "$EFF" = "$WANDEV" ] || { [ "$EFF" = "utun" ] && type np_is_tun >/dev/null 2>&1 && np_is_tun; }; }; then
  STREAK=$(cat /var/run/np_probe_all_eth2 2>/dev/null)
  if [ "${STREAK:-0}" -ge 2 ]; then
    MAX_AGE=$MAX_AGE_ALL_ETH2
  else
    MAX_AGE=$MAX_AGE_WAN1
  fi
fi

if [ "$age" -gt "$MAX_AGE" ] || [ "$cfg_mtime" -gt $((mtime + 120)) ]; then
  [ "$cfg_mtime" -gt $((mtime + 120)) ] && rm -f /var/run/np_probe_all_eth2
  log "probe triggered: map_age=${age}s cfg_minus_map=$((cfg_mtime - mtime))s max_age=${MAX_AGE}s"
  "$NP_DIR/np_probe.sh" >/dev/null 2>&1
  exit 0
fi

# 配置被重新生成但没有带上 eth2 绑定（quick start 跳过了 hook）
if [ -s "$STATE" ] && ! grep -q 'interface-name: eth2' "$RT"; then
  touch /etc/openclash/custom/openclash_custom_overwrite.sh
  /etc/init.d/openclash restart >/dev/null 2>&1
fi
