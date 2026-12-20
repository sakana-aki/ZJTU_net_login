#!/bin/sh
# NP_POLICY: classify node endpoints by wan1 reachability.
# A node that cannot complete a real protocol handshake over the wan1
# default route is recorded in /etc/openclash/np_eth2_nodes.txt so the
# overwrite hook binds it to eth2 (LTE). Requires root.
umask 077
NP_DIR=/usr/share/openclash/np
. "$NP_DIR/np_lib.sh" 2>/dev/null || true
STATE=/etc/openclash/np_eth2_nodes.txt
LOCK=/var/run/np_probe.lock
CORE=/etc/openclash/core/clash_meta
TMP=/tmp/np_probe

SRC=$(uci -q get openclash.config.config_path)
[ -f "$SRC" ] || { echo "np_probe: no source config ($SRC)" >&2; exit 1; }
WANDEV=$(uci -q get network.wan.device 2>/dev/null)
WANDEV=${WANDEV:-eth0}

if ! mkdir "$LOCK" 2>/dev/null; then
  lock_ts=$(date -r "$LOCK" +%s 2>/dev/null) || { echo "np_probe: lock contention, try again" >&2; exit 1; }
  age=$(( $(date +%s) - lock_ts ))
  if [ "$age" -gt 900 ]; then
    rm -rf "$LOCK"
    mkdir "$LOCK" 2>/dev/null || exit 1
  else
    echo "np_probe: another probe is running" >&2
    exit 1
  fi
fi
CORE_PID=
cleanup() {
  # 防止信号重入：HUP/TERM 连发时只清理一次。
  trap - EXIT INT TERM HUP
  [ -n "$CORE_PID" ] && kill "$CORE_PID" 2>/dev/null
  rm -rf "$TMP" /tmp/np_proxies.json /tmp/np_names.txt /tmp/np_results.tsv /tmp/np_part_*
  rm -rf "$LOCK"
}
# HUP 必须处理且显式退出：POSIX sh 中非 EXIT trap 不 exit 会继续执行后续代码。
trap 'cleanup' EXIT
trap 'cleanup; exit 129' HUP
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

rm -rf "$TMP"
mkdir -p "$TMP"

# 探测必须显式绑定 wan1 设备，而不是跟随默认路由：默认路由一旦被切到
# eth2（kmwan 误判/校园网链路故障），不绑定就会把“经 LTE 可达”误判成
# “wan1 可达”，节点分类全部失真。wan1 真不通时所有节点判失败，正是
# 期望的回退行为。
ruby "$NP_DIR/genconfig.rb" "$SRC" "$TMP/config.yaml" 17899 19090 17853 "$WANDEV" || exit 1
"$CORE" -t -d "$TMP" -f "$TMP/config.yaml" >"$TMP/test.log" 2>&1 || {
  echo "np_probe: generated config failed the test" >&2
  exit 1
}

"$CORE" -d "$TMP" -f "$TMP/config.yaml" >"$TMP/core.log" 2>&1 &
CORE_PID=$!

i=0
while [ "$i" -lt 30 ]; do
  n=$(curl -s -m 5 http://127.0.0.1:19090/proxies 2>/dev/null | jq '.proxies | length' 2>/dev/null || echo 0)
  [ "${n:-0}" -gt 0 ] && break
  i=$((i + 1))
  sleep 1
done
if [ "${n:-0}" -le 0 ]; then
  echo "np_probe: probe core did not expose any proxy" >&2
  exit 1
fi

# PAR=8, TRIES=2, 5s timeout：即使全灭场景也能把 ~50 个节点的探测压到 ~1 分钟内，
# 同时仍保留二次重试以过滤单次握手抖动。
PAR=${NP_PROBE_PAR:-8} TRIES=${NP_PROBE_TRIES:-2} sh "$NP_DIR/delay.sh" 127.0.0.1:19090 "${NP_PROBE_TIMEOUT:-5000}" >"$TMP/results.tsv" 2>"$TMP/summary"
total=$(wc -l < "$TMP/results.tsv")
[ "$total" -gt 0 ] || { echo "np_probe: no probe results" >&2; exit 1; }
expected=$(jq -r '
  [.proxies[] | select(.type as $t
     | (["Selector","URLTest","Fallback","LoadBalance","Relay","Direct",
         "Reject","RejectDrop","Compatible","Pass","PassRule","Dns"]
        | index($t)) | not)] | length' /tmp/np_proxies.json 2>/dev/null)
if [ -n "$expected" ] && [ "$total" -lt "$expected" ]; then
  echo "np_probe: incomplete results ($total/$expected), keeping previous map" >&2
  exit 1
fi

awk -F '\t' '$3 != 200 {print $1}' "$TMP/results.tsv" | sort > "$TMP/new.txt"

changed=0
if [ -f "$STATE" ]; then
  sort "$STATE" > "$TMP/old.txt"
  cmp -s "$TMP/new.txt" "$TMP/old.txt" || changed=1
else
  changed=1
fi
cp "$TMP/new.txt" "$STATE"
touch "$STATE"

eth2_cnt=$(wc -l < "$STATE")
echo "np_probe: total=$total eth2=$eth2_cnt changed=$changed"
cat "$TMP/summary" >&2

# 记录 wan1 正常时的连续全灭次数，供 np_watchdog 退避复测间隔，避免每 3 小时空跑
STREAK_FILE=/var/run/np_probe_all_eth2
if [ "$eth2_cnt" -ge "$total" ]; then
  wmode=wan1
  [ -f /var/run/np_wan.state ] && wmode=$(sed -n 's/^MODE=//p' /var/run/np_wan.state | head -n1)
  car=$(cat "/sys/class/net/$WANDEV/carrier" 2>/dev/null)
  if [ "${wmode:-wan1}" = "wan1" ] && [ "${car:-1}" = "1" ]; then
    prev=$(cat "$STREAK_FILE" 2>/dev/null)
    echo $(( ${prev:-0} + 1 )) > "$STREAK_FILE"
  fi
else
  rm -f "$STREAK_FILE"
fi

if [ "$changed" = 1 ] && [ "$(uci -q get openclash.config.enable)" = 1 ] && pidof clash >/dev/null 2>&1; then
  # /tmp/openclash.change makes the init script skip config regeneration,
  # so bump the hook mtime to force a full rebuild.
  touch /etc/openclash/custom/openclash_custom_overwrite.sh
  /etc/init.d/openclash restart >/dev/null 2>&1
  if type np_chain_wait >/dev/null 2>&1; then
    # fake-ip/redir wait for the nat chain; TUN waits for utun + mangle chain.
    np_chain_wait 60 up || /etc/init.d/openclash reload manual >/dev/null 2>&1 || true
  else
    # Fallback for an older deployment that predates np_lib.sh.
    i=0
    while [ "$i" -lt 60 ]; do
      iptables -t nat -S PREROUTING 2>/dev/null | grep -q -- '-j openclash' && break
      i=$((i + 1))
      sleep 1
    done
    # fw3 reload races can wipe the chain right after a restart
    iptables -t nat -S PREROUTING 2>/dev/null | grep -q -- '-j openclash' || \
      /etc/init.d/openclash reload manual >/dev/null 2>&1 || true
  fi
  # restart regenerates the runtime config; re-stamp the map so the watchdog
  # does not treat that newer config as a reason to probe again.
  touch "$STATE"
  echo "np_probe: applied new egress map"
  [ -x "$NP_DIR/np_notify.sh" ] && "$NP_DIR/np_notify.sh" "[Apollo] 节点分流已更新" \
    "按 wan1 可达性重新分类：$total 个节点中 $(wc -l < "$STATE") 个绑定 eth2，其余走 wan1。
时间：$(date '+%Y-%m-%d %H:%M')" >/dev/null 2>&1
fi
