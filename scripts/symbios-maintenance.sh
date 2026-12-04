#!/bin/bash

# SymbiOS maintenance dispatcher - the single cron entry point.
# Backup (when enabled) always runs before the update modules.

function f_usage {
  cat << EOF
Usage: $(basename "$0")

SymbiOS maintenance dispatcher. No arguments - this is the cron entry point.

  1. Runs backup.sh when backup_enabled is true (Settings -> Backup). The
     nightly run is bounded by backup_max_runtime (seconds, default 21600;
     0 = no limit) so a stalled remote target cannot starve the updates.
  2. Runs autoupdate.sh with all update modules (OS, Docker, SymbiOS, ...).

A shared lock keeps manual backup.sh / autoupdate.sh runs from overlapping
this sequence. Output is appended to <log>/maintenance.log and syslog.

Options:
  -h, --help          Show this help and exit

Exit codes: 0 = ok, 2 = usage error, 1 = a phase failed.
EOF
}

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]
then
  f_usage
  exit 0
fi

# No subcommands: a typo must not silently start a maintenance run.
if [[ $# -gt 0 ]]
then
  echo "Unknown command: $1 (this script takes no arguments)" >&2
  f_usage >&2
  exit 2
fi

. /etc/bash/gaboshlib.include
g_symbios_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$g_symbios_dir/symbios-lib.sh"

# Shared lock for all three dispatchers. The children skip their own flock
# when this marker is set, otherwise they would block on the parent's lock.
exec 9>/run/symbios-maintenance.lock
if ! flock -x -n 9
then
  g_echo_error "Another SymbiOS maintenance run is active - exiting."
  exit 1
fi
export SYMBIOS_MAINTENANCE_LOCK_HELD=1

g_lockfile
g_nice

# Log to the WebUI-visible file first, then let gaboshlib mirror every line to
# syslog. The background reader inherits this redirect, so both sinks work.
mkdir -p "${g_log_dir}" 2>/dev/null || true
g_maintenance_log="${g_log_dir}/maintenance.log"
# Keep the daily log bounded like autoupdate.log.
if [[ -f "${g_maintenance_log}" ]] && [[ "$(wc -l < "${g_maintenance_log}")" -gt 10000 ]]
then
  tail -n 4000 "${g_maintenance_log}" > "${g_maintenance_log}.tmp" \
    && mv "${g_maintenance_log}.tmp" "${g_maintenance_log}"
fi
exec > >(tee -a "${g_maintenance_log}") 2>&1
g_all-to-syslog
g_echo_ok "Starting $0"
set -o pipefail

# Btrfs scrub and device replace are long-lived kernel operations. They are
# started by the update phase, but can still be running in the next night's
# maintenance window. Stacking the nightly backup on top of them saturates the
# USB bridge and can starve systemd's watchdog, so skip this window as a whole
# instead of running the phases in parallel with storage maintenance.
function f_storage_maintenance_active {
  local f_mnt f_state
  for f_mnt in $(awk '$3 == "btrfs" {print $2}' /proc/mounts 2>/dev/null | sort -u)
  do
    f_state=$(btrfs scrub status "$f_mnt" 2>/dev/null | sed -n 's/^[[:space:]]*Status:[[:space:]]*//p' | head -n 1)
    if [[ "$f_state" == "running" ]]
    then
      return 0
    fi
  done
  # A replace may be driven by a dedicated kernel worker or inline by a
  # userspace helper. Both expose the target through sysfs while active; read
  # it directly instead of depending on a process name or a blocking status
  # call (a `btrfs replace status` on the live filesystem can hang for minutes
  # while the replace is progressing).
  local f_target
  for f_target in /sys/fs/btrfs/*/devinfo/*/replace_target
  do
    [[ -r "$f_target" ]] || continue
    [[ "$(cat "$f_target" 2>/dev/null)" != "0" ]] && return 0
  done
  return 1
}

if f_storage_maintenance_active
then
  g_echo_error "Btrfs scrub or device replace is still active - skipping backup and updates to avoid parallel disk load."
  exit 1
fi

g_maintenance_rc=0

# A backup to a slow or broken remote target can run for days. Without a
# budget it holds the shared maintenance lock and starves every update module
# (including the Nextcloud lock cleanup). 0 keeps the old unlimited behavior.
g_backup_max_runtime="$(f_symbios_var backup_max_runtime "21600")"
if ! [[ "$g_backup_max_runtime" =~ ^[0-9]+$ ]]
then
  g_echo_warn "Invalid backup_max_runtime '${g_backup_max_runtime}' - using 21600 seconds."
  g_backup_max_runtime=21600
fi
[[ "$g_backup_max_runtime" =~ ^0+$ ]] && g_backup_max_runtime=0

# Phase 1: backup only while explicitly enabled (default off, needs space).
if [[ "$(f_symbios_var backup_enabled)" == "true" ]]
then
  if [[ "$g_backup_max_runtime" != "0" ]]
  then
    g_echo "Phase 1/2: backup (time budget ${g_backup_max_runtime}s)"
    # timeout signals the whole process group, so restic gets TERM too and
    # removes its repository lock instead of leaving a stuck upload behind.
    timeout --signal=TERM --kill-after=60 "${g_backup_max_runtime}" \
      "${g_git_root}/scripts/backup.sh"
    g_backup_rc=$?
    if [[ "$g_backup_rc" -eq 124 || "$g_backup_rc" -eq 137 ]]
    then
      g_echo_error "Backup exceeded the ${g_backup_max_runtime}s time budget - stopping it so updates can run."
      # The TERM handler in symbios-backup.sh writes the status itself; this
      # call repairs a leftover "running" if a hard kill skipped that handler.
      "${g_git_root}/scripts/symbios-backup.sh" status >/dev/null 2>&1 || true
      g_maintenance_rc=1
    elif [[ "$g_backup_rc" -ne 0 ]]
    then
      g_maintenance_rc=1
    fi
  else
    g_echo "Phase 1/2: backup (no time budget)"
    "${g_git_root}/scripts/backup.sh" || g_maintenance_rc=1
  fi
else
  g_echo "Phase 1/2: backup disabled - skipping"
fi

# Phase 2: updates run even if the backup phase failed, so a temporarily
# unavailable backup target does not block security updates.
g_echo "Phase 2/2: updates"
"${g_git_root}/scripts/autoupdate.sh" || g_maintenance_rc=1

g_echo "Maintenance finished (rc=${g_maintenance_rc})"
exit ${g_maintenance_rc}
