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
#
# symbios-cron-run.sh - run a cron command and stay silent on success.
#
# Cron mails the owner whenever a job writes to stdout or stderr, even when
# the job succeeded. The nightly maintenance, the HSTS snapshot and the SSL
# Labs scan all print progress, so every host mailed a report per run. This
# wrapper captures the output and only emits it when the command fails, so
# a successful run stays quiet while a failure still reaches the inbox with
# the full output and the exit code.
#
# Usage: symbios-cron-run.sh <command> [args...]

function f_usage {
  cat << EOF
Usage: $(basename "$0") <command> [args...]

Run <command> with all output captured and print that output only when the
command exits non-zero (plus a final line with the exit code). A successful
run prints nothing, so cron does not send a mail.

Cron entry example:
  /etc/cron.d/example: 17 3 * * * root symbios-cron-run.sh backup.sh

Output: nothing on success; on failure the captured stdout/stderr followed
by "symbios-cron-run.sh: <command> exited with rc=<code>" on stderr.

Exit codes:
  0  the wrapped command succeeded
  2  usage error (no command given, unknown option)
  1  temporary file could not be created
  *  exit code of the wrapped command
EOF
}

# Only the first argument is inspected; everything after it belongs to the
# wrapped command and must be passed through unchanged.
case "${1:-}" in
  -h|--help)
    f_usage
    exit 0
    ;;
  ""|-*)
    f_usage >&2
    exit 2
    ;;
esac

f_tmp="$(mktemp "${TMPDIR:-/tmp}/symbios-cron-run.XXXXXX")" || exit 1
trap 'rm -f "${f_tmp}"' EXIT

"$@" >"${f_tmp}" 2>&1
f_rc=$?

# On failure the captured output explains what went wrong; the exit code is
# repeated on stderr so a silent failure still produces a mail.
if (( f_rc != 0 ))
then
  cat "${f_tmp}"
  printf 'symbios-cron-run.sh: %s exited with rc=%s\n' "$(basename "$1")" "${f_rc}" >&2
fi

exit "${f_rc}"
