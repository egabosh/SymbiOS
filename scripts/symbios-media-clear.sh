#!/bin/bash
# Manual media import entry point. Audio and video only; the legacy TMP,
# Nextcloud, games, Docker and Jellyfin blocks are intentionally excluded.

function f_usage {
  cat << EOF
Usage: $(basename "$0")
No arguments. Imports audio and video from the SymbiOS media inbox.
EOF
}

g_media_script_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck disable=SC1091
source "${g_media_script_dir}/symbios-media-env.sh"

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]
then
  f_usage
  exit 0
fi
f_no_args "$@"
f_media_require_vars || exit 1

g_lockfile
g_nice
export LC_CTYPE="de_DE.UTF-8"
mkdir -p "${g_media_log_dir}"

# Collect output from the audio import and strip ANSI colours before notify.
f_audio_out="${g_media_log_dir}/clearaudio.out"
"${g_media_tools_dir}/symbios-media-clear-audio.sh" >"${f_audio_out}" 2>&1 || true
if [[ -s "${f_audio_out}" ]]
then
  sed 's,\x1B\[[0-9;]*[a-zA-Z],,g' "${f_audio_out}" \
    | f_media_notify "Ausgaben clearaudio.sh"
fi
rm -f "${f_audio_out}"

# Video import streams its own log lines.
f_video_out="${g_media_log_dir}/clearvideo.out"
"${g_media_tools_dir}/symbios-media-clear-video.sh" >"${f_video_out}" 2>&1 || true
if [[ -s "${f_video_out}" ]]
then
  sed 's,\x1B\[[0-9;]*[a-zA-Z],,g' "${f_video_out}" \
    | f_media_notify "Ausgaben clearvideo.sh"
fi

f_media_log "symbios-media-clear.sh finished"
exit 0
