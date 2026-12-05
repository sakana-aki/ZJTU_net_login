#!/bin/sh
# Classify every node in a running mihomo instance via its delay API.
# The delay API performs a real protocol/TLS handshake through the node,
# so TCP-only reachability is not mistaken for a working tunnel.
# Usage: probe_delay.sh [host:port] [timeout_ms] [test_url]
CTL=${1:-127.0.0.1:19090}
TIMEOUT=${2:-5000}
URL=${3:-https://www.google.com/generate_204}
PAR=${PAR:-4}
TRIES=${TRIES:-2}

J=/tmp/np_proxies.json
N=/tmp/np_names.txt
R=/tmp/np_results.tsv

curl -s -m 10 "http://$CTL/proxies" -o "$J" || { echo "controller unreachable at $CTL" >&2; exit 1; }
[ -s "$J" ] || { echo "empty /proxies response" >&2; exit 1; }

jq -r '
  .proxies | to_entries[]
  | select(.value.type as $t
           | (["Selector","URLTest","Fallback","LoadBalance","Relay","Direct",
               "Reject","RejectDrop","Compatible","Pass","PassRule","Dns"]
              | index($t)) | not)
  | .key' "$J" > "$N" || exit 1

[ -s "$N" ] || { echo "no proxy nodes found" >&2; exit 1; }

UQ=$(jq -rn --arg u "$URL" '$u|@uri')

probe_one() {
  n=$1
  q=$(jq -rn --arg s "$n" '$s|@uri')
  try=1
  while [ "$try" -le "$TRIES" ]; do
    out=$(curl -s -m $((TIMEOUT/1000 + 15)) -w "\n%{http_code}" \
          "http://$CTL/proxies/$q/delay?timeout=$TIMEOUT&url=$UQ")
    code=$(printf "%s" "$out" | tail -n1)
    body=$(printf "%s" "$out" | sed "\$d")
    d=$(printf "%s" "$body" | jq -r ".delay // empty" 2>/dev/null)
    [ -n "$d" ] && break
    try=$((try + 1))
  done
  if [ -n "$d" ]; then
    printf "%s\t%s\t%s\n" "$n" "$code" "$d" >> "$R"
  else
    printf "%s\t%s\t%s\n" "$n" "$code" "$(printf "%s" "$body" | tr "\n\t" "  " | cut -c1-120)" >> "$R"
  fi
}

: > "$R"
rm -f /tmp/np_part_*
awk -v p="$PAR" '{print > ("/tmp/np_part_" (NR % p))}' "$N"
for f in /tmp/np_part_*; do
  ( while IFS= read -r name; do probe_one "$name"; done < "$f" ) &
done
wait

sort -t "$(printf '\t')" -k3,3n "$R" | while IFS="$(printf '\t')" read -r name code val; do
  type=$(jq -r --arg n "$name" '.proxies[$n].type // "?"' "$J")
  printf "%s\t%s\t%s\t%s\n" "$name" "$type" "$code" "$val"
done

ok=$(awk -F '\t' '$2==200 && $3 ~ /^[0-9]+$/ {c++} END{print c+0}' "$R")
total=$(wc -l < "$R")
echo "--- $ok/$total reachable via current path ---" >&2
