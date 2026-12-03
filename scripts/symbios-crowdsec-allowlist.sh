#!/bin/bash
# SymbiOS - CrowdSec allowlist reconciler for local network ranges.
#
# Banning a local address breaks legitimate access: LAN clients reach the
# public hostnames through the router hairpin and arrive at the engine as
# the router's delegated address, which no static whitelist covers. This
# script keeps one LAPI allowlist ("local-lan") in sync with the desired set:
#   - the private IPv4 ranges (RFC 1918) and the ULA range fc00::/7, plus
#   - every IPv6 prefix the routers announce via RA (the delegated LAN pool).
# The delegated pool can change at any time (ISP change), so each run
# re-reads the RA routes. A rotated-out prefix is not removed right away:
# the router and hosts keep using old addresses for a while after the
# rotation, so the entry gets a grace-period expiration instead and is only
# dropped once the engine has let it expire. Runs every five minutes from
# cron, guarded like the other /symbios jobs.

g_script_name="$(basename "$0")"

if [[ -f /etc/bash/gaboshlib.include ]]
then
  . /etc/bash/gaboshlib.include
fi

function f_usage {
  cat << EOF
Usage: ${g_script_name} [-h | --help] [reconcile | status]

Keep the CrowdSec "local-lan" allowlist in sync with the local network
ranges so hairpinned LAN traffic is never banned.

Commands:
   reconcile   Reconcile the allowlist (default). Creates it when missing,
               adds ranges that are not listed yet and gives entries that
               fell out of the desired set (for example a delegated IPv6
               prefix after an ISP change) a grace-period expiration
               instead of removing them right away.
   status      Show the current allowlist and the detected RA-announced
               prefixes without changing anything.

Desired set: 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, fc00::/7 plus every
globally routable IPv6 prefix announced by the routers via RA (ip -6 route
show proto ra); ULA prefixes are already covered by fc00::/7.

The engine container is the authoritative allowlist store; docker exec keeps
this free of Local API machine credentials. An unreachable engine changes
nothing and exits 1.

Output: one machine-readable token per run, crowdsec-allowlist-changed or
crowdsec-allowlist-unchanged (reconcile only).

Exit codes:
   0  success (also when nothing changed)
   2  usage error
   1  technical error (engine unreachable, cscli call failed)
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]
then
  f_usage
  exit 0
fi

g_cmd="${1:-reconcile}"
if [[ "${g_cmd}" != "reconcile" && "${g_cmd}" != "status" ]]
then
  f_usage >&2
  exit 2
fi

g_engine_container="symbios-base-crowdsec"
g_allowlist_name="local-lan"
g_allowlist_description="SymbiOS managed: local network ranges, hairpinned LAN traffic must never be banned"
# Grace period for a rotated-out delegated prefix: the router and hosts keep
# using old addresses after an RA rotation, so the entry must stay effective
# until that transition has settled.
g_stale_grace="72h"

# Static private ranges that must never be banned. The RA-announced prefixes
# are added on top; a ULA prefix announced via RA overlaps fc00::/7, which is
# harmless (the allowlist is a plain match set).
g_static_ranges=( "10.0.0.0/8" "172.16.0.0/12" "192.168.0.0/16" "fc00::/7" )

# RA-announced on-link prefixes are the delegated LAN pools. The default
# route line starts with "default", so only lines whose first field is an
# IPv6 CIDR survive the filter. ULA prefixes (fc/fd first hextet) are
# dropped: the static fc00::/7 entry already covers them, and keeping them
# would only add redundant entries plus grace churn on a ULA rotation.
function f_ra_prefixes {
  ip -6 route show proto ra 2>/dev/null | awk '{print $1}' \
    | grep -E '^[0-9a-fA-F:]+/' | grep -Ev '^f[cd]' || true
}

# Desired set for the allowlist, one CIDR per line.
function f_desired_entries {
  printf '%s\n' "${g_static_ranges[@]}"
  f_ra_prefixes
}

# cscli wrapper bound to the engine container; a failed call must be visible
# so the caller aborts instead of reporting success.
function f_cscli {
  docker exec "${g_engine_container}" cscli "$@"
}

# Fetch the allowlist store once; every other step derives from this JSON so
# one run costs exactly one list call plus the actual mutations.
function f_fetch_allowlists {
  local f_json
  if ! f_json="$(f_cscli allowlists list -o json)"
  then
    return 1
  fi
  printf '%s\n' "${f_json}"
}

# Entries of the managed allowlist as "value<TAB>expiration" lines; an empty
# result means the allowlist does not exist yet.
function f_allowlist_entries {
  local f_json="$1"
  jq -r --arg name "${g_allowlist_name}" '
    [ .[]? | select(.name == $name) | .items[]? | "\(.value)\t\(.expiration // "")" ] | .[]
  ' <<< "${f_json}" 2>/dev/null || true
}

# CrowdSec reports a missing expiration as the Go zero time.
function f_has_expiration {
  [[ -n "$1" && "$1" != "0001-"* ]]
}

function f_reconcile {
  local f_json f_entry f_exp f_changed=0
  local -a f_desired=()
  declare -A f_current=()

  # Current desired set from the static ranges plus the live RA prefixes.
  mapfile -t f_desired < <(f_desired_entries | grep -v '^[[:space:]]*$' | sort -u || true)

  if ! f_json="$(f_fetch_allowlists)"
  then
    g_echo_error "crowdsec engine not reachable, keeping current allowlist"
    return 1
  fi

  while IFS=$'\t' read -r f_entry f_exp
  do
    [[ -z "${f_entry}" ]] && continue
    f_current["${f_entry}"]="${f_exp:-}"
  done < <(f_allowlist_entries "${f_json}")

  # Create the allowlist when it does not exist yet (first run or after a
  # manual delete); an existing but empty allowlist must not be recreated.
  if ! jq -e --arg name "${g_allowlist_name}" 'any(.[]?; .name == $name)' <<< "${f_json}" >/dev/null
  then
    if ! f_cscli allowlists create "${g_allowlist_name}" -d "${g_allowlist_description}" >/dev/null
    then
      g_echo_error "cannot create allowlist ${g_allowlist_name}"
      return 1
    fi
    g_echo_note "created allowlist ${g_allowlist_name}"
    f_changed=1
  fi

  # Add every desired entry that is not listed yet. One call per entry keeps
  # the comment specific; a failed add stays pending for the next run because
  # the desired set is recomputed from the live state on every tick. An entry
  # that came back into the desired set while still carrying its grace
  # expiration is normalized to permanent so it cannot expire underneath an
  # active prefix.
  for f_entry in "${f_desired[@]}"
  do
    if [[ -n "${f_current["${f_entry}"]+x}" ]]
    then
      if f_has_expiration "${f_current["${f_entry}"]}"
      then
        f_cscli allowlists remove "${g_allowlist_name}" "${f_entry}" >/dev/null || { g_echo_error "cannot normalize ${f_entry}"; return 1; }
        f_cscli allowlists add "${g_allowlist_name}" "${f_entry}" -d "RA-announced delegated LAN prefix" >/dev/null || { g_echo_error "cannot re-add ${f_entry}"; return 1; }
        g_echo_note "normalized ${f_entry} (grace expired while active)"
        f_changed=1
      fi
      continue
    fi
    if [[ "${f_entry}" == "10.0.0.0/8" || "${f_entry}" == "172.16.0.0/12" || "${f_entry}" == "192.168.0.0/16" || "${f_entry}" == "fc00::/7" ]]
    then
      f_cscli allowlists add "${g_allowlist_name}" "${f_entry}" -d "private address range" >/dev/null || { g_echo_error "cannot add ${f_entry}"; return 1; }
    else
      f_cscli allowlists add "${g_allowlist_name}" "${f_entry}" -d "RA-announced delegated LAN prefix" >/dev/null || { g_echo_error "cannot add ${f_entry}"; return 1; }
    fi
    g_echo_note "added ${f_entry}"
    f_changed=1
  done

  # Entries that fell out of the desired set (rotated-out delegated prefixes)
  # keep protecting the transition window: instead of removing them right
  # away, give them a grace-period expiration. The engine drops an entry once
  # it expires; if the prefix comes back before that, the loop above normalizes
  # it to permanent again. Entries that already carry an expiration are left
  # alone so the clock is not reset on every tick.
  for f_entry in "${!f_current[@]}"
  do
    if printf '%s\n' "${f_desired[@]}" | grep -qxF "${f_entry}"
    then
      continue
    fi
    if f_has_expiration "${f_current["${f_entry}"]}"
    then
      continue
    fi
    f_cscli allowlists remove "${g_allowlist_name}" "${f_entry}" >/dev/null || { g_echo_error "cannot expire ${f_entry}"; return 1; }
    f_cscli allowlists add "${g_allowlist_name}" "${f_entry}" -e "${g_stale_grace}" -d "rotated-out delegated prefix, grace period" >/dev/null || { g_echo_error "cannot re-add ${f_entry}"; return 1; }
    g_echo_note "grace period set for stale entry ${f_entry}"
    f_changed=1
  done

  if (( f_changed > 0 ))
  then
    g_echo "crowdsec-allowlist-changed"
  else
    g_echo "crowdsec-allowlist-unchanged"
  fi
}

function f_status {
  local f_json f_entry f_exp

  g_echo "RA-announced prefixes:"
  while IFS= read -r f_entry
  do
    [[ -z "${f_entry}" ]] && continue
    g_echo "  ${f_entry}"
  done < <(f_ra_prefixes)

  if ! f_json="$(f_fetch_allowlists)"
  then
    g_echo_error "crowdsec engine not reachable"
    return 1
  fi
  while IFS=$'\t' read -r f_entry f_exp
  do
    [[ -z "${f_entry}" ]] && continue
    if f_has_expiration "${f_exp:-}"
    then
      g_echo "allowlist ${g_allowlist_name}: ${f_entry} (expires ${f_exp})"
    else
      g_echo "allowlist ${g_allowlist_name}: ${f_entry}"
    fi
  done < <(f_allowlist_entries "${f_json}")
}

case "${g_cmd}" in
  reconcile) f_reconcile ;;
  status)    f_status ;;
esac
