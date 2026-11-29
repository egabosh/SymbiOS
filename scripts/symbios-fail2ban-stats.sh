#!/bin/bash
# SymbiOS - Collect fail2ban ban events from the last seven days for the
# dashboard. The current and rotated fail2ban logs are read on the host; the
# JSON on stdout is stored as dashboard-fail2ban.json by the minutely
# symbios-dashboard-snapshot.sh cron job. Jails without a blocking firewall
# action only notify and are marked as report-only; a report action combined
# with a blocking action still counts as blocking.

function f_usage {
  cat << EOF
Usage: $(basename "$0")

Print a JSON overview of all fail2ban ban events from the last seven days.
Reads /var/log/fail2ban.log and its rotations on the host. Report-only jails
are detected from /etc/fail2ban/jail.local and marked in the output. Called
once per minute by symbios-dashboard-snapshot.sh (cron). No arguments.

Output:
  JSON object with generated_at, window_days, available, events and summary.
  Every event carries timestamp, jail, ip, blocking and released_at.

Options:
  -h, --help          Show this help and exit
EOF
}

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]
then
  f_usage
  exit 0
fi

source /etc/bash/gaboshlib.include
g_symbios_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$g_symbios_dir/symbios-lib.sh"
f_no_args "$@"

# Map every jail to its effective action. Jails without an explicit action
# inherit [DEFAULT] banaction; the SymbiOS report actions do not block.
function f_jail_actions {
  local f_file=/etc/fail2ban/jail.local
  local f_default=symbios-report
  if [[ ! -r "$f_file" ]]
  then
    printf 'DEFAULT\t%s\n' "$f_default"
    return 0
  fi
  awk -v f_default="$f_default" '
    /^[[:space:]]*\[/ {
      f_section = $0
      gsub(/^[[:space:]]*\[|\].*$/, "", f_section)
      f_in_action = 0
      next
    }
    /^[[:space:]]*(action|banaction)[[:space:]]*=/ {
      f_line = $0
      sub(/^[^=]*=[[:space:]]*/, "", f_line)
      if (f_section == "DEFAULT")
      {
        if ($0 ~ /^[[:space:]]*banaction[[:space:]]*=/) f_default = f_line
      }
      else if ($0 ~ /^[[:space:]]*action[[:space:]]*=/)
      {
        f_action[f_section] = f_line
        f_in_action = 1
      }
      next
    }
    # fail2ban allows one action per line; keep continuation lines so a jail
    # with both report and block actions is classified as blocking.
    /^[[:space:]]+/ && f_in_action && $0 !~ /^[[:space:]]*#/ {
      f_line = $0
      sub(/^[[:space:]]+/, "", f_line)
      f_action[f_section] = f_action[f_section] " " f_line
      next
    }
    { f_in_action = 0 }
    END {
      printf "DEFAULT\t%s\n", f_default
      for (f_jail in f_action) printf "%s\t%s\n", f_jail, f_action[f_jail]
    }
  ' "$f_file"
}

# Emit one TSV line per Ban/Unban inside the window: timestamp, jail, IP, action.
# zcat -f reads both plain and gzip-compressed rotations.
function f_collect_events {
  local f_cutoff f_log
  local -a f_logs=()
  f_cutoff="$(date -u -d '7 days ago' +%s)"
  while IFS= read -r f_log
  do
    f_logs+=("$f_log")
  done < <(find /var/log -maxdepth 1 -name 'fail2ban.log*' -type f | sort)
  for f_log in "${f_logs[@]}"
  do
    zcat -f -- "$f_log" 2>/dev/null
  done | awk -v f_cutoff="$f_cutoff" '
    /fail2ban\.actions/ && /( Ban | Unban )/ {
      f_ts = $1 " " substr($2, 1, 8)
      f_epoch = f_ts
      gsub(/[-:]/, " ", f_epoch)
      if (mktime(f_epoch) < f_cutoff) next
      if (!match($0, /\[[A-Za-z0-9_-]+\][[:space:]]+(Ban|Unban)[[:space:]]+/)) next
      f_match = substr($0, RSTART, RLENGTH)
      f_jail = f_match
      sub(/^\[/, "", f_jail)
      sub(/\].*$/, "", f_jail)
      f_action = (f_match ~ /Unban/) ? "unban" : "ban"
      f_ip = $NF
      if (f_jail == "" || f_ip == "") next
      printf "%s\t%s\t%s\t%s\n", f_ts, f_jail, f_ip, f_action
    }
  '
}

# Turn the TSV stream into the snapshot JSON. A matching later Unban marks a
# ban as released; report-only status comes from the jail action map.
function f_render_json {
  local f_generated f_available=false f_actions f_events
  f_generated="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  if compgen -G '/var/log/fail2ban.log*' > /dev/null
  then
    f_available=true
  fi
  f_actions="$(f_jail_actions)"
  f_events="$(f_collect_events)"
  printf '%s\n' "$f_events" | jq -R -s \
    --arg f_generated "$f_generated" \
    --argjson f_available "$f_available" \
    --arg f_actions "$f_actions" \
    '
    def f_effective_action($f_jail):
      (($f_actions | split("\n") | map(select(length > 0) | split("\t"))
          | map({key: .[0], value: .[1]}) | from_entries)[$f_jail]
       // ($f_actions | split("\n") | map(select(length > 0) | split("\t"))
           | map(select(.[0] == "DEFAULT") | .[1]) | first)
       // "symbios-report");

    # A report action may coexist with a blocking action (Authelia reports
    # and blocks), so report-only means no blocking action at all.
    def f_report_only($f_jail):
      (f_effective_action($f_jail)
       | test("symbios-docker-block|ufw|iptables|nftables")
       | not);

    (split("\n") | map(select(length > 0) | split("\t"))
      | map({timestamp: .[0], jail: .[1], ip: .[2], action: .[3]})) as $f_all
    | ($f_all | map(select(.action == "unban"))) as $f_unbans
    | {
        generated_at: $f_generated,
        window_days: 7,
        available: $f_available,
        events: (
          $f_all
          | map(select(.action == "ban")
              | .jail as $f_jail
              | .timestamp as $f_ts
              | .ip as $f_ip
              | . + {
                  blocking: (f_report_only($f_jail) | not),
                  released_at: (
                    [$f_unbans[]
                      | select(.jail == $f_jail and .ip == $f_ip and .timestamp >= $f_ts)
                      | .timestamp] | max // null
                  )
                })
          | sort_by(.timestamp) | reverse
        ),
        summary: {
          total: ([$f_all[] | select(.action == "ban")] | length),
          blocked: ([$f_all[] | select(.action == "ban" and (f_report_only(.jail) | not))] | length),
          reported: ([$f_all[] | select(.action == "ban" and f_report_only(.jail))] | length),
          unique_ips: ([$f_all[] | select(.action == "ban") | .ip] | unique | length),
          open: ([$f_all[] | select(.action == "ban") | . as $f_ban
                  | select([$f_unbans[]
                      | select(.jail == $f_ban.jail and .ip == $f_ban.ip
                               and .timestamp >= $f_ban.timestamp)] | length == 0)] | length)
        }
      }
    '
}

f_render_json
