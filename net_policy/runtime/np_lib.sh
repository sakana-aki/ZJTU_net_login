#!/bin/sh
# NP_POLICY shared helpers.  Sourced by the runtime scripts (root).
# POSIX sh / busybox ash only: no arrays, no bashisms.
#
# Why this file exists:
#   OpenClash has two different firewall layouts:
#     fake-ip / redir-host      -> nat chain `openclash` (+ PREROUTING jump)
#     fake-ip-tun / redir-host-tun -> NO nat chain; utun + mangle chain `openclash`
#     *-mix                     -> nat chain exists (en_mode_tun=2)
#   Every watchdog/verifier must ask np_chain_ok instead of assuming the nat
#   chain, otherwise TUN mode looks like "rules missing" and gets reloaded
#   every minute.

np_en_mode() { uci -q get openclash.config.en_mode 2>/dev/null; }

# TUN-only modes.  "-mix" deliberately keeps the nat chain and must NOT match.
np_is_tun() {
  case "$(np_en_mode)" in
    *-tun) return 0 ;;
  esac
  return 1
}

np_is_fw4() { [ -n "$(command -v fw4 2>/dev/null)" ]; }

np_openclash_busy() {
  ps w 2>/dev/null | grep -q '/etc/init.d/[o]penclash'
}

# 0 = proxy firewall plumbing for the current mode is present.
np_chain_ok() {
  if np_is_tun; then
    ip link show utun >/dev/null 2>&1 || return 1
    ip route show table 354 2>/dev/null | grep -q '^default dev utun' || return 1
    ip rule show 2>/dev/null | grep -q 'fwmark 0x162' || return 1
    if np_is_fw4; then
      nft list chain inet fw4 openclash_mangle >/dev/null 2>&1 || return 1
    else
      iptables -w 2 -t mangle -S PREROUTING 2>/dev/null | grep -q -- '-j openclash' || return 1
    fi
    return 0
  fi
  if np_is_fw4; then
    nft list chain inet fw4 openclash >/dev/null 2>&1 || return 1
  else
    iptables -w 2 -t nat -S PREROUTING 2>/dev/null | grep -q -- '-j openclash' || return 1
  fi
  return 0
}

# 3 attempts: xtables lock contention (rc=4, empty output) must not be
# mistaken for a missing chain.  Prefix variables to avoid clobbering callers.
np_chain_ok_retry() {
  _np_i=0
  while [ "$_np_i" -lt 3 ]; do
    np_chain_ok && return 0
    _np_i=$((_np_i + 1))
    [ "$_np_i" -lt 3 ] && sleep 1
  done
  return 1
}

# np_chain_wait <seconds> [up|down]
np_chain_wait() {
  _np_limit=${1:-60}
  _np_want=${2:-up}
  _np_i=0
  while [ "$_np_i" -lt "$_np_limit" ]; do
    if [ "$_np_want" = down ]; then
      np_chain_ok || return 0
    else
      np_chain_ok && return 0
    fi
    _np_i=$((_np_i + 1))
    sleep 1
  done
  [ "$_np_want" = down ] && return 0
  return 1
}

# 0 = the china_ip_route RETURN rule is present (domestic traffic goes direct).
# In TUN mode it lives in the mangle chain; otherwise in the nat chain.
np_china_route_return() {
  if np_is_tun; then
    if np_is_fw4; then
      nft list chain inet fw4 openclash_mangle 2>/dev/null | grep -q '@china_ip_route'
    else
      iptables -w 2 -t mangle -S openclash 2>/dev/null | grep -q -- '--match-set china_ip_route dst'
    fi
  else
    if np_is_fw4; then
      nft list chain inet fw4 openclash 2>/dev/null | grep -q '@china_ip_route'
    else
      iptables -w 2 -t nat -S openclash 2>/dev/null | grep -q -- '--match-set china_ip_route dst'
    fi
  fi
}
