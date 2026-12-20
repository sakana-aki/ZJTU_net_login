#!/bin/sh
# NP_POLICY 诊断片段：只读采样路由/链路/会话，输出 markdown 字段。
# 由 np_wan_guard.sh / np_watchdog.sh 在 LTE 相关告警里调用（root 运行）。
# 目的：回答“为什么走 LTE”和“是谁在用”，不用再翻日志猜。
WANDEV=${WANDEV:-eth0}
LTEDEV=${LTEDEV:-eth2}
DHCP=/tmp/dhcp.leases
STATE=/var/run/np_wan.state

car0=$(cat "/sys/class/net/$WANDEV/carrier" 2>/dev/null)
car1=$(cat "/sys/class/net/$LTEDEV/carrier" 2>/dev/null)
cip=$(ip -4 addr show dev "$WANDEV" 2>/dev/null | sed -n 's/.*inet \([0-9.]*\)\/.*/\1/p' | head -n1)
eff=$(ip route get 8.8.8.8 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -n1)
r0=$(ip route show default dev "$WANDEV" 2>/dev/null | head -n1)
r1=$(ip route show default dev "$LTEDEV" 2>/dev/null | head -n1)
dead=$(printf '%s' "$r0" | grep -c dead)
st=$(tr '\n' ' ' < "$STATE" 2>/dev/null)
km=$(uci -q get kmwan.global.enable 2>/dev/null)
enm=$(uci -q get openclash.config.en_mode 2>/dev/null)
utun=$(ip link show utun >/dev/null 2>&1 && echo up || echo none)

cause="未发现异常路由，LTE 流量可能来自节点绑定或临时切换"
if [ "$car0" = 0 ]; then
  cause="物理链路断开（$WANDEV 载波丢失）"
elif [ "$dead" -gt 0 ]; then
  cause="wan1 默认路由被标记 dead（多 WAN/探测误判）"
elif [ -z "$r0" ]; then
  cause="wan1 默认路由缺失（netifd 接口 down 或 DHCP 失联）"
elif ip route show default dev "$LTEDEV" 2>/dev/null | grep -q 'metric 1'; then
  cause="健康检查连续失败，守护脚本已切到 LTE"
elif [ "$eff" = "utun" ] && [ "$utun" = "up" ]; then
  cause="TUN 模式接管（主表 utun 为预期），LTE 流量来自 eth2 节点绑定或临时切换"
elif [ "$utun" = "up" ]; then
  cause="TUN 模式运行中（主表直连走 ${eff:-$WANDEV}），LTE 流量来自 eth2 绑定节点"
fi

echo "- **原因**：$cause"
echo "- **出口**：生效 ${eff:-?}；$WANDEV=${r0:-无默认}；$LTEDEV=${r1:-无默认}"
echo "- **链路**：$WANDEV carrier=${car0:-?}${cip:+ / $cip}；$LTEDEV carrier=${car1:-?}"
echo "- **守护**：${st:-无状态}kmwan=${km:-?}（0=已停用）run_mode=${enm:-?} utun=${utun}"

if command -v conntrack >/dev/null 2>&1; then
  conntrack -L -o extended 2>/dev/null | awk '
  {
    s="";d="";p="";b=0
    for(i=1;i<=NF;i++){
      if($i~/^src=/&&s=="")s=substr($i,5)
      else if($i~/^dst=/&&d=="")d=substr($i,5)
      else if($i~/^dport=/&&p=="")p=substr($i,7)
      else if($i~/^bytes=/)b=substr($i,7)
    }
    if(b+0>=1048576 && s~/^10\.0\.0\./ && d!~/^10\.0\.0\./ && d!~/^192\.168\.0\./)
      print b, s, d, p
  }' | sort -rn | head -n 3 | while read -r b s d p; do
    host=$(awk -v ip="$s" '$3==ip {print $4; exit}' "$DHCP" 2>/dev/null)
    case "$d" in
      198.18.*|198.19.*) kind="代理 Fake-IP" ;;
      *)                 kind="直连" ;;
    esac
    echo "- **会话**：${host:-$s}（$s）→ $d:${p:-?}（$kind），累计 $(( b / 1048576 )) MB"
  done
fi
exit 0
