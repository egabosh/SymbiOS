#!/bin/bash
# SymbiOS - Mirror Mailcow container logs as syslog lines onto the data volume.
#
# CrowdSec parses classic syslog lines with the crowdsecurity/postfix and
# crowdsecurity/dovecot collections. Both Mailcow containers emit exactly that
# format to stdout, so their docker log streams are forwarded line by line
# into files on the encrypted data volume that the engine tails.

g_script_name="$(basename "$0")"

if [[ -f /etc/bash/gaboshlib.include ]]
then
  . /etc/bash/gaboshlib.include
fi

function f_usage {
  cat << EOF
Usage: ${g_script_name} [-h | --help] [log-dir]

Mirror the stdout of Mailcow's postfix and dovecot containers as classic
syslog lines into log files on the encrypted data volume. The CrowdSec engine
consumes those files with the crowdsecurity/postfix and
crowdsecurity/dovecot collections (base-services/crowdsec.yml).

Arguments:
  log-dir    Target directory, default /symbios/services/mailcow/log
             (postfix.log and dovecot.log are created inside it)

The script follows each container forever. After a restart it resumes at the
persisted per-container offset (state files in /var/lib/symbios/
mailcow-log-forward), so lines are never forwarded twice; a recreated
container (Mailcow update) starts its log stream fresh and is followed from
line one. Each file rotates by itself once it grows beyond 10 MiB (one .1
generation).

It is meant to run as the symbios-mailcow-log-forward.service systemd unit,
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

g_log_dir="${1:-/symbios/services/mailcow/log}"
g_max_bytes=$((10 * 1024 * 1024))
# State lives on the rootfs next to the CrowdSec bouncer state (boot policy:
# only boot helpers below /usr/local/sbin, everything else stays in scripts/).
g_state_dir="/var/lib/symbios/mailcow-log-forward"

if ! mkdir -p "${g_log_dir}" "${g_state_dir}" || [[ ! -w "${g_log_dir}" ]]
then
  echo "ERROR: cannot write to ${g_log_dir}" >&2
  exit 1
fi

# Self-rotation: one .1 generation, overwritten on the next rotation. No
# logrotate involved, so no copytruncate coordination is needed either.
function f_rotate_if_needed {
  local f_file="$1" f_size
  f_size="$(stat -c %s "${f_file}" 2>/dev/null || echo 0)"
  if (( f_size > g_max_bytes ))
  then
    mv -f "${f_file}" "${f_file}.1"
    : > "${f_file}"
    g_echo_note "rotated ${f_file} to ${f_file}.1"
  fi
}

# Persist the forwarded offset so a unit restart does not replay lines the
# engine already saw. Line one is the container id (a recreated container has
# a fresh stream and must be followed from line one), line two the count.
function f_save_state {
  local f_state="$1" f_cid="$2" f_count="$3"
  printf '%s\n%s\n' "${f_cid}" "${f_count}" > "${f_state}"
}

# Append one line, stripping the [pid] part of the program field if present:
# the CrowdSec SYSLOGPROG pattern must match "<prog>:" directly, otherwise
# the s01 parsers (which filter on evt.Parsed.program) never see the line.
# Dovecot lines carry no pid and pass through unchanged.
function f_append_line {
  local f_file="$1" f_line="$2" f_head
  if [[ "${f_line}" =~ ^([^[]+\[[0-9]+\]:\ )(.*)$ ]]
  then
    f_head="${BASH_REMATCH[1]%%\[*}"
    printf '%s: %s\n' "${f_head}" "${BASH_REMATCH[2]}" >> "${f_file}"
  else
    printf '%s\n' "${f_line}" >> "${f_file}"
  fi
}

# Process one docker log stream (already started) and append its lines to the
# target file. Runs as the last pipeline stage in a subshell, so all state is
# kept in the on-disk state file; at most the tail since the last save (63
# lines) could be re-forwarded after a crash, which is harmless for parsing.
function f_process {
  local f_target="$1" f_state="$2" f_cid="$3"
  local f_skip="$4" f_count=0 f_line

  while IFS= read -r f_line
  do
    f_count=$(( f_count + 1 ))
    (( f_count <= f_skip )) && continue
    [[ -z "${f_line}" ]] && continue
    f_append_line "${f_target}" "${f_line}"
    # Amortize the size check and the state write: one pass per 64 lines.
    if (( f_count % 64 == 0 ))
    then
      f_rotate_if_needed "${f_target}"
      f_save_state "${f_state}" "${f_cid}" "${f_count}"
    fi
  done

  # The stream ended (container gone): persist the final offset. A partial
  # tail of up to 63 lines is intentionally not saved - re-forwarding it after
  # a restart is cheaper than a trap-based save that must survive every exit.
  f_save_state "${f_state}" "${f_cid}" "${f_count}"
}

# Follow one Mailcow container forever: resolve it, replay the not-yet-
# forwarded part of its log history, then follow live lines. When the
# container disappears (update, manual recreate) docker logs exits and the
# loop starts over with the replacement. A plain pipe feeds the read loop
# (process substitution takes a byte-at-a-time slow path in bash 5.2).
function f_forward {
  local f_container="$1" f_file="$2"
  local f_target="${g_log_dir}/${f_file}"
  local f_state="${g_state_dir}/${f_file}.state"
  local f_cid f_skip=0

  while true
  do
    # Mailcow may be down or in the middle of an update: wait and retry.
    f_cid="$(docker inspect -f '{{.Id}}' "${f_container}" 2>/dev/null)" || { sleep 30; continue; }

    if [[ "$(sed -n '1p' "${f_state}" 2>/dev/null | cut -c1-12)" != "${f_cid:0:12}" ]]
    then
      # Unknown container id: fresh log stream, forward from line one.
      f_skip=0
    else
      f_skip="$(sed -n '2p' "${f_state}" 2>/dev/null)"
      [[ "${f_skip}" =~ ^[0-9]+$ ]] || f_skip=0
      # Self-heal: if the log shrank below the persisted offset (external
      # truncation), skipping would drop every live line - start over.
      local f_total
      f_total="$(docker logs "${f_container}" 2>&1 | wc -l)"
      (( f_skip > f_total )) && f_skip=0
    fi

    g_echo_note "following ${f_container} into ${f_target} (skip ${f_skip})"

    docker logs -f "${f_container}" 2>&1 |
    f_process "${f_target}" "${f_state}" "${f_cid}" "${f_skip}"
  done
}

# Mailcow pins both container names in its compose file (see
# services/mailcow.yml), so they stay stable across recreates.
g_echo_note "forwarding Mailcow logs into ${g_log_dir}"
f_forward "mailcowdockerized-postfix-mailcow-1" "postfix.log" &
f_forward "mailcowdockerized-dovecot-mailcow-1" "dovecot.log" &
wait
