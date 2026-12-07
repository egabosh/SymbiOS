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
# SymbiOS - LUKS boot unlock helper (called by unlock.py or standalone)
#
# Actions:
#   check       - JSON status: needs_unlock, device, error
#   unlock      - read passphrase from stdin, unlock LUKS, mount /symbios
#   close       - unmount /symbios, close LUKS

g_luks_label="CRYPT_LUKS_SYMBIOS_DATA"
# (renamed from symbios-luks in v1 - still recognized until rebooted).
g_mapper_name="symbios-data"
g_mapper_base="symbios-data"
g_mapper_legacy="symbios-luks"

# List all LUKS devices carrying our label (one per line). Multi-device
# btrfs RAID1 uses one LUKS container per member, all sharing the label.
function f_find_luks_all {
  lsblk -n -l -o FSTYPE,LABEL,NAME 2>/dev/null | \
    awk -v label="$g_luks_label" \
      '$1 == "crypto_LUKS" && $2 == label {print $3}'
}

# Backward-compat: first matching device.
function f_find_luks {
  f_find_luks_all | head -1
}

function f_luks_is_open {
  local f_dev f_idx=1 f_any="false"
  while IFS= read -r f_dev
  do
    [[ -z "${f_dev}" ]] && continue
    if cryptsetup status "${g_mapper_base}-${f_idx}" 2>/dev/null | head -1 | grep -q "is active" || \
       cryptsetup status "$g_mapper_name" 2>/dev/null | head -1 | grep -q "is active" || \
       cryptsetup status "$g_mapper_legacy" 2>/dev/null | head -1 | grep -q "is active"
    then
      f_any="true"
    fi
    f_idx=$((f_idx + 1))
  done < <(f_find_luks_all)
  [[ "${f_any}" == "true" ]] && return 0
  cryptsetup status "$g_mapper_name" 2>/dev/null | head -1 | grep -q "is active" || \
    cryptsetup status "$g_mapper_legacy" 2>/dev/null | head -1 | grep -q "is active"
}

function f_json_escape {
  local f_s
  IFS= read -r f_s
  f_s="${f_s//\\/\\\\}"
  f_s="${f_s//\"/\\\"}"
  f_s="${f_s//$'\t'/\\t}"
  f_s="${f_s//$'\n'/\\n}"
  f_s="${f_s//$'\r'/\\r}"
  printf '"%s"' "$f_s"
}

function f_json_error {
  local f_msg="$1"
  printf '{"ok":false,"error":%s}\n' "$(echo "$f_msg" | f_json_escape)"
  exit 1
}

function f_check {
  local f_dev f_needs="false" f_error=""
  f_dev=$(f_find_luks)
  if [[ -z "$f_dev" ]]
  then
    f_error="No LUKS device found"
  elif f_luks_is_open
  then
    f_needs="false"
  else
    f_needs="true"
  fi
  printf '{"needs_unlock":%s,"device":"%s","error":%s}\n' \
    "$f_needs" "$f_dev" "$(echo "$f_error" | f_json_escape)"
}

function f_unlock {
  local f_passphrase f_dev f_idx=1 f_mapper f_opened=0
  IFS= read -r f_passphrase
  [[ -z "$f_passphrase" ]] && f_json_error "Empty passphrase"

  while IFS= read -r f_dev
  do
    [[ -z "${f_dev}" ]] && continue
    f_mapper="${g_mapper_base}-${f_idx}"
    # Single-member legacy layout: keep the canonical mapper name too.
    if [[ -b "/dev/mapper/${f_mapper}" ]]
    then
      f_idx=$((f_idx + 1))
      f_opened=$((f_opened + 1))
      continue
    fi
    printf '%s' "$f_passphrase" | cryptsetup open "/dev/${f_dev}" "${f_mapper}" 2>&1 || {
      f_json_error "Wrong passphrase or device error (/dev/${f_dev})"
    }
    f_opened=$((f_opened + 1))
    f_idx=$((f_idx + 1))
  done < <(f_find_luks_all)

  # Backward compat: single member also available as canonical name.
  if [[ "${f_opened}" -eq 1 ]] && [[ ! -b "/dev/mapper/${g_mapper_name}" ]] && [[ -b "/dev/mapper/${g_mapper_base}-1" ]]
  then
    # symlink is not created; callers try both names.
    :
  fi
  # Also handle legacy single-device case where label scan returned nothing
  # but the canonical mapper name is what callers expect.
  if [[ "${f_opened}" -eq 0 ]]
  then
    f_dev=$(f_find_luks)
    [[ -z "$f_dev" ]] && f_json_error "No LUKS device found"
    f_luks_is_open && {
      printf '{"ok":true,"message":"Already unlocked"}\n'
      exit 0
    }
    printf '%s' "$f_passphrase" | cryptsetup open "/dev/$f_dev" "$g_mapper_name" 2>&1 || {
      f_json_error "Wrong passphrase or device error"
    }
    f_opened=1
  fi

  btrfs device scan >/dev/null 2>&1 || true
  printf '{"ok":true,"message":"%s member(s) unlocked, mount handled by rc.local"}\n' "${f_opened}"
}

function f_close {
  umount /symbios 2>/dev/null || true
  cryptsetup close "$g_mapper_name" 2>/dev/null || true
  cryptsetup close "$g_mapper_legacy" 2>/dev/null || true
  local f_i
  for f_i in 1 2 3 4
  do
    cryptsetup close "${g_mapper_base}-${f_i}" 2>/dev/null || true
  done
  printf '{"ok":true,"message":"/symbios unmounted and LUKS closed"}\n'
}

g_action="${1:-}"

case "$g_action" in
  check)  f_check ;;
  unlock) f_unlock ;;
  close)  f_close ;;
  *)
    echo "Usage: $0 {check|unlock|close}" >&2
    exit 1
    ;;
esac
