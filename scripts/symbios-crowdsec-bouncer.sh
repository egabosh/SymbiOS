#!/bin/bash
# SymbiOS - CrowdSec decision bouncer for UFW and the Docker user chain.
#
# Replaces the active blocking part of fail2ban: it polls the local CrowdSec
# engine for ban decisions and reconciles them against two rule sets, the
# same mechanisms the former fail2ban action used:
#   - DOCKER-USER (iptables + ip6tables): DROP for published container ports,
#     which are reached through the FORWARD chain before UFW user rules.
#   - UFW deny: host-listening ports such as SSH (22/33).
# Rules are identified by a fixed comment and reconciled from a persistent
# state file, so every run is idempotent, survives reboots (UFW persists its
# own rules, iptables does not - both cases self-heal) and expired decisions
# are unbanned within one poll interval.

g_script_name="$(basename "$0")"

if [[ -f /etc/bash/gaboshlib.include ]]
then
  . /etc/bash/gaboshlib.include
fi

function f_usage {
  cat << EOF
Usage: ${g_script_name} [-h | --help] [poll | status]

Reconcile active CrowdSec ban decisions with firewall rules.

Commands:
  poll     Fetch the active ban decisions from the CrowdSec engine container
           and add or remove the matching DOCKER-USER and UFW rules. This is
           the default command, run every 15 seconds by
           symbios-crowdsec-bouncer.timer.
  status   Show the currently applied bans (state file) without changing
           anything.

State: /var/lib/symbios/crowdsec-bans.txt lists the IPs this script banned.
The rule comment is "crowdsec <ip>" in both iptables chains and UFW.

Exit codes:
  0  success (also when nothing changed)
  2  usage error
  1  technical error (engine unreachable, rule command failed)
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]
then
  f_usage
  exit 0
fi

g_cmd="${1:-poll}"
if [[ "${g_cmd}" != "poll" && "${g_cmd}" != "status" ]]
then
  f_usage >&2
  exit 2
fi

g_state_file="/var/lib/symbios/crowdsec-bans.txt"
g_engine_container="symbios-base-crowdsec"
g_rule_comment_prefix="crowdsec"

# Read the state file into stdout, one IP per line; missing file = no bans.
function f_read_state {
  if [[ -f "${g_state_file}" ]]
  then
    grep -v '^[[:space:]]*$' "${g_state_file}" 2>/dev/null || true
  fi
}

function f_write_state {
  local f_tmp
  f_tmp="$(mktemp)" || return 1
  if (( $# > 0 ))
  then
    printf '%s\n' "$@" > "${f_tmp}"
  else
    : > "${f_tmp}"
  fi
  mv -f "${f_tmp}" "${g_state_file}"
}

# One DOCKER-USER rule per address family, inserted at position 1 so bans are
# evaluated before Docker's own accept rules. The comment marks ownership for
# manual inspection; reconciliation itself uses the state file.
function f_docker_rules_add {
  local f_ip="$1"
  if [[ "${f_ip}" == *:* ]]
  then
    ip6tables -C DOCKER-USER -s "${f_ip}" -j DROP -m comment --comment "${g_rule_comment_prefix} ${f_ip}" 2>/dev/null || \
      ip6tables -I DOCKER-USER 1 -s "${f_ip}" -j DROP -m comment --comment "${g_rule_comment_prefix} ${f_ip}"
  else
    iptables -C DOCKER-USER -s "${f_ip}" -j DROP -m comment --comment "${g_rule_comment_prefix} ${f_ip}" 2>/dev/null || \
      iptables -I DOCKER-USER 1 -s "${f_ip}" -j DROP -m comment --comment "${g_rule_comment_prefix} ${f_ip}"
  fi
}

# iptables -D matches the full rule spec, so the comment has to be part of the
# delete clause; without it the rule stays behind forever. A rule that survives
# the delete is reported instead of silently leaking.
function f_docker_rules_del {
  local f_ip="$1"
  local f_bin="iptables"
  [[ "${f_ip}" == *:* ]] && f_bin="ip6tables"
  "${f_bin}" -D DOCKER-USER -s "${f_ip}" -j DROP -m comment --comment "${g_rule_comment_prefix} ${f_ip}" 2>/dev/null || true
  if "${f_bin}" -C DOCKER-USER -s "${f_ip}" -j DROP -m comment --comment "${g_rule_comment_prefix} ${f_ip}" 2>/dev/null
  then
    g_echo_warn "docker rule for ${f_ip} could not be removed"
    return 1
  fi
}

# UFW covers the host-listening ports (SSH). One plain ufw command handles
# both address families; the comment marks the rule so the idempotency check
# only ever matches rules this script created.
function f_ufw_rule_exists {
  ufw status verbose 2>/dev/null | grep -F "# ${g_rule_comment_prefix} $1" >/dev/null
}

function f_ufw_rules_add {
  local f_ip="$1"
  if f_ufw_rule_exists "${f_ip}"
  then
    return 0
  fi
  # prepend, not deny: ufw appends plain rules behind the service allows of
  # firewall.yml, where "allow 33/tcp" would win over the later deny.
  ufw prepend deny from "${f_ip}" comment "${g_rule_comment_prefix} ${f_ip}" >/dev/null
}

function f_ufw_rules_del {
  local f_ip="$1"
  if f_ufw_rule_exists "${f_ip}"
  then
    ufw delete deny from "${f_ip}" >/dev/null || true
  fi
}

# Fetch the unique set of banned IPs (scope Ip or L3, type ban) from the
# engine. docker exec keeps this free of Local API machine credentials; the
# container is the authoritative decision store anyway.
function f_fetch_banned_ips {
  local f_json
  if ! f_json="$(docker exec "${g_engine_container}" cscli decisions list -o json 2>/dev/null)"
  then
    return 1
  fi
  jq -r '
    [ .[].decisions[]?
      | select(.type == "ban" and (.scope == "Ip" or .scope == "L3"))
      | .value ]
    | unique[]
  ' <<< "${f_json}" 2>/dev/null || true
}

function f_poll {
  local f_banned_raw f_ip f_new=0 f_gone=0
  local -a f_banned=() f_current=() f_state=()
  # Current desired set from the engine. An unreachable engine must never
  # unban everyone, so a failed fetch keeps the current rules untouched.
  if ! f_banned_raw="$(f_fetch_banned_ips)"
  then
    g_echo_warn "crowdsec engine not reachable, keeping current bans"
    return 1
  fi
  mapfile -t f_banned < <(printf '%s\n' "${f_banned_raw}" | grep -v '^[[:space:]]*$' || true)
  mapfile -t f_current < <(f_read_state)

  # Ban new IPs; the state only holds IPs whose rules are actually in place,
  # so a transient rule failure is retried on the next poll.
  for f_ip in "${f_banned[@]}"
  do
    if printf '%s\n' "${f_current[@]}" | grep -qxF "${f_ip}"
    then
      f_state+=( "${f_ip}" )
      continue
    fi
    if ! f_docker_rules_add "${f_ip}"
    then
      g_echo_warn "docker rule failed for ${f_ip}, retrying next poll"
      continue
    fi
    f_ufw_rules_add "${f_ip}" || g_echo_warn "ufw rule failed for ${f_ip}"
    f_state+=( "${f_ip}" )
    f_new=$(( f_new + 1 ))
    g_echo_note "banned ${f_ip}"
  done

  # Unban IPs that are no longer in the desired set (decision expired). The
  # docker rule goes first: when it cannot be removed, the IP stays in the
  # state so the next poll retries instead of leaking a permanent DROP.
  for f_ip in "${f_current[@]}"
  do
    if printf '%s\n' "${f_banned[@]}" | grep -qxF "${f_ip}"
    then
      continue
    fi
    if ! f_docker_rules_del "${f_ip}"
    then
      f_state+=( "${f_ip}" )
      continue
    fi
    f_ufw_rules_del "${f_ip}" || g_echo_warn "ufw rule failed for ${f_ip}"
    f_gone=$(( f_gone + 1 ))
    g_echo_note "unbanned ${f_ip}"
  done

  # Persist the desired set (empty file when nothing is banned).
  f_write_state "${f_state[@]}" || return 1
  if (( f_new > 0 || f_gone > 0 ))
  then
    g_echo "crowdsec-bans-changed (+${f_new} -${f_gone})"
  else
    g_echo "crowdsec-bans-unchanged"
  fi
}

function f_status {
  local f_ip
  if [[ ! -s "${g_state_file}" ]]
  then
    g_echo "no active bans"
    return 0
  fi
  while IFS= read -r f_ip
  do
    [[ -z "${f_ip}" ]] && continue
    g_echo "banned: ${f_ip}"
  done < "${g_state_file}"
}

case "${g_cmd}" in
  poll)   f_poll ;;
  status) f_status ;;
esac
