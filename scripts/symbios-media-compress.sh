#!/bin/bash
# Compress one staged media file with the vendored legacy ffmpeg helpers.
#
# User options come from inventory.yml (WebUI-editable). The original file is
# replaced in place, so callers compress in _work before creating hard links.

function f_usage {
  cat << EOF
Usage: $(basename "$0") <audio|video> <file>
Compress one staged file before it is hard-linked into the media libraries.
Exit codes: 0 ok/skipped, 2 usage error, 1 compression failure.
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]
then
  f_usage
  exit 0
fi
if [[ $# -ne 2 ]]
then
  f_usage >&2
  exit 2
fi

g_media_script_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck disable=SC1091
# symbios-media-env.sh loads gaboshlib, which provides g_compress_audio and
# g_compress_video2. No vendored copy is needed here.
source "${g_media_script_dir}/symbios-media-env.sh"

f_kind="$1"
f_file="$2"

case "${f_kind}" in
  audio|video) ;;
  *)
    f_usage >&2
    exit 2
    ;;
esac

if [[ ! -f "${f_file}" ]]
then
  g_echo_error "File not found: ${f_file}"
  exit 1
fi

f_enabled="$(f_media_bool "$(f_media_option media_compress_enabled true)")"
f_host="$(f_media_option media_compress_host "${COMPUTENODE:-}")"
f_port="$(f_media_option media_compress_ssh_port "${COMPUTENODESSHPORT:-22}")"
f_threads="$(f_media_option media_compress_threads 0)"
if [[ "${f_kind}" == "audio" ]]
then
  f_kind_default="false"
else
  f_kind_default="true"
fi
f_kind_enabled="$(f_media_bool "$(f_media_option "media_compress_${f_kind}" "${f_kind_default}")")"

# Only remove /tmp/no-suspend when this call created it. A stamp left by
# another job must survive (the file is checked for non-empty content).
f_had_no_suspend="no"
[[ -s /tmp/no-suspend ]] && f_had_no_suspend="yes"
f_created_no_suspend="no"

function f_cleanup {
  if [[ "${f_created_no_suspend}" == "yes" ]]
  then
    rm -f /tmp/no-suspend
  fi
}
trap f_cleanup EXIT

if [[ "${f_enabled}" != "true" || "${f_kind_enabled}" != "true" ]]
then
  g_echo_note "Compression disabled for ${f_kind}: ${f_file}"
  exit 0
fi

if [[ -z "${f_host}" ]]
then
  g_echo_error "Compression enabled but media_compress_host is empty"
  exit 1
fi

if [[ "${f_kind}" == "audio" ]]
then
  g_test_mediafile "${f_file}" || exit 1
  # g_compress_audio uses the legacy fixed SSH port 33; audio compression is
  # optional and disabled for the first trial, so no port override is wired.
  g_compress_audio "${f_file}" "${f_host}"
  exit $?
fi

# Video: only files above the configured resolution use the remote path.
f_min_width="$(f_media_option media_compress_min_width 1280)"
f_min_height="$(f_media_option media_compress_min_height 720)"
f_wol_target="$(f_media_option media_compress_wol_target "")"
f_dims="$(ffprobe -v error -select_streams v:0 \
  -show_entries stream=width,height -of csv=p=0:s=x "${f_file}" 2>/dev/null)"
f_width="${f_dims%%x*}"
f_height="${f_dims##*x}"

if ! [[ "${f_width}" =~ ^[0-9]+$ && "${f_height}" =~ ^[0-9]+$ ]]
then
  g_echo_warn "No usable video stream: ${f_file}"
  exit 1
fi

if (( f_width < f_min_width || f_height < f_min_height ))
then
  g_echo_note "Video below compression threshold (${f_width}x${f_height}): ${f_file}"
  exit 0
fi

# Wake through SymbiOS' canonical WoL target so the MAC lives in one place
# (Settings -> Wake-on-LAN / power/targets.yml), not in the media options.
if [[ -n "${f_wol_target}" && "${f_had_no_suspend}" == "no" ]]
then
  date >>/tmp/no-suspend
  f_created_no_suspend="yes"
  "${g_media_tools_dir}/symbios-wol-suspend-apply.sh" --wake "${f_wol_target}" \
    >/dev/null 2>&1 || true
fi

g_compress_video2 -f "$(realpath "${f_file}")" -r "${f_host}" \
  -p "${f_port}" -t "${f_threads}"
exit $?
