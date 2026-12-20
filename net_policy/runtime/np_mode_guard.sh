#!/bin/sh
# NP_POLICY mode guard (cron: */1)
#   全局模式(global)：china_ip_route=0 —— 不在防火墙层给 CN IP 开 RETURN，
#                     所有 LAN 流量（TCP + UDP）都交给 Clash。
#   其它模式(rule/direct)：china_ip_route=1 —— 恢复国内 IP 直连。
# 只有 uci 值与目标不一致时才 commit + reload manual；每分钟最多动作一次。
NP_DIR=/usr/share/openclash/np
. "$NP_DIR/np_lib.sh" 2>/dev/null || true
LOG=/var/log/np_mode_guard.log
LOCK=/var/run/np_mode_guard.lock

log() { logger -t np_policy "$*"; echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >>"$LOG"; }

if [ -f "$LOG" ] && [ "$(wc -c <"$LOG")" -gt 65536 ]; then
  tail -c 32768 "$LOG" >"$LOG.tmp" && mv "$LOG.tmp" "$LOG"
fi

[ "$(uci -q get openclash.config.enable)" = 1 ] || exit 0
pidof clash >/dev/null 2>&1 || exit 0

# OpenClash 正在 start/stop/reload 时跳过本轮，避免并发重建防火墙规则
# 用 [o] 防止 grep 自己的命令行命中而永远跳过
ps w 2>/dev/null | grep -q '/etc/init.d/[o]penclash' && exit 0

# 防重入（上一轮 reload 还没结束时 cron 又拉起；超时 180 秒自动清理残留锁）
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

mode=$(uci -q get openclash.config.proxy_mode)
cur=$(uci -q get openclash.config.china_ip_route)
case "$mode" in
  global) want=0 ;;
  *)      want=1 ;;
esac

[ "$cur" = "$want" ] && exit 0

log "proxy_mode=${mode:-unset}: china_ip_route ${cur:-unset} -> $want"
uci set openclash.config.china_ip_route="$want"
uci commit openclash
/etc/init.d/openclash reload manual >/dev/null 2>&1

# 事后校验只记日志、不反复重载；链缺失由 np_watchdog.sh chain 负责。
# fake-ip/redir 看 nat 链；TUN 看 mangle 链（TUN 模式没有 nat openclash 链）。
sleep 2
have=0
if type np_china_route_return >/dev/null 2>&1; then
  np_china_route_return && have=1
elif iptables -w 2 -t nat -S openclash >/dev/null 2>&1; then
  iptables -w 2 -t nat -S openclash 2>/dev/null | grep -q -- '--match-set china_ip_route dst' && have=1
fi
[ "$have" = "$want" ] || log "WARN: $(np_en_mode 2>/dev/null || echo unknown) china_ip_route state=${have} want=${want} after reload"
