#!/bin/sh
# NP_POLICY 通知：钉钉自定义机器人 / 通用 webhook / 可选 msmtp 邮件
# 用法：np_notify.sh <标题> <正文>
# 配置：/etc/openclash/np/np_notify.conf（600，root）
CONF=/etc/openclash/np/np_notify.conf
[ -f "$CONF" ] && . "$CONF"

TITLE=${1:-Apollo}
MSG=${2:-}
[ -n "$MSG" ] || exit 0
[ -n "$TITLE$MSG" ] || exit 0

LOG=/var/log/np_notify.log
ts_h=$(date '+%Y-%m-%d %H:%M:%S')
echo "$ts_h | $TITLE | $(printf '%s' "$MSG" | tr '\n' ' ')" >>"$LOG"
if [ -f "$LOG" ] && [ "$(wc -c <"$LOG")" -gt 131072 ]; then
  tail -c 65536 "$LOG" >"$LOG.tmp" && mv "$LOG.tmp" "$LOG"
fi

# 30 分钟内相同内容只发一次（剔除时间戳行后再算哈希，避免秒级时间使去重失效；
# 且只在至少一个渠道发送成功后才写入 LAST，防止断网瞬间发送失败把重试吞掉）
NORM_MSG=$(printf '%s\n' "$MSG" | sed '/^- \*\*时间\*\*：/d; /^时间：/d')
H=$(printf '%s\n%s' "$TITLE" "$NORM_MSG" | md5sum | cut -d' ' -f1)
LAST=${NP_NOTIFY_LAST:-/var/run/np_notify.last}
if [ -f "$LAST" ]; then
  read -r lh lt <"$LAST"
  if [ "$lh" = "$H" ] && [ $(( $(date +%s) - lt )) -lt 1800 ]; then
    exit 0
  fi
fi

sent=0
CONTENT=$TITLE
[ -n "$MSG" ] && CONTENT="$TITLE
$MSG"
if [ -n "$DINGTALK_KEYWORD" ] && ! printf '%s' "$CONTENT" | grep -q "$DINGTALK_KEYWORD"; then
  CONTENT="$DINGTALK_KEYWORD
$CONTENT"
fi

# 钉钉用 markdown：标题 + 字段化列表，手机上一眼能看清
MD="### $TITLE"
[ -n "$MSG" ] && MD="$MD
$MSG"
if [ -n "$DINGTALK_KEYWORD" ] && ! printf '%s' "$MD" | grep -q "$DINGTALK_KEYWORD"; then
  MD="$DINGTALK_KEYWORD

$MD"
fi

# --- 钉钉 ---------------------------------------------------------------------
if [ -n "$DINGTALK_WEBHOOK" ]; then
  body=$(jq -n --arg t "$TITLE" --arg c "$MD" '{msgtype:"markdown",markdown:{title:$t,text:$c}}' 2>/dev/null)
  _try=1
  _max_try=${NP_NOTIFY_RETRIES:-2}
  _retry_sleep=${NP_NOTIFY_RETRY_SLEEP:-5}
  while [ "$_try" -le "$_max_try" ]; do
    url="$DINGTALK_WEBHOOK"
    if [ -n "$DINGTALK_SECRET" ]; then
      tms=$(date +%s)000
      raw=$(printf '%s\n%s' "$tms" "$DINGTALK_SECRET" | openssl dgst -sha256 -hmac "$DINGTALK_SECRET" -binary | openssl base64 -A)
      enc=$(jq -rn --arg s "$raw" '$s|@uri' 2>/dev/null)
      [ -z "$enc" ] && enc=$(printf '%s' "$raw" | sed 's/+/%2B/g; s|/|%2F|g; s/=/%3D/g')
      url="${url}&timestamp=${tms}&sign=${enc}"
    fi
    resp=$(curl -s -m 10 -H 'Content-Type: application/json' -d "$body" "$url" 2>/dev/null)
    ec=$(printf '%s' "$resp" | jq -r '.errcode // "?"' 2>/dev/null)
    if [ "$ec" = 0 ]; then
      sent=1
      echo "$ts_h | dingtalk ok errcode=0" >>"$LOG"
      break
    fi
    em=$(printf '%s' "$resp" | jq -r '.errmsg // ""' 2>/dev/null)
    if [ "$_try" -lt "$_max_try" ] && { [ -z "$ec" ] || [ "$ec" = "?" ]; }; then
      sleep "$_retry_sleep"
      _try=$((_try + 1))
      continue
    fi
    logger -t np_notify "dingtalk failed: $ec $em"
    echo "$ts_h | dingtalk FAIL errcode=${ec:-?} ${em:-}" >>"$LOG"
    break
  done
fi

# --- 通用 webhook（POST {"title","text"}）-------------------------------------
if [ -n "$GENERIC_WEBHOOK" ]; then
  body=$(jq -n --arg t "$TITLE" --arg m "$MSG" '{title:$t,text:$m}' 2>/dev/null)
  curl -s -m 10 -H 'Content-Type: application/json' -d "$body" "$GENERIC_WEBHOOK" >/dev/null 2>&1 && sent=1
fi

# --- 邮件（优先 msmtp；否则用固件预装的 ssmtp/sendmail）----------------------
if [ -n "$MAIL_TO" ] && ! command -v msmtp >/dev/null 2>&1 && command -v sendmail >/dev/null 2>&1; then
  printf 'To: %s\nFrom: %s\nSubject: [Apollo] %s\n\n%s\n' \
    "$MAIL_TO" "${MAIL_FROM:-apollo@localhost}" "$TITLE" "$MSG" | sendmail -t >/dev/null 2>&1 && sent=1
fi
if [ -n "$MAIL_TO" ] && command -v msmtp >/dev/null 2>&1; then
  if [ -n "$MSMTP_CONF" ]; then
    printf 'Subject: [Apollo] %s\nFrom: %s\nTo: %s\n\n%s\n' \
      "$TITLE" "${MAIL_FROM:-apollo@localhost}" "$MAIL_TO" "$MSG" | msmtp -C "$MSMTP_CONF" "$MAIL_TO" >/dev/null 2>&1 && sent=1
  else
    printf 'Subject: [Apollo] %s\nFrom: %s\nTo: %s\n\n%s\n' \
      "$TITLE" "${MAIL_FROM:-apollo@localhost}" "$MAIL_TO" "$MSG" | msmtp "$MAIL_TO" >/dev/null 2>&1 && sent=1
  fi
fi

if [ "$sent" = 1 ]; then
  printf '%s %s\n' "$H" "$(date +%s)" >"$LAST"
else
  logger -t np_notify "notification not delivered ($TITLE)"
fi
exit 0
