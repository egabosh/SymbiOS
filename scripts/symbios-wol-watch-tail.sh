#!/bin/bash
# SymbiOS - WoL trigger: tail the access log, send a magic packet when a
# sleeping target is requested.
#
# Usage: symbios-wol-watch-tail.sh <target>   (started via wol-tail@<target>.service)
#
# Two independent triggers, same rate limit:
#   1. Access-log tail: a request line for one of the target's patterns
#      wakes it. Reliable, but the line is written only when the request
#      COMPLETES - with the retry middleware on a woken-on-demand forward,
#      a held request can sit up to 600s before the line appears.
#   2. SYN-SENT watch: every 3s, list SYN-SENT sockets in the Traefik
#      network namespace. A dial to a sleeping backend's peer shows up
#      immediately, so the wake fires seconds after the request arrives,
#      not minutes. Retry forwards get a probe router (rendered by
#      traefik-proxy.yml when retry is on): GET / reaches the backend
#      only from clients inside the target's own /16 network (an
#      ipAllowList guard derived from the target), so health checks and
#      polls from elsewhere are rejected without a dial and never pollute
#      this signal.
#
# Everything referenced here - script, SSH key, access log - lives under
# /symbios, which may unlock late after a reboot. The watcher waits for
# those paths instead of failing at boot.

g_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -f /etc/bash/gaboshlib.include ]]
then
  . /etc/bash/gaboshlib.include
fi
source "${g_script_dir}/symbios-lib.sh"
source "${g_script_dir}/symbios-wol-common.sh"

function f_usage {
  cat << EOF
Usage: $(basename "$0") <target>

Tail the access log and send a Wake-on-LAN magic packet to <target> when a
request for one of its patterns arrives while the target is down.
EOF
}

if [[ -z "${1:-}" || "${1:-}" == "-h" || "${1:-}" == "--help" ]]
then
  f_usage
  exit 0
fi

WOL_NAME="$1"
f_wol_wait_ready "log"

g_echo_note "wol-tail for ${WOL_NAME}: watching ${WOL_LOG_PATH}"

# Shared wake decision for both triggers: config may change at runtime
# (WebUI apply), so re-read it per call; rate-limit to one check per 10
# seconds; skip when the target already answers ping. Returns 0 when the
# magic packet was sent.
function f_wol_try_wake {
  local f_reason="$1"
  f_wol_load_conf "${WOL_NAME}" || return 1
  if [[ "${WOL_WAKE_ENABLED}" != "true" ]]
  then
    return 1
  fi
  if [[ -f "${WOL_PINGFILE}" ]]
  then
    local f_age=$(( EPOCHSECONDS - $(cat "${WOL_PINGFILE}") ))
    if [[ "${f_age}" -lt 10 ]]
    then
      return 1
    fi
  fi
  echo "${EPOCHSECONDS}" > "${WOL_PINGFILE}"
  if ping -c1 -W2 "${WOL_WAKE_HOST}" &>/dev/null
  then
    return 1
  fi
  g_echo "WoL ${WOL_NAME} triggered by ${f_reason} (${WOL_WAKE_HOST} down)"
  f_wol_send
}

# Trigger 2: SYN-SENT watch in the Traefik network namespace. Runs in the
# background; the tail trigger below stays the foreground pipeline.
function f_wol_synsent_watch {
  local f_peers f_tpid f_line f_peer f_ip f_port
  while true
  do
    f_wol_load_conf "${WOL_NAME}" || { sleep 60; continue; }
    if [[ "${WOL_WAKE_ENABLED}" != "true" ]]
    then
      sleep 30
      continue
    fi
    # Backend peers of this target's patterns, resolved from the rendered
    # provider snippets (pattern -> Host rule -> backend URL).
    f_peers="$(f_wol_backend_peers)"
    if [[ -z "${f_peers}" ]]
    then
      sleep 30
      continue
    fi
    f_tpid="$(docker inspect -f '{{.State.Pid}}' symbios-base-traefik 2>/dev/null)"
    if [[ -z "${f_tpid}" ]]
    then
      sleep 30
      continue
    fi
    f_line="$(nsenter -t "${f_tpid}" -n ss -tn state syn-sent 2>/dev/null | tail -n +2)"
    if [[ -n "${f_line}" ]]
    then
      # ss columns with the state filter: Recv-Q Send-Q Local Peer. The
      # peer is field 4; the FIRST colon sits in the local address, so the
      # IP must be cut at the LAST colon (also correct for IPv6 brackets).
      while read -r _ _ _ f_peer
      do
        f_ip="${f_peer%:*}"
        f_port="${f_peer##*:}"
        if grep -qxF "${f_ip}:${f_port}" <<< "${f_peers}"
        then
          f_wol_try_wake "SYN-SENT to ${f_peer}" && break
        fi
      done <<< "${f_line}"
    fi
    sleep 3
  done
}

f_wol_synsent_watch &

# All greps need --line-buffered: stdout to a pipe is block-buffered by
# default, so rare matches would sit in a grep's 4K buffer for hours and
# the wake trigger would arrive far too late (or never).
#
# The third grep drops scanner probe paths (same WOL_PROBE_RE list as the
# idle side): web scanners must not wake a sleeping target. No status
# filter here on purpose - a sleeping target answers every request with
# 502, and that 502 is exactly the wake signal.
exec tail -F "${WOL_LOG_PATH}" 2>/dev/null \
  | grep -a --line-buffered -E "${WOL_WAKE_RE}" \
  | grep --line-buffered -v '"RequestPath":"/"' \
  | grep -a --line-buffered -vE "\"RequestPath\":\"[^\"]*(${WOL_PROBE_RE})" \
  | while read -r f_line
  do
    f_host="$(echo "${f_line}" | sed 's/.*"RequestAddr":"\([^"]*\)".*/\1/')"
    f_wol_try_wake "${f_host}"
  done