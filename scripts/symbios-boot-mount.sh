#!/bin/bash
# SymbiOS - Boot-time volume waiter and mounter (rootfs helper).
#
# Called from /etc/rc.local before symbios-after-mount.sh. Unlike a one-shot
# blkid check this waits for the labels listed in /etc/symbios/mount, so a
# slow USB enclosure can be powered on - or power-cycled by hand - after a
# reboot without the host coming up without its data or media volume.
#
# Every non-comment line in /etc/symbios/mount is a label that must appear
# before the boot continues. For the four SymbiOS volume labels the helper
# also unlocks/mounts: a LUKS partition carries CRYPT_LUKS_SYMBIOS_DATA /
# CRYPT_LUKS_SYMBIOS_MEDIA, a plain filesystem carries SYMBIOS_DATA /
# SYMBIOS_MEDIA. Waiting for an inner label before unlocking would deadlock,
# so the setup scripts register the outer label only. Other labels (e.g. a
# backup disk) are waited for without further action. An empty file disables
# the wait and falls back to the legacy one-shot mounts - that is the console
# escape hatch if an enclosure is gone for good.
#
# Usage:
#   symbios-boot-mount.sh [-h | --help]
#   symbios-boot-mount.sh boot
#   symbios-boot-mount.sh register <data|media> <device>
#   symbios-boot-mount.sh unregister <data|media>
#
# Exit codes: 0 on success/no-op, 2 on usage errors. Boot failures only
# warn, the boot must continue.
#

g_script_name="$(basename "$0")"
g_manifest="/etc/symbios/mount"
g_log="/var/log/symbios-boot-mount.log"
g_unlock="/usr/local/sbin/symbios-boot-unlock/unlock.py"
g_media_mount="/symbios/git/SymbiOS/scripts/symbios-media-mount.sh"
g_data_labels=( "CRYPT_LUKS_SYMBIOS_DATA" "SYMBIOS_DATA" )
g_media_labels=( "CRYPT_LUKS_SYMBIOS_MEDIA" "SYMBIOS_MEDIA" )
g_re_comment='^[[:space:]]*(#|$)'

if [[ -r /etc/bash/gaboshlib.include ]]
then
  # shellcheck disable=SC1091
  . /etc/bash/gaboshlib.include || true
fi

if ! command -v g_echo_note >/dev/null 2>&1
then
  function g_echo_note {
    echo "NOTE: $*"
  }
fi
if ! command -v g_echo_warn >/dev/null 2>&1
then
  function g_echo_warn {
    echo "WARN: $*" >&2
  }
fi

function f_usage {
  cat << EOF
Usage: ${g_script_name} [-h | --help]
       ${g_script_name} boot
       ${g_script_name} register <data|media> <device>
       ${g_script_name} unregister <data|media>

Wait for every label listed in ${g_manifest} (no timeout). The SymbiOS data
and media labels are additionally unlocked/mounted; other labels are only
waited for. An empty file falls back to the legacy one-shot mounts.

Commands:
  boot                  Wait for every manifest label in file order, unlock
                        and mount data before media. Called by rc.local.
  register <volume> <device>
                        Add the outer label of <device> to the manifest.
                        Used by the disk setup scripts.
  unregister <volume>   Remove all labels of <volume> from the manifest.
                        Used by rollback/removal paths.

Output: one-line status messages; exit 0 on success, 2 on usage errors.
EOF
}

function f_log {
  local f_msg="$1"
  printf '%s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "${f_msg}" >> "${g_log}" 2>/dev/null || true
}

# Print true when a block device with this label exists (LUKS and fs labels
# are both visible to blkid, so one check covers every supported layout).
function f_label_present {
  local f_label="$1"
  [[ -n "${f_label}" ]] || return 1
  blkid -L "${f_label}" >/dev/null 2>&1
}

# Wait without a timeout. Log every 15th pass (30 seconds) so a manual power
# cycle is visible in the log without filling the rootfs with one line/sec.
function f_wait_label {
  local f_label="$1" f_count=0
  while ! f_label_present "${f_label}"
  do
    if (( f_count % 15 == 0 ))
    then
      f_log "waiting for label ${f_label}"
      g_echo_note "waiting for ${f_label} (see ${g_log})"
    fi
    f_count=$((f_count + 1))
    sleep 2
  done
  f_log "label ${f_label} is present"
}

function f_is_data_label {
  local f_label="$1" f_item
  for f_item in "${g_data_labels[@]}"
  do
    [[ "${f_item}" == "${f_label}" ]] && return 0
  done
  return 1
}

function f_is_media_label {
  local f_label="$1" f_item
  for f_item in "${g_media_labels[@]}"
  do
    [[ "${f_item}" == "${f_label}" ]] && return 0
  done
  return 1
}

# Resolve the outer label of a device. An already opened mapper hides the
# LUKS label, so ask cryptsetup for its underlying device in that case.
function f_device_outer_label {
  local f_device="$1" f_source="${1}" f_label=""
  # label:<name> is for callers that know the label but have no device
  # (e.g. seeding the manifest while a USB disk is unplugged).
  if [[ "${f_device}" == label:* ]]
  then
    printf '%s\n' "${f_device#label:}"
    return 0
  fi
  if [[ "${f_source}" == /dev/mapper/* ]]
  then
    f_source="$(cryptsetup status "${f_source##*/}" 2>/dev/null | \
      awk '/^[[:space:]]*device:/ {print $2; exit}')"
    [[ -n "${f_source}" ]] || f_source="${f_device}"
  fi
  f_label="$(blkid -s LABEL -o value "${f_source}" 2>/dev/null || true)"
  if f_is_data_label "${f_label}" || f_is_media_label "${f_label}"
  then
    printf '%s\n' "${f_label}"
  fi
}

# Rewrite the manifest with one label per line. Unrelated labels are kept,
# but the previous label of the same volume is replaced so a migration never
# leaves two entries waiting for an old and a new disk.
function f_register {
  local f_volume="$1" f_device="$2" f_label f_line
  local -a f_labels=()
  mkdir -p "$(dirname "${g_manifest}")" 2>/dev/null || true
  case "${f_volume}" in
    data|media) ;;
    *)
      g_echo_warn "unknown volume: ${f_volume} (expected data or media)"
      return 2
      ;;
  esac

  f_label="$(f_device_outer_label "${f_device}")"
  case "${f_volume}" in
    data)  f_is_data_label "${f_label}" || f_label="" ;;
    media) f_is_media_label "${f_label}" || f_label="" ;;
  esac
  if [[ -z "${f_label}" ]]
  then
    g_echo_warn "no accepted volume label on ${f_device}"
    return 1
  fi
  # Keep every unrelated label, drop only the old label of this volume.
  if [[ -r "${g_manifest}" ]]
  then
    while IFS= read -r f_line || [[ -n "${f_line}" ]]
    do
      [[ "${f_line}" =~ ${g_re_comment} ]] && continue
      case "${f_volume}" in
        data)  f_is_data_label "${f_line}" && continue ;;
        media) f_is_media_label "${f_line}" && continue ;;
      esac
      f_labels+=( "${f_line}" )
    done < "${g_manifest}"
  fi
  # Idempotent: an unchanged registration must not dirty the playbook run.
  if grep -qx "${f_label}" "${g_manifest}" 2>/dev/null
  then
    printf 'mount-manifest-unchanged\n'
    return 0
  fi
  f_labels+=( "${f_label}" )
  printf '# SymbiOS boot volumes (managed by symbios-*-partition.sh)\n' > "${g_manifest}.hdr.$$"
  {
    cat "${g_manifest}.hdr.$$"
    printf '%s\n' "${f_labels[@]}"
  } > "${g_manifest}.new.$$"
  rm -f "${g_manifest}.hdr.$$"
  chmod 0644 "${g_manifest}.new.$$" 2>/dev/null || true
  mv -f "${g_manifest}.new.$$" "${g_manifest}"
  f_log "registered ${f_label} for ${f_volume}"
  printf 'mount-manifest-changed\n'
}

function f_unregister {
  local f_volume="$1" f_line f_present="no"
  local -a f_labels=()
  mkdir -p "$(dirname "${g_manifest}")" 2>/dev/null || true
  case "${f_volume}" in
    data)  local -a f_remove=( "${g_data_labels[@]}" ) ;;
    media) local -a f_remove=( "${g_media_labels[@]}" ) ;;
    *)
      g_echo_warn "unknown volume: ${f_volume} (expected data or media)"
      return 2
      ;;
  esac
  if [[ -r "${g_manifest}" ]]
  then
    while IFS= read -r f_line || [[ -n "${f_line}" ]]
    do
      [[ "${f_line}" =~ ${g_re_comment} ]] && continue
      local f_skip="no" f_item
      for f_item in "${f_remove[@]}"
      do
        if [[ "${f_line}" == "${f_item}" ]]
        then
          f_skip="yes"
          f_present="yes"
        fi
      done
      [[ "${f_skip}" == "no" ]] && f_labels+=( "${f_line}" )
    done < "${g_manifest}"
  fi
  if [[ "${f_present}" == "no" ]]
  then
    printf 'mount-manifest-unchanged\n'
    return 0
  fi
  printf '# SymbiOS boot volumes (managed by symbios-*-partition.sh)\n' > "${g_manifest}.hdr.$$"
  {
    cat "${g_manifest}.hdr.$$"
    [[ ${#f_labels[@]} -gt 0 ]] && printf '%s\n' "${f_labels[@]}"
  } > "${g_manifest}.new.$$"
  rm -f "${g_manifest}.hdr.$$"
  chmod 0644 "${g_manifest}.new.$$" 2>/dev/null || true
  mv -f "${g_manifest}.new.$$" "${g_manifest}"
  f_log "unregistered ${f_volume} labels"
  printf 'mount-manifest-changed\n'
}

# Legacy path for installations without a manifest: the original one-shot
# checks. They stay silent when a volume is absent.
function f_boot_legacy {
  if blkid -s LABEL -o value 2>/dev/null | grep -qx 'CRYPT_LUKS_SYMBIOS_DATA'
  then
    [[ -x "${g_unlock}" ]] && "${g_unlock}"
  fi
  mount -t ext4 -o defaults,noatime,prjquota LABEL=SYMBIOS_DATA /symbios 2>/dev/null || \
    mount LABEL=SYMBIOS_DATA /symbios 2>/dev/null || true
  if [[ -x "${g_media_mount}" ]]
  then
    "${g_media_mount}" || g_echo_warn "symbios-media-mount.sh failed"
  fi
}

# Manifest path: wait for every configured label in file order. The data
# label is handled before media so the media keyfile (on /symbios) exists.
function f_boot_manifest {
  local f_label
  while IFS= read -r f_label || [[ -n "${f_label}" ]]
  do
    [[ "${f_label}" =~ ${g_re_comment} ]] && continue
    f_wait_label "${f_label}"
    case "${f_label}" in
      CRYPT_LUKS_SYMBIOS_DATA)
        if [[ -x "${g_unlock}" ]]
        then
          "${g_unlock}" || g_echo_warn "boot unlock failed"
        fi
        btrfs device scan >/dev/null 2>&1 || true
        if ! mountpoint -q /symbios 2>/dev/null
        then
          local f_dtype
          f_dtype="$(blkid -s TYPE -o value -L SYMBIOS_DATA 2>/dev/null || true)"
          if [[ "${f_dtype}" == "btrfs" ]]
          then
            mount -t btrfs -o relatime,noatime,commit=60,space_cache=v2 LABEL=SYMBIOS_DATA /symbios 2>/dev/null || \
              mount -t btrfs -o relatime,noatime,commit=60,space_cache=v2,degraded LABEL=SYMBIOS_DATA /symbios 2>/dev/null || \
              g_echo_warn "could not mount /symbios"
          else
            mount -t ext4 -o defaults,noatime,prjquota LABEL=SYMBIOS_DATA /symbios 2>/dev/null || \
              mount LABEL=SYMBIOS_DATA /symbios 2>/dev/null || \
              g_echo_warn "could not mount /symbios"
          fi
        fi
        ;;
      SYMBIOS_DATA)
        btrfs device scan >/dev/null 2>&1 || true
        if ! mountpoint -q /symbios 2>/dev/null
        then
          local f_dtype
          f_dtype="$(blkid -s TYPE -o value -L SYMBIOS_DATA 2>/dev/null || true)"
          if [[ "${f_dtype}" == "btrfs" ]]
          then
            mount -t btrfs -o relatime,noatime,commit=60,space_cache=v2 LABEL=SYMBIOS_DATA /symbios 2>/dev/null || \
              mount -t btrfs -o relatime,noatime,commit=60,space_cache=v2,degraded LABEL=SYMBIOS_DATA /symbios 2>/dev/null || \
              g_echo_warn "could not mount /symbios"
          else
            mount -t ext4 -o defaults,noatime,prjquota LABEL=SYMBIOS_DATA /symbios 2>/dev/null || \
              mount LABEL=SYMBIOS_DATA /symbios 2>/dev/null || \
              g_echo_warn "could not mount /symbios"
          fi
        fi
        ;;
      CRYPT_LUKS_SYMBIOS_MEDIA|SYMBIOS_MEDIA)
        if [[ -x "${g_media_mount}" ]]
        then
          "${g_media_mount}" || g_echo_warn "symbios-media-mount.sh failed"
        fi
        ;;
      *)
        # Arbitrary labels are only a boot gate, never mounted here.
        ;;
    esac
  done < "${g_manifest}"
}

function f_boot {
  local f_has_manifest="no" f_line
  if [[ -r "${g_manifest}" ]]
  then
    while IFS= read -r f_line || [[ -n "${f_line}" ]]
    do
      [[ "${f_line}" =~ ${g_re_comment} ]] && continue
      f_has_manifest="yes"
      break
    done < "${g_manifest}"
  fi
  if [[ "${f_has_manifest}" == "yes" ]]
  then
    f_log "boot manifest active: $(tr '\n' ' ' < "${g_manifest}")"
    f_boot_manifest
  else
    f_log "no boot manifest, using legacy one-shot mounts"
    f_boot_legacy
  fi
}

g_action="${1:-boot}"
case "${g_action}" in
  -h|--help)
    f_usage
    exit 0
    ;;
  boot)
    [[ $# -le 1 ]] || { f_usage >&2; exit 2; }
    f_boot
    ;;
  register)
    [[ $# -eq 3 ]] || { f_usage >&2; exit 2; }
    f_register "$2" "$3"
    ;;
  unregister)
    [[ $# -eq 2 ]] || { f_usage >&2; exit 2; }
    f_unregister "$2"
    ;;
  *)
    f_usage >&2
    exit 2
    ;;
esac
