#!/bin/bash

# SymbiOS - Debian-based server management platform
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

# symbios-reapply.sh - Re-run installed playbooks.
#
# Reads the state file managed by symbios-state.sh and re-executes every
# registered playbook. Designed to run in the background (nohup) so the
# WebUI doesn't block.
#
# Usage:
#   symbios-reapply.sh                                    # full reapply
#   symbios-reapply.sh --only <pb1> <pb2> ...             # re-run only specific playbooks (must be installed)
#   symbios-reapply.sh --only --force <pb1> <pb2> ...     # same, but skip install check

function f_usage {
  cat << EOF
Usage: $(basename "$0") [--only <pb1> <pb2> ...] [--force]

Re-run installed playbooks. Reads the state file managed by symbios-state.sh
and re-executes every registered playbook. Designed to run in the
background (nohup) so the WebUI does not block. Logs to <log>/reapply.log.
The SFTP receiver playbook is skipped while a backup is writing into this
host and is remembered for the next SymbiOS update.

Options:
  --only <pb1> <pb2> ...    re-run only the given playbooks (must be
                            installed, unless --force is given)
  --force                   with --only: skip the installed-state check
  -h, --help                Show this help and exit

Examples:
  $(basename "$0")                              # full reapply
  $(basename "$0") --only base-services/traefik.yml
  $(basename "$0") --force --only services/myservice.yml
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

# Playbooks live in the git repo (same alias as symbios-run-playbook.sh)
g_repo="${g_git_root}"

g_log_file="${g_log_dir}/reapply.log"
g_status_file="/run/symbios-reapply.status"
g_pid_file="/run/symbios-reapply.pid"
g_only_playbooks=""
g_force=false

# Parse arguments: --only collects playbook names, --force skips the
# installed-state check. Anything unknown aborts instead of being ignored
# (a stray word used to be dropped silently, so a typo ran a full reapply).
g_collect_playbooks=false
while [[ $# -gt 0 ]]
do
  if [[ "$g_collect_playbooks" == true ]]
  then
    case "$1" in
      --force)
        g_force=true
        shift
        ;;
      -*)
        printf 'Unknown option: %s\n' "$1" >&2
        f_usage >&2
        exit 2
        ;;
      *)
        g_only_playbooks=$(printf '%s\n' "$g_only_playbooks" "$1")
        shift
        ;;
    esac
  else
    case "$1" in
      --force)
        g_force=true
        shift
        ;;
      --only)
        g_collect_playbooks=true
        shift
        ;;
      -*)
        printf 'Unknown option: %s\n' "$1" >&2
        f_usage >&2
        exit 2
        ;;
      *)
        printf 'Unexpected argument: %s (playbooks need --only)\n' "$1" >&2
        f_usage >&2
        exit 2
        ;;
    esac
  fi
done
# Trim leading blank line from multi-line collection
g_only_playbooks=$(echo "$g_only_playbooks" | sed '/^$/d' | sed '/^[[:space:]]*$/d')

# An --only without a playbook name would silently become a full reapply.
if [[ "$g_collect_playbooks" == true && -z "$g_only_playbooks" ]]
then
  printf '%s\n' "--only needs at least one playbook" >&2
  f_usage >&2
  exit 2
fi

# Keep the CLI marker in /run and mirror the status into the log dir: the
# WebUI reads it from its /log mount without an SSH call (the exec gateway
# may be busy with the reapply itself).
function f_status_write {
  local f_line="$1" f_state="$2" f_progress="$3" f_playbook="$4" f_rc="$5"
  mkdir -p "$g_log_dir" 2>/dev/null || true
  printf '%s\n' "$f_line" > "$g_status_file"
  printf '{"state":"%s","progress":"%s","playbook":"%s","rc":%s,"pid":%s,"updated_at":%s}\n' \
    "$f_state" "$f_progress" "$f_playbook" "${f_rc:-null}" "$$" "$(date +%s)" \
    > "${g_log_dir}/reapply-status.json"
}

function f_cleanup {
  rm -f "$g_pid_file"
  echo "$(date -u +"%Y-%m-%dT%H:%M:%SZ") REAPPLY DONE (exit code: ${g_exit_code:-1})" >> "$g_log_file"
  f_status_write "done:${g_exit_code:-1}" done "${g_count:-0}/${g_total:-0}" "" "${g_exit_code:-1}"
}

function f_log {
  echo "$(date -u +"%Y-%m-%dT%H:%M:%SZ") $*" >> "$g_log_file"
}

# Prevent concurrent runs atomically. The PID file is informational; an flock
# is authoritative because a check-then-write on the PID file has a race.
exec 9>"${g_pid_file}.lock"
if ! flock -n 9
then
  g_echo_warn "REAPPLY already running. Exiting."
  exit 0
fi
rm -f "$g_pid_file"
echo $$ > "$g_pid_file"
# Chained with the gaboshlib EXIT trap (rm -r $g_tmp) so the $g_tmp dir is
# not leaked (a plain trap f_cleanup EXIT would replace it).
trap 'f_cleanup; eval "${g_trap_exit:-}"' EXIT

# Ensure directories exist
mkdir -p "$g_log_dir"
mkdir -p "$(dirname "$g_state_file")"

# Initialise state file if missing
if [[ ! -f "$g_state_file" ]]
then
  printf '%s\n' "# Auto-maintained by playbooks via symbios-state.sh" > "$g_state_file"
fi

# Initialise log
g_exit_code=0
echo "" >> "$g_log_file"
f_log "=== REAPPLY START (only=${g_only_playbooks:-all}) ==="
f_status_write "running" running "" "" ""

# Build list of playbooks to re-run
g_playbooks=""

if [[ -n "$g_only_playbooks" ]]
then
  # Only specific playbooks - check each is installed via symbios-state.sh
  for g_pb in $g_only_playbooks
  do
    if [[ "$g_force" == true ]] || symbios-state.sh is-installed "$g_pb" 2>/dev/null
    then
      g_playbooks=$(printf '%s\n' "$g_playbooks" "$g_pb")
    else
      f_log "SKIP [$g_pb] - not installed"
      g_echo_note "SKIP: $g_pb - not installed (use --force to override)"
    fi
  done
else
  # All playbooks registered in state file
  if [[ -s "$g_state_file" ]]
  then
    g_playbooks=$(grep -v '^#' "$g_state_file" 2>/dev/null | sed 's/:.*//' | sort)
  fi
fi

# User playbooks are part of the full reapply only; --only stays selective.
if [[ -z "${g_only_playbooks}" ]]
then
  g_user_dir="${g_config_dir}/user-playbooks"
  if [[ -d "$g_user_dir" ]]
  then
    for g_user_file in "$g_user_dir"/*.yml
    do
      [[ -f "$g_user_file" ]] || continue
      g_playbooks=$(printf '%s\n' "$g_playbooks" "user-playbooks/$(basename "$g_user_file")")
    done
  fi
fi

if [[ -z "$g_playbooks" ]]
then
  f_log "No playbooks to re-run"
  g_echo_note "Nothing to re-run."
  exit 0
fi

# Execute each playbook
g_count=0
g_total=$(echo "$g_playbooks" | grep -c '[^ ]' || echo 0)
f_audit_event cli reapply "count=${g_total} only=${g_only_playbooks:-all}"
f_log "Will re-run $g_total playbooks"
g_echo_note "Re-running $g_total playbook(s)..."

for g_playbook in $g_playbooks
do
  g_count=$((g_count + 1))

  # Resolve full path
  g_path=""
  if [[ -f "$g_repo/$g_playbook" ]]
  then
    g_path="$g_repo/$g_playbook"
  elif [[ -f "${g_config_dir}/user-playbooks/$(basename "$g_playbook")" ]]
  then
    g_path="${g_config_dir}/user-playbooks/$(basename "$g_playbook")"
  fi

  if [[ -z "$g_path" ]]
  then
    f_log "ERR [$g_count/$g_total] Playbook not found: $g_playbook"
    g_echo_error "Playbook not found: $g_playbook"
    g_exit_code=1
    continue
  fi

  f_log "RUN [$g_count/$g_total] $g_playbook"
  f_status_write "running:${g_count}/${g_total} ${g_playbook}" running "${g_count}/${g_total}" "$g_playbook" ""

  # Recreating the receiving SFTP server would cut a long-lived backup
  # upload. Defer the playbook instead; the next update retries it even
  # without a new commit.
  if f_backup_receiver_playbook "$g_playbook" && f_backup_incoming
  then
    f_log "SKIP [$g_count/$g_total] $g_playbook - backup into this host is running"
    g_echo_note "SKIP: $g_playbook - a backup into this host is running (deferred)"
    f_defer_playbook "$g_playbook"
    continue
  fi

  g_tmp_log=$(mktemp)
  ansible-playbook --connection=local \
    --inventory "$g_inventory" \
    --limit localhost \
    -e "ansible_python_interpreter=/usr/bin/python3" \
    "$g_path" 2>&1 | tee "$g_tmp_log"
  g_ansible_rc=${PIPESTATUS[0]}
  cat "$g_tmp_log" >> "$g_log_file"
  rm -f "$g_tmp_log"

  if [[ "$g_ansible_rc" -eq 0 ]]
  then
    f_log "OK  [$g_count/$g_total] $g_playbook"
    g_echo_note "OK  [$g_count/$g_total] $g_playbook"
  else
    f_log "ERR [$g_count/$g_total] $g_playbook (exit code: $g_ansible_rc)"
    g_echo_error "ERR [$g_count/$g_total] $g_playbook (exit code: $g_ansible_rc)"
    g_exit_code=1
  fi
done

f_log "=== REAPPLY COMPLETE ==="
g_echo_note "Reapply complete."
exit "$g_exit_code"
