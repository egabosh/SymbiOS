#!/bin/bash
# SymbiOS - source restriction for LAN-only Docker published ports.
#
# Docker published ports bypass UFW: inbound traffic is DNATed in PREROUTING
# and forwarded through the DOCKER chains, so the source-restricted allow
# rules of firewall.yml never see it - a "LAN only" port ends up open to the
# whole internet (observed 2026-12 on jarvis: WebUI :8080 reachable from any
# public IP although ufw allowed private ranges only). The DOCKER-USER chain
# is the only hook Docker evaluates for every published packet, so the same
# restriction has to be enforced there.
#
# This script inserts, per LAN-only port and address family, a DROP rule for
# all sources outside the private ranges (RFC 1918 for IPv4, fc00::/7 for
# IPv6). Rules are identified by a fixed comment and only inserted when
# missing, so every run is idempotent. firewall.yml applies this on install
# and re-applies it via a five-minute cron: iptables does not persist across
# reboots (same self-heal pattern as the CrowdSec bouncer).

g_script_name="$(basename "$0")"

if [[ -f /etc/bash/gaboshlib.include ]]
then
  . /etc/bash/gaboshlib.include
fi

# symbios-lib.sh provides f_symbios_var (inventory reader) for the
# webui_emergency_lan_enabled gate. This script only runs post-mount
# (firewall.yml task + cron), never from a pre-mount context.
g_script_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")" )" && pwd)"
if [[ -r "${g_script_dir}/symbios-lib.sh" ]]
then
  . "${g_script_dir}/symbios-lib.sh"
fi

function f_usage {
  cat << EOF
Usage: ${g_script_name} [-h | --help] [apply | status]

Enforce source restrictions for LAN-only Docker published ports in the
DOCKER-USER chain (iptables + ip6tables).

Commands:
  apply    Insert the missing DROP rules (default). Idempotent: rules are
           identified by the comment "symbios lan-only <port>" and only
           added when absent. Creates the DOCKER-USER chains when Docker
           has not started yet on this host.
  status   Show the currently applied lan-only rules without changing
           anything.

Ports: 8010 (chromecats), 8080 (WebUI host-local break-glass) and 8082
       (WebUI LAN emergency). Keep this list in sync with the port publishes
       of base-services/symbios-ui.yml. Ports 8080/8082 are additionally
       gated by the inventory variable webui_emergency_lan_enabled (default
       true, toggled via Settings -> Security & Access -> Security): when it
       is false their rules are removed instead of applied, matching the
       missing LAN emergency publish in symbios-ui.yml.

Allowed sources per family: RFC 1918 (IPv4), fc00::/7 (IPv6); everything
else is dropped before Docker's own accept rules take effect.

Exit codes:
  0  success (also when nothing changed)
  2  usage error
  1  technical error (iptables command failed)
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]
then
  f_usage
  exit 0
fi

g_cmd="${1:-apply}"
if [[ "${g_cmd}" != "apply" && "${g_cmd}" != "status" ]]
then
  f_usage >&2
  exit 2
fi
if (( $# > 1 ))
then
  f_usage >&2
  exit 2
fi

# LAN-only ports and their rule comment; keep in sync with firewall.yml.
# 8010: chromecats break-glass.
# 8080: WebUI container listener used by the host-local break-glass publish
#        (127.0.0.1:8080 -> container:8080). Restricted to private source ranges
#        as defense in depth. Gated by webui_emergency_lan_enabled.
# 8082: WebUI LAN emergency listener (host-ip:8080 -> container:8082, password
#        required). Restricted to private source ranges; middleware additionally
#        blocks passwordless break-glass on this port. Gated by the same
#        variable as 8080 (both publishes belong to the emergency feature).
g_webui_ports=( "8080" "8082" )
g_lan_only_ports=( "8010" "8080" "8082" )
g_rule_comment_prefix="symbios lan-only"

# The WebUI emergency ports follow the inventory switch webui_emergency_lan_
# enabled; everything else is unconditional. Default true: an unset/empty or
# invalid value keeps the rules applied (fail-safe toward the default state).
g_webui_emergency_enabled="true"
if declare -F f_symbios_var >/dev/null
then
  g_webui_emergency_val="$(f_symbios_var webui_emergency_lan_enabled true)"
  case "${g_webui_emergency_val,,}" in
    false|0|no) g_webui_emergency_enabled="false" ;;
  esac
fi

# True when this port's rules are currently wanted (emergency feature on, or
# the port is unconditional).
function f_port_wanted {
  local f_port="$1"
  if [[ "${g_webui_emergency_enabled}" == "true" ]]
  then
    return 0
  fi
  [[ " ${g_webui_ports[*]} " != *" ${f_port} "* ]]
}

# Private source ranges that keep access, one negation per entry.
g_private_v4=( "10.0.0.0/8" "172.16.0.0/12" "192.168.0.0/16" )
g_private_v6=( "fc00::/7" )

# Ensure the rule set for one port in one family: a RETURN per private range
# (the packet continues in the DOCKER chain and gets accepted there) plus a
# final DROP for everything else. iptables forbids multiple negated --source
# options in one rule, hence the RETURN pattern instead of "! -s" stacks.
# The comments mark ownership; the -C checks make repeated runs no-ops.
function f_ensure_rules {
  local f_bin="$1"
  local f_port="$2"
  shift 2
  local -a f_range f_spec
  local f_rc=0
  for f_range in "$@"
  do
    f_spec=( -p tcp --dport "${f_port}" -s "${f_range}" -j RETURN
             -m comment --comment "${g_rule_comment_prefix} ${f_port} allow ${f_range}" )
    if ! "${f_bin}" -C DOCKER-USER "${f_spec[@]}" 2>/dev/null
    then
      if ! "${f_bin}" -A DOCKER-USER "${f_spec[@]}"
      then
        g_echo_error "cannot insert RETURN rule for port ${f_port} in ${f_bin}"
        return 1
      fi
      g_echo_note "added ${f_bin} RETURN for port ${f_port} from ${f_range}"
      f_rc=2
    fi
  done
  f_spec=( -p tcp --dport "${f_port}" -j DROP
           -m comment --comment "${g_rule_comment_prefix} ${f_port}" )
  if ! "${f_bin}" -C DOCKER-USER "${f_spec[@]}" 2>/dev/null
  then
    if ! "${f_bin}" -A DOCKER-USER "${f_spec[@]}"
    then
      g_echo_error "cannot insert DROP rule for port ${f_port} in ${f_bin}"
      return 1
    fi
    g_echo_note "added ${f_bin} DROP for port ${f_port} outside private ranges"
    f_rc=2
  fi
  return ${f_rc}
}

# Remove the rule set for one port in one family (used when the emergency
# feature is switched off). Deletion targets the exact specs f_ensure_rules
# creates, so a missing rule is a no-op and repeated runs stay idempotent.
function f_remove_rules {
  local f_bin="$1"
  local f_port="$2"
  shift 2
  local -a f_range f_spec
  local f_rc=0
  for f_range in "$@"
  do
    f_spec=( -p tcp --dport "${f_port}" -s "${f_range}" -j RETURN
             -m comment --comment "${g_rule_comment_prefix} ${f_port} allow ${f_range}" )
    if "${f_bin}" -D DOCKER-USER "${f_spec[@]}" 2>/dev/null
    then
      g_echo_note "removed ${f_bin} RETURN rule for port ${f_port} from ${f_range}"
      f_rc=2
    fi
  done
  f_spec=( -p tcp --dport "${f_port}" -j DROP
           -m comment --comment "${g_rule_comment_prefix} ${f_port}" )
  if "${f_bin}" -D DOCKER-USER "${f_spec[@]}" 2>/dev/null
  then
    g_echo_note "removed ${f_bin} DROP rule for port ${f_port}"
    f_rc=2
  fi
  return ${f_rc}
}

function f_apply {
  local f_port f_rc f_changed=0
  # Docker creates the chains on daemon start; pre-create them so the rules
  # are in place even when firewall.yml runs before docker.yml on a fresh
  # install. Docker adopts an existing DOCKER-USER chain and keeps its rules.
  iptables -N DOCKER-USER 2>/dev/null || true
  ip6tables -N DOCKER-USER 2>/dev/null || true
  for f_port in "${g_lan_only_ports[@]}"
  do
    if f_port_wanted "${f_port}"
    then
      f_ensure_rules iptables "${f_port}" "${g_private_v4[@]}"
      f_rc=$?
      (( f_rc == 1 )) && return 1
      (( f_rc == 2 )) && f_changed=1
      f_ensure_rules ip6tables "${f_port}" "${g_private_v6[@]}"
      f_rc=$?
      (( f_rc == 1 )) && return 1
      (( f_rc == 2 )) && f_changed=1
    else
      # Emergency feature off: drop the rules instead of keeping them.
      f_remove_rules iptables "${f_port}" "${g_private_v4[@]}"
      f_rc=$?
      (( f_rc == 1 )) && return 1
      (( f_rc == 2 )) && f_changed=1
      f_remove_rules ip6tables "${f_port}" "${g_private_v6[@]}"
      f_rc=$?
      (( f_rc == 1 )) && return 1
      (( f_rc == 2 )) && f_changed=1
    fi
  done
  if (( f_changed > 0 ))
  then
    g_echo "firewall-docker-user-changed"
  else
    g_echo "firewall-docker-user-unchanged"
  fi
}

function f_status {
  local f_port f_bin
  if [[ "${g_webui_emergency_enabled}" != "true" ]]
  then
    g_echo "webui_emergency_lan_enabled=false: ports ${g_webui_ports[*]} not restricted (rules removed)"
  fi
  for f_port in "${g_lan_only_ports[@]}"
  do
    for f_bin in iptables ip6tables
    do
      if ${f_bin} -S DOCKER-USER 2>/dev/null | grep -F -- "--comment \"${g_rule_comment_prefix} ${f_port}\"" >/dev/null
      then
        g_echo "${f_bin}: port ${f_port} restricted to private sources"
      else
        g_echo "${f_bin}: port ${f_port} NOT restricted"
      fi
    done
  done
}

case "${g_cmd}" in
  apply)  f_apply ;;
  status) f_status ;;
esac