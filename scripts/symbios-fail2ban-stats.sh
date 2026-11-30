#!/bin/bash
# SymbiOS - Collect fail2ban ban events from the last seven days for the
# dashboard, plus the IPs currently banned by fail2ban. The current and
# rotated fail2ban logs are read on the host; live bans come from
# fail2ban-client. The JSON on stdout is stored as dashboard-fail2ban.json by
# the minutely symbios-dashboard-snapshot.sh cron job. Jails without a
# blocking firewall action only notify and are marked as report-only; a
# report action combined with a blocking action still counts as blocking.

function f_usage {
  cat << EOF
Usage: $(basename "$0")

Print a JSON overview of fail2ban bans from the last seven days and the IPs
currently banned by fail2ban. Reads /var/log/fail2ban.log and its rotations
plus fail2ban-client on the host. Report-only jails are detected from
/etc/fail2ban/jail.local and /etc/fail2ban/jail.d and marked in the output.
Called once per minute by symbios-dashboard-snapshot.sh (cron). No arguments.

Output:
  JSON object with generated_at, window_days, available, events, active and
  summary. Events carry timestamp, jail, ip, blocking and released_at. Active
  bans carry jail, ip, port, banned_at, until and blocking; the time strings
  are in the host's local timezone.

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

# Map every jail to its effective action and access port. Jails without an
# explicit action inherit [DEFAULT] banaction; the SymbiOS report actions do
# not block. Ports come from the jail or from DEFAULT when present.
# Service-owned jails live in jail.d, so read those first and let jail.local
# keep precedence; jail.d/*.local is applied last, like fail2ban itself.
function f_jail_meta {
  local f_file
  local f_default=symbios-report
  local f_default_port=
  local -a f_files=()
  for f_file in /etc/fail2ban/jail.d/*.conf
  do
    [[ -r "$f_file" ]] && f_files+=("$f_file")
  done
  [[ -r /etc/fail2ban/jail.local ]] && f_files+=(/etc/fail2ban/jail.local)
  for f_file in /etc/fail2ban/jail.d/*.local
  do
    [[ -r "$f_file" ]] && f_files+=("$f_file")
  done
  if [[ ${#f_files[@]} -eq 0 ]]
  then
    printf 'DEFAULT\t%s\t%s\n' "$f_default" "$f_default_port"
    return 0
  fi
  awk -v f_default="$f_default" '
    FNR == 1 { f_in_action = 0 }
    /^[[:space:]]*\[/ {
      f_section = $0
      gsub(/^[[:space:]]*\[|\].*$/, "", f_section)
      f_in_action = 0
      next
    }
    /^[[:space:]]*(action|banaction|port)[[:space:]]*=/ {
      f_line = $0
      sub(/^[^=]*=[[:space:]]*/, "", f_line)
      if (f_section == "DEFAULT")
      {
        if ($0 ~ /^[[:space:]]*banaction[[:space:]]*=/) f_default = f_line
        else if ($0 ~ /^[[:space:]]*port[[:space:]]*=/) f_default_port = f_line
      }
      else if ($0 ~ /^[[:space:]]*action[[:space:]]*=/)
      {
        f_action[f_section] = f_line
        f_in_action = 1
      }
      else if ($0 ~ /^[[:space:]]*port[[:space:]]*=/)
      {
        f_port[f_section] = f_line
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
      printf "DEFAULT\t%s\t%s\n", f_default, f_default_port
      for (f_jail in f_action) printf "%s\t%s\t%s\n", f_jail, f_action[f_jail], f_port[f_jail]
      for (f_jail in f_port)
        if (!(f_jail in f_action)) printf "%s\t%s\t%s\n", f_jail, f_default, f_port[f_jail]
    }
  ' "${f_files[@]}"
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

# Emit one TSV line per currently banned IP per jail: jail, IP, ban start,
# duration and expiry. `--with-time` exists in fail2ban 1.x; older versions
# only list IPs, so fall back to plain `banip` and leave the time fields empty.
function f_active_bans {
  local f_jail f_jails f_list
  command -v fail2ban-client >/dev/null || return 0
  f_jails="$(fail2ban-client status 2>/dev/null | sed -n 's/.*Jail list:[[:space:]]*//p')"
  [[ -n "$f_jails" ]] || return 0
  f_jails="${f_jails//,/ }"
  for f_jail in $f_jails
  do
    f_list="$(fail2ban-client get "$f_jail" banip --with-time 2>/dev/null)"
    [[ -n "$f_list" ]] || f_list="$(fail2ban-client get "$f_jail" banip 2>/dev/null)"
    printf '%s\n' "$f_list" |
    awk -v f_jail="$f_jail" '
      NF >= 8 { printf "%s\t%s\t%s %s\t%s\t%s %s\n", f_jail, $1, $2, $3, $5, $7, $8 }
      NF == 1 { printf "%s\t%s\t\t\t\n", f_jail, $1 }
    '
  done
}

# Turn the TSV streams into the snapshot JSON. A matching later Unban marks a
# ban as released; report-only status comes from the jail action map.
function f_render_json {
  local f_generated f_available=false f_actions f_events f_active
  f_generated="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  if compgen -G '/var/log/fail2ban.log*' > /dev/null
  then
    f_available=true
  fi
  f_actions="$(f_jail_meta)"
  f_events="$(f_collect_events)"
  f_active="$(f_active_bans)"
  printf '%s\n' "$f_events" | jq -R -s \
    --arg f_generated "$f_generated" \
    --argjson f_available "$f_available" \
    --arg f_actions "$f_actions" \
    --arg f_active "$f_active" \
    '
    def f_meta($f_jail):
      (($f_actions | split("\n") | map(select(length > 0) | split("\t"))
          | map({key: .[0], value: [.[1], .[2]]}) | from_entries)[$f_jail]
       // ($f_actions | split("\n") | map(select(length > 0) | split("\t"))
           | map(select(.[0] == "DEFAULT") | [.[1], .[2]]) | first)
       // ["symbios-report", ""]);

    def f_effective_action($f_jail): f_meta($f_jail)[0];
    def f_effective_port($f_jail): f_meta($f_jail)[1];

    # A report action may coexist with a blocking action (Authelia reports
    # and blocks), so report-only means no blocking action at all.
    def f_report_only($f_jail):
      (f_effective_action($f_jail)
       | test("symbios-docker-block|ufw|iptables|nftables")
       | not);

    (split("\n") | map(select(length > 0) | split("\t"))
      | map({timestamp: .[0], jail: .[1], ip: .[2], action: .[3]})) as $f_all
    | ($f_all | map(select(.action == "unban"))) as $f_unbans
    | ($f_active | split("\n") | map(select(length > 0) | split("\t"))
       | map({jail: .[0], ip: .[1], banned_at: .[2], duration: .[3], until: .[4]})) as $f_active_all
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
        active: (
          $f_active_all
          | map(. + {
              blocking: (f_report_only(.jail) | not),
              port: f_effective_port(.jail)
            })
          | sort_by(.jail, .ip)
        ),
        summary: {
          total: ([$f_all[] | select(.action == "ban")] | length),
          blocked: ([$f_all[] | select(.action == "ban" and (f_report_only(.jail) | not))] | length),
          reported: ([$f_all[] | select(.action == "ban" and f_report_only(.jail))] | length),
          unique_ips: ([$f_all[] | select(.action == "ban") | .ip] | unique | length),
          open: ($f_active_all | length),
          active: ($f_active_all | length),
          active_blocking: ($f_active_all | map(select(f_report_only(.jail) | not)) | length)
        }
      }
    '
}

f_render_json
