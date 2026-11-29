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

# symbios-media-env.sh - Shared environment for the media import tools.
#
# Sources gaboshlib and symbios-lib.sh, verifies the required g_* helpers and
# derives the library roots from inventory.yml. Rename and ignore rules come
# from Settings -> Rename via symbios-rename-rules.sh, not from versioned files.
# It is a library: direct execution without --help is rejected.

function f_usage {
  cat << EOF
Usage: $(basename "$0") --help
This is a library sourced by the SymbiOS media tools, not an entry point.
It exports g_media_* paths from symbios-lib.sh, verifies the gaboshlib g_*
helpers and reads editable rules through symbios-rename-rules.sh. Standalone
file helpers live in scripts/symbios-file-*.
EOF
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]
then
  if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]
  then
    f_usage
    exit 0
  fi
  echo "$(basename "$0") is a library and cannot be run directly - source it instead." >&2
  exit 1
fi

f_media_env_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [[ -r /etc/bash/gaboshlib.include ]]
then
  # shellcheck disable=SC1091
  source /etc/bash/gaboshlib.include
fi

# symbios-lib.sh is the single source of truth for all base paths. Prefer the
# sibling of this library in the deployed scripts/ tree, then PATH.
f_media_env_lib="$(dirname "${f_media_env_dir}")/symbios-lib.sh"
if [[ ! -r "${f_media_env_lib}" ]] && command -v symbios-lib.sh >/dev/null 2>&1
then
  f_media_env_lib="$(command -v symbios-lib.sh)"
fi
if [[ ! -r "${f_media_env_lib}" ]]
then
  echo "media-tools: cannot read symbios-lib.sh" >&2
  return 1 2>/dev/null || exit 1
fi
# shellcheck disable=SC1090
source "${f_media_env_lib}"

# Tool binaries live next to the scripts in git. User-facing names and options
# come from inventory.yml (Settings -> Media); rename and ignore rules are
# config-dir data managed by Settings -> Rename.
g_media_tools_dir="${f_media_env_dir}"
g_media_log_dir="${g_log_dir}/media-tools"

# Read a user option from inventory.yml. An absent key falls back to the
# built-in default declared by symbios-settings-media.sh.
function f_media_option {
  local f_key="$1"
  local f_default="${2:-}"
  local f_val

  f_val="$(f_symbios_var "${f_key}" "")"
  if [[ -z "${f_val}" || "${f_val}" == "null" ]]
  then
    f_val="${f_default}"
  fi
  printf '%s' "${f_val}"
}

# Materialise one WebUI-managed rule as a temporary file for the legacy Perl
# rename helper and grep-based ignore lists.
function f_media_rules_file {
  local f_name="$1"
  local f_file="$2"
  "${f_media_env_dir}/symbios-rename-rules.sh" file "${f_name}" "${f_file}"
}

# Normalize inventory boolean spellings to true/false.
function f_media_bool {
  case "${1,,}" in
    true|1|yes|on)
      echo "true"
      ;;
    *)
      echo "false"
      ;;
  esac
}

# The g_* helpers are part of gaboshlib on the host (loaded above); do not
# vendor a second copy here. Fail early when the required helpers are missing.
for f_helper in g_audiotagsort g_compress_audio g_compress_video2 g_lockfile \
                g_nice g_similar g_test_mediafile
do
  if ! declare -F "${f_helper}" >/dev/null 2>&1
  then
    echo "media-tools: gaboshlib helper ${f_helper} is missing" >&2
    return 1 2>/dev/null || exit 1
  fi
done

# Staging directory below each inbox. Files are moved here before renaming,
# compression and hard-linking into the libraries.
g_media_stage="_work"

# Derive library roots. The inventory audio var points at the music upload
# view, so its parent is the music library root. Video views live under the
# parent of media_movies. Audiobooks uses media_audiobooks directly.
g_music_root="$(dirname "${g_media_audio}")"
g_audio_root="${g_media_audiobooks}"
g_video_root="$(dirname "${g_media_movies}")"

g_music_upload="${g_media_audio}"
g_audio_upload="${g_audio_root}/$(f_media_option media_view_upload_date 'Upload Date')"
g_video_upload="${g_video_root}/$(f_media_option media_view_upload_date 'Upload Date')"
g_video_ingress="${g_video_root}/$(f_media_option media_view_video_ingress 'Incoming')"

# Abort rather than silently touching a legacy path when inventory is sparse.
function f_media_require_vars {
  local f_missing=""
  local f_var
  for f_var in g_media_root g_media_inbox g_media_audio g_media_audiobooks \
               g_media_movies g_media_series g_media_videos g_media_gid
  do
    [[ -n "${!f_var:-}" ]] || f_missing="${f_missing} ${f_var}"
  done
  if [[ -n "${f_missing}" ]]
  then
    g_echo_error "media-tools: missing inventory variables:${f_missing}"
    return 1
  fi
  return 0
}

# Append to the tool log and mirror to stdout.
function f_media_log {
  mkdir -p "${g_media_log_dir}"
  echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >>"${g_media_log_dir}/media-tools.log"
  g_echo "$*"
}

# Best-effort notification. Defiant's notify.sh is the SymbiOS version and
# ignores -g; the group label is kept only for parity with the legacy scripts.
function f_media_notify {
  local f_subject="$1"
  shift || true
  if command -v notify.sh >/dev/null 2>&1
  then
    printf '%s\n' "$@" | notify.sh -s "${f_subject}" -g "Share-Admin" >/dev/null 2>&1 || true
  fi
}

# Move all ingest content into the staging dir, leaving _work itself in place.
# Usage: f_media_stage <ingest_dir> ; prints the stage path.
function f_media_stage {
  local f_ingest="$1"
  local f_stage="${f_ingest}/${g_media_stage}"
  mkdir -p "${f_stage}"
  find "${f_ingest}" -mindepth 1 -maxdepth 1 ! -name "${g_media_stage}" \
    -exec mv -t "${f_stage}" {} + 2>/dev/null || true
  echo "${f_stage}"
}
