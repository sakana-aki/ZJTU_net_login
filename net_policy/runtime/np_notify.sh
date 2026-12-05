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

# 30 分钟内相同内容只发一次
H=$(printf '%s\n%s' "$TITLE" "$MSG" | md5sum | cut -d' ' -f1)
LAST=/var/run/np_notify.last
if [ -f "$LAST" ]; then
  read -r lh lt <"$LAST"
  if [ "$lh" = "$H" ] && [ $(( $(date +%s) - lt )) -lt 1800 ]; then
    exit 0
  fi
fi
printf '%s %s\n' "$H" "$(date +%s)" >"$LAST"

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
  url="$DINGTALK_WEBHOOK"
  if [ -n "$DINGTALK_SECRET" ]; then
    tms=$(date +%s)000
    raw=$(printf '%s\n%s' "$tms" "$DINGTALK_SECRET" | openssl dgst -sha256 -hmac "$DINGTALK_SECRET" -binary | openssl base64 -A)
    enc=$(jq -rn --arg s "$raw" '$s|@uri' 2>/dev/null)
    [ -z "$enc" ] && enc=$(printf '%s' "$raw" | sed 's/+/%2B/g; s|/|%2F|g; s/=/%3D/g')
    url="${url}&timestamp=${tms}&sign=${enc}"
  fi
  body=$(jq -n --arg t "$TITLE" --arg c "$MD" '{msgtype:"markdown",markdown:{title:$t,text:$c}}' 2>/dev/null)
  resp=$(curl -s -m 10 -H 'Content-Type: application/json' -d "$body" "$url" 2>/dev/null)
  ec=$(printf '%s' "$resp" | jq -r '.errcode // "?"' 2>/dev/null)
  if [ "$ec" = 0 ]; then
    sent=1
    echo "$ts_h | dingtalk ok errcode=0" >>"$LOG"
  else
    em=$(printf '%s' "$resp" | jq -r '.errmsg // ""' 2>/dev/null)
    logger -t np_notify "dingtalk failed: $ec $em"
    echo "$ts_h | dingtalk FAIL errcode=${ec:-?} ${em:-}" >>"$LOG"
  fi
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

[ "$sent" = 1 ] || logger -t np_notify "no notification channel configured ($TITLE)"
exit 0
