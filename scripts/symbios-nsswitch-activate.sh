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

# symbios-nsswitch-activate.sh - Activate LDAP-aware NSS after boot.
#
# Runs on the host as root from a detached systemd-run unit scheduled by
# symbios-after-mount.sh. The boot default /etc/nsswitch.conf stays files-only
# so early boot never waits for nslcd; this helper waits for real LDAP lookups
# to answer and then bind-mounts the playbook-managed source over the default.
# The bind mount is not persistent and disappears on the next reboot.

g_script_name="$(basename "$0")"

if [[ -f /etc/bash/gaboshlib.include ]]
then
  . /etc/bash/gaboshlib.include
fi

function f_usage {
  cat << EOF
Usage: ${g_script_name} [-h | --help]

Bind-mount /etc/symbios/nsswitch.conf (LDAP-aware) over /etc/nsswitch.conf
once nslcd answers real LDAP lookups. Scheduled by symbios-after-mount.sh.
Skips silently when the source is absent or LDAP stays unavailable.

Exit codes: 0 on success, already active or nothing to do; 1 on failure.
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]
then
  f_usage
  exit 0
fi
if [[ $# -gt 0 ]]
then
  f_usage >&2
  exit 1
fi

# Log helpers when gaboshlib is absent (minimal fallback).
if ! command -v g_echo_note >/dev/null 2>&1
then
  function g_echo_note {
    echo "NOTE: $*"
  }
  function g_echo_warn {
    echo "WARN: $*" >&2
  }
  function g_echo_error {
    echo "ERROR: $*" >&2
  }
fi

g_source="/etc/symbios/nsswitch.conf"
g_target="/etc/nsswitch.conf"

# Already active: compare content because Ansible replaces the source via
# rename, which leaves the mount pointing at the old inode. Remount if the
# playbook changed the source in the meantime.
if mountpoint -q "$g_target"
then
  if cmp -s "$g_source" "$g_target" 2>/dev/null
  then
    exit 0
  fi
  umount "$g_target" 2>/dev/null || true
fi

if [[ ! -f "$g_source" ]]
then
  g_echo_warn "No $g_source, keeping boot nsswitch"
  exit 0
fi

# Bounded wait for LDAP readiness. Each lookup and the whole loop are limited
# so a broken LDAP never blocks the boot indefinitely; we simply keep the
# files-only boot default when it does not come up.
for f_try in $(seq 1 60)
do
  if [[ -n "$(timeout 5 getent -s ldap passwd 2>/dev/null)" ]]
  then
    break
  fi
  sleep 5
done

if [[ -z "$(timeout 5 getent -s ldap passwd 2>/dev/null)" ]]
then
  g_echo_warn "LDAP not ready, keeping boot nsswitch"
  exit 0
fi

mount --bind "$g_source" "$g_target" || {
  g_echo_error "Cannot bind-mount $g_source over $g_target"
  exit 1
}
mount -o remount,bind,ro "$g_target" 2>/dev/null || \
  g_echo_warn "Cannot remount $g_target read-only"

g_echo_note "LDAP-aware nsswitch active"
exit 0
