#!/bin/bash
# Copyright (c) 2026, Oliver Bohlen
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program.  If not, see <https://www.gnu.org/licenses/>.

function f_usage {
  cat << EOF
Usage: $(basename "$0")

SymbiOS deSEC GUA change monitor. Long-running daemon (symbios-dedyn-monitor
.service) that watches the host's stable IPv6 GUA and runs dedyn.sh as soon as
it changes, instead of waiting for the next */15 cron tick. A PPPoE reconnect
rotates the delegated prefix and with it the published AAAA record; this daemon
propagates that within seconds. The cron fallback still covers everything the
daemon cannot see (IPv4 behind NAT, daemon downtime).

No arguments. Runs until stopped; logs to the systemd journal.

Options:
  -h, --help          Show this help and exit
EOF
}

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]
then
  f_usage
  exit 0
fi

# Source gaboshlib for utility functions
. /etc/bash/gaboshlib.include
g_symbios_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$g_symbios_dir/symbios-lib.sh"
f_no_args "$@"

# Tunables: check interval and debounce window. The debounce re-reads the GUA
# after a change so DAD/tentative transitions and prefix swaps (old address
# deprecated while the new one arrives) cannot trigger a run on a half state.
g_monitor_interval=10
g_monitor_debounce=20
g_monitor_state="/run/symbios-dedyn-monitor.state"

# Skip silently when DDNS is not used on this host (same guard as dedyn.sh:
# self-managed hosts have no ddns_apikey, and a failed lookup would notify).
dedynhosts="$(f_symbios_var ddns_host '')"
if [[ "$(f_symbios_var dns_mode '')" == "self-managed" || -z "${dedynhosts}" ]]
then
  exit 0
fi

# Current stable GUA: the default-route interface's global address without a
# temporary/deprecated/tentative/dadfailed/optimistic flag (GUA = first hex
# digit 2 or 3, i.e. 2000::/3). KEEP IN SYNC with the filter in dedyn.sh -
# both must agree on what "the" stable address is. Prints nothing when no
# stable GUA exists yet (e.g. right after boot, before the first RA).
function f_current_gua {
  local f_uplink
  f_uplink=$(ip -6 route show default 2>/dev/null | awk '{for (i = 1; i <= NF; i++) if ($i == "dev") {print $(i+1); exit}}')
  [[ -z "${f_uplink}" ]] && return 0
  # Field layout of `ip -6 -o addr`: 1=idx: 2=dev 3=inet6 4=addr/plen, flags from $7.
  ip -6 -o addr show dev "${f_uplink}" scope global 2>/dev/null | awk '
    $4 ~ /^[23]/ {
      skip = 0
      for (i = 7; i <= NF; i++)
        if ($i == "temporary" || $i == "deprecated" || $i == "tentative" || $i == "dadfailed" || $i == "optimistic")
          skip = 1
      if (!skip) {split($4, a, "/"); print a[1]; exit}
    }'
}

# First observation: record the stamp without triggering. A change that
# happened while the daemon was down (or before boot) is picked up by the
# */15 cron fallback; triggering here would race the boot sequence. The stamp
# lives in /run, so it only survives a service restart, not a reboot.
g_prev=""
g_first=1
if [[ -s "${g_monitor_state}" ]]
then
  g_prev="$(<"${g_monitor_state}")"
  g_first=0
fi

g_echo_note "dedyn GUA monitor started (interval ${g_monitor_interval}s, debounce ${g_monitor_debounce}s)"

while true
do
  g_cur="$(f_current_gua)"
  # Empty means no stable GUA right now (boot, DAD, prefix swap): nothing to
  # compare, keep the previous stamp and wait for the next tick.
  if [[ -n "${g_cur}" && "${g_cur}" != "${g_prev}" ]]
  then
    if [[ "${g_first}" == "1" ]]
    then
      echo "${g_cur}" > "${g_monitor_state}"
      g_prev="${g_cur}"
      g_first=0
      g_echo_note "Recorded initial GUA ${g_cur} (no trigger on first observation)"
    else
      g_echo_note "Stable GUA changed: ${g_prev:-<none>} -> ${g_cur}, debouncing ${g_monitor_debounce}s"
      sleep "${g_monitor_debounce}"
      # Re-read after the debounce window: only a still-different, stable value
      # triggers a run (guards against flapping and half-applied prefixes).
      g_cur="$(f_current_gua)"
      if [[ -n "${g_cur}" && "${g_cur}" != "${g_prev}" ]]
      then
        echo "${g_cur}" > "${g_monitor_state}"
        g_prev="${g_cur}"
        g_echo_note "Running dedyn.sh for new GUA ${g_cur}"
        # dedyn.sh re-detects the address, checks the zone via the API and only
        # writes when a record is actually stale; its own lockfile makes a
        # collision with a concurrent cron run harmless (the second instance
        # exits). A failed run is retried by the */15 cron fallback.
        dedyn.sh || g_echo_warn "dedyn.sh run after GUA change failed (rc=$?), cron fallback will retry"
      fi
    fi
  fi
  # NOTE: g_prev deliberately keeps the last known GUA when the current one is
  # empty (interface down, DAD in progress). Clearing it would make the next
  # appearance of the SAME address look like a change and trigger a pointless
  # run; keeping it means only a genuinely different value triggers.
  sleep "${g_monitor_interval}"
done