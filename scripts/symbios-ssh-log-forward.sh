#!/bin/bash
# SymbiOS - Mirror sshd journal entries as syslog lines onto the data volume.
#
# CrowdSec parses classic syslog lines with the crowdsecurity/sshd collection.
# The host locale can localize month names (Dez instead of Dec), so the script
# runs with LC_ALL=C to keep the format stable. Lines are appended one at a
# time, which stays correct across external truncation or rotation.

g_script_name="$(basename "$0")"

if [[ -f /etc/bash/gaboshlib.include ]]
then
  . /etc/bash/gaboshlib.include
fi

function f_usage {
  cat << EOF
Usage: ${g_script_name} [-h | --help] [log-file]

Mirror sshd journal entries (SYSLOG_IDENTIFIER sshd and sshd-session) as
classic syslog lines into a log file on the encrypted data volume. The
CrowdSec engine consumes that file with the crowdsecurity/sshd collection.

Arguments:
  log-file   Target file, default /symbios/base-services/ssh/log/auth.log

The script first replays this boot's entries, then follows the journal
forever. It appends one line at a time (safe across external truncation) and
rotates by itself once the file grows beyond 10 MiB (one .1 generation).
It is meant to run as the symbios-ssh-log-forward.service systemd unit,
started by symbios-after-mount.sh after /symbios is mounted.

Exit codes:
  0  running or nothing to do
  2  usage error
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]
then
  f_usage
  exit 0
fi
if [[ $# -gt 1 ]]
then
  f_usage >&2
  exit 2
fi

# LC_ALL=C keeps month names English (a German "Dez" would not match the
# CrowdSec syslog timestamp pattern).
export LC_ALL=C

g_log_file="${1:-/symbios/base-services/ssh/log/auth.log}"
g_max_bytes=$((10 * 1024 * 1024))

if ! mkdir -p "$(dirname "${g_log_file}")" || [[ ! -w "$(dirname "${g_log_file}")" ]]
then
  echo "ERROR: cannot write to $(dirname "${g_log_file}")" >&2
  exit 1
fi

# Self-rotation: one .1 generation, overwritten on the next rotation. No
# logrotate involved, so no copytruncate coordination is needed either.
function f_rotate_if_needed {
  local f_size
  f_size="$(stat -c %s "${g_log_file}" 2>/dev/null || echo 0)"
  if (( f_size > g_max_bytes ))
  then
    mv -f "${g_log_file}" "${g_log_file}.1"
    : > "${g_log_file}"
    g_echo_note "rotated ${g_log_file} to ${g_log_file}.1"
  fi
}

# Append one journal entry in the format CrowdSec expects:
#   Dec 01 21:30:00 <host> sshd: <message>
# The [pid] part is dropped on purpose: the SYSLOGLINE pattern must match
# "<prog>:" directly, and no parser or scenario needs the pid.
function f_append_line {
  local f_line="$1" f_head f_msg
  [[ -z "${f_line}" ]] && return 0
  # journalctl -o short: "Dec 01 21:30:00 host sshd[1234]: message"
  if [[ "${f_line}" =~ ^([^[]+\[[0-9]+\]:\ )(.*)$ ]]
  then
    f_head="${BASH_REMATCH[1]%%\[*}"   # "Dec 01 21:30:00 host sshd"
    f_msg="${BASH_REMATCH[2]}"
    printf '%s: %s\n' "${f_head}" "${f_msg}" >> "${g_log_file}"
  else
    # No [pid] in this entry (or unexpected shape): keep the line as-is.
    printf '%s\n' "${f_line}" >> "${g_log_file}"
  fi
}

# Main loop: replay this boot's sshd entries once, then follow forever. A
# mid-boot unit restart replays the same window again; a duplicated burst can
# at most trigger one extra alert, which is acceptable.
function f_main {
  local f_line f_count=0
  # Replay (non-following) first so nothing from this boot is lost while the
  # volume was still locked. --since "this boot" bounds the replay window.
  journalctl -o short --no-pager --since "this boot" \
    SYSLOG_IDENTIFIER=sshd SYSLOG_IDENTIFIER=sshd-session 2>/dev/null |
  while IFS= read -r f_line
  do
    f_append_line "${f_line}"
  done

  g_echo_note "following sshd journal entries into ${g_log_file}"
  exec journalctl -f -o short --no-pager \
    SYSLOG_IDENTIFIER=sshd SYSLOG_IDENTIFIER=sshd-session 2>/dev/null |
  while IFS= read -r f_line
  do
    f_append_line "${f_line}"
    f_count=$(( f_count + 1 ))
    # Amortize the size check: one stat per 64 lines is plenty for rotation.
    if (( f_count % 64 == 0 ))
    then
      f_rotate_if_needed
    fi
  done
}

f_main
