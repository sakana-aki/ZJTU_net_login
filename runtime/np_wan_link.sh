#!/bin/sh
# NP_POLICY: 校园网 WAN 物理链路断开/接回即时告警（钉钉）
# 由 netifd hotplug 在接口 up/down 时触发；后台延迟 3 秒再判断载波，
# 过滤毫秒级抖动，也不会阻塞 netifd 的其它 hotplug 脚本。
# 与 np_wan_guard.sh 的每分钟兜底共用 /var/run/np_wan_linkdown 状态，
# 同一次断线/恢复只会通知一次。
[ "$INTERFACE" = "wan" ] || exit 0

NP_DIR=/usr/share/openclash/np
LOG=/var/log/np_wan_guard.log
FLAG=/var/run/np_wan_linkdown
DEV=$(uci -q get network.wan.device)
DEV=${DEV:-eth0}

log() { logger -t np_wan "$*"; echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >>"$LOG"; }
notify() { [ -x "$NP_DIR/np_notify.sh" ] && "$NP_DIR/np_notify.sh" "$1" "$2" >/dev/null 2>&1; }

(
  sleep 3
  CAR=$(cat "/sys/class/net/$DEV/carrier" 2>/dev/null)
  TS=$(date '+%Y-%m-%d %H:%M:%S')
  if [ "$CAR" = 0 ]; then
    [ -f "$FLAG" ] && exit 0
    : >"$FLAG"
    log "wan link down (carrier=0, dev=$DEV)"
    notify "⚠️ Apollo · 校园网网线断开" "- **时间**：$TS
- **设备**：$DEV（WAN 口）
- **原因**：物理链路断开（网线拔出或上游设备断电）
- **影响**：全屋网络自动切到 LTE 备用线路，代理节点不受影响"
  elif [ "$CAR" = 1 ] && [ -f "$FLAG" ]; then
    rm -f "$FLAG"
    IP=$(ip -4 addr show dev "$DEV" 2>/dev/null | sed -n 's/.*inet \([0-9.]*\)\/.*/\1/p' | head -n1)
    log "wan link restored (carrier=1, dev=$DEV, ip=${IP:-none})"
    notify "✅ Apollo · 校园网网线已接回" "- **时间**：$TS
- **设备**：$DEV（WAN 口）
- **地址**：${IP:-（未获取到）}
- **出口**：默认路由已回到校园网；若曾切到 LTE，健康检查通过后自动切回"
  fi
) >/dev/null 2>&1 &
exit 0
