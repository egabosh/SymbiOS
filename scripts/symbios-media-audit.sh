#!/bin/bash
# Read-only compliance audit for the inventory-driven media libraries.
# Safe for cron: it never moves, links, renames or deletes media files.

function f_usage {
  cat << EOF
Usage: $(basename "$0")
No arguments. Audits hard-link counts, file names and library consistency.
Writes a dated report under the SymbiOS log dir.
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
mkdir -p "${g_media_log_dir}"

f_report="${g_media_log_dir}/audit-$(date +%Y%m%d).log"
: >"${f_report}"

# Append one timestamped finding to the dated report.
function f_report_line {
  local f_section="$1"
  local f_line="$2"
  [[ -n "${f_line}" ]] || return 0
  printf '%s | %s | %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "${f_section}" "${f_line}" \
    >>"${f_report}"
}

# Print configured audio views as name<TAB>link-count lines.
function f_audio_views {
  local f_kind="$1"
  local f_links f_artist f_artist_albums f_genre_key

  f_links="$(f_media_option media_links_audio 5)"
  case "${f_kind}" in
    music)
      f_artist="$(f_media_option media_view_music_artist 'Artists')"
      f_artist_albums="$(f_media_option media_view_music_artist_albums 'Artists [Albums Only]')"
      f_genre_key="media_view_music_genre"
      ;;
    audiobooks)
      f_artist="$(f_media_option media_view_audiobook_author 'Author')"
      f_artist_albums="$(f_media_option media_view_audiobook_author_only '.Author-Only')"
      f_genre_key="media_view_audiobook_genre"
      ;;
  esac

  printf '%s\t%s\n' \
    "${f_artist}" "${f_links}" \
    "${f_artist_albums}" "${f_links}" \
    "$(f_media_option media_view_upload_date 'Upload Date')" "${f_links}" \
    "$(f_media_option "${f_genre_key}" 'Genre')" "${f_links}" \
    "$(f_media_option media_view_sampler 'Compilations')" "${f_links}" \
    "$(f_media_option media_view_year 'Release Year')" "${f_links}"
  if [[ "${f_kind}" == "audiobooks" ]]
  then
    printf '%s\t%s\n' \
      "$(f_media_option media_view_audiobook_title 'Titles')" "${f_links}"
  fi
}

# Audit one audio kind (music or audiobooks) across all configured views.
function f_audit_audio {
  local f_kind="$1"
  local f_root="$2"
  local f_name f_links f_dir f_cd f_line
  local f_upload_view f_year_view f_artist_view f_ignore
  local f_track_ignore f_album_dir f_track f_file_count f_last_file

  while IFS=$'\t' read -r f_name f_links
  do
    f_dir="${f_root}/${f_name}"
    [[ -d "${f_dir}" ]] || continue
    find "${f_dir}" -type f ! -links "${f_links}" -printf 'Falsche Linkanzahl ('"${f_links}"') %p\n' \
      | while IFS= read -r f_line
    do
      f_report_line "${f_kind}/${f_name}" "${f_line}"
    done
    find "${f_dir}" -type f ! -name "*.m4a" ! -name "cover.jpg" ! -name "*.m3u" \
      -printf 'Ungültige Dateiendung %p\n' \
      | while IFS= read -r f_line
    do
      f_report_line "${f_kind}/${f_name}" "${f_line}"
    done
  done < <(f_audio_views "${f_kind}")

  # Empty files and directories across all views.
  local -a f_roots=()
  while IFS=$'\t' read -r f_name _
  do
    f_roots+=("${f_root}/${f_name}")
  done < <(f_audio_views "${f_kind}")
  if (( ${#f_roots[@]} > 0 ))
  then
    find "${f_roots[@]}" -empty -printf 'Leer %y %p\n' 2>/dev/null \
      | while IFS= read -r f_line
    do
      f_report_line "${f_kind}" "${f_line}"
    done
  fi

  f_upload_view="$(f_media_option media_view_upload_date 'Upload Date')"
  f_year_view="$(f_media_option media_view_year 'Release Year')"

  # Missing covers in the upload-date view.
  if [[ -d "${f_root}/${f_upload_view}" ]]
  then
    find "${f_root}/${f_upload_view}" -mindepth 2 -type d \
      | while IFS= read -r f_cd
    do
      [[ -f "${f_cd}/cover.jpg" ]] || f_report_line "${f_kind}/cover" "Fehlt: ${f_cd}"
    done

    # Duplicate album uploads.
    find "${f_root}/${f_upload_view}" -mindepth 2 -maxdepth 2 -type d -printf '%f\n' \
      | sort | uniq -d \
      | while IFS= read -r f_line
    do
      f_report_line "${f_kind}/duplicates" "CD doppelt hochgeladen: ${f_line}"
    done

    # Music albums whose track numbers do not match the file count. All
    # "tracks" lists from Settings -> Media Audit are combined here.
    if [[ "${f_kind}" == "music" ]]
    then
      f_track_ignore="${g_tmp}/media-track-ignore"
      : >"${f_track_ignore}"
      "${g_media_tools_dir}/symbios-settings-media-audit.sh" \
        file tracks "${f_track_ignore}" || true
      while IFS= read -r f_album_dir
      do
        f_file_count="$(find "${f_album_dir}" -maxdepth 1 -type f ! -name cover.jpg | wc -l)"
        f_last_file="$(find "${f_album_dir}" -maxdepth 1 -type f ! -name cover.jpg \
          -printf '%f\n' | sort | tail -n1)"
        f_track="${f_last_file%% -- *}"
        [[ "${f_track}" =~ ^[0-9]+$ ]] || continue
        if (( f_file_count != 10#${f_track} ))
        then
          f_report_line "${f_kind}/tracks" \
            "${f_album_dir} --> ${f_file_count} files, ${f_track} tracks"
        fi
      done < <(
        find "${f_root}/${f_upload_view}" -mindepth 2 -maxdepth 2 -type d \
          | grep -Ev '/SAMPLER -- |Playlists' \
          | if [[ -f "${f_track_ignore}" ]]
            then
              grep -v -f "${f_track_ignore}"
            else
              cat
            fi
      )
    fi
  fi

  # Wrong release year directory for music.
  if [[ "${f_kind}" == "music" && -d "${f_root}/${f_year_view}" ]]
  then
    find "${f_root}/${f_year_view}" -mindepth 2 -type f \
      | grep -Ev '/(19|20)[0-9]{2}/' \
      | while IFS= read -r f_line
    do
      f_report_line "${f_kind}/year" "Falsches Erscheinungsjahr: ${f_line}"
    done
  fi

  # Possible artist-name typos. All "duplicates" lists from Settings ->
  # Media Audit are combined here.
  f_ignore="${g_tmp}/media-duplicate-ignore"
  : >"${f_ignore}"
  "${g_media_tools_dir}/symbios-settings-media-audit.sh" \
    file duplicates "${f_ignore}" || true
  if [[ "${f_kind}" == "music" ]]
  then
    f_artist_view="$(f_media_option media_view_music_artist 'Artists')"
  else
    f_artist_view="$(f_media_option media_view_audiobook_author 'Author')"
  fi
  if [[ -d "${f_root}/${f_artist_view}" ]]
  then
    if [[ -f "${f_ignore}" ]]
    then
      ls "${f_root}/${f_artist_view}" | g_similar \
        | grep -v -f "${f_ignore}" \
        | while IFS= read -r f_line
      do
        f_report_line "${f_kind}/typos" "${f_line}"
      done
    else
      ls "${f_root}/${f_artist_view}" | g_similar \
        | while IFS= read -r f_line
      do
        f_report_line "${f_kind}/typos" "${f_line}"
      done
    fi
  fi
}

f_audit_audio music "${g_music_root}"
f_audit_audio audiobooks "${g_audio_root}"

# Video: originals must have one of the configured view link counts.
if [[ -d "${g_video_upload}" ]]
then
  f_video_link_args=()
  while IFS= read -r f_links
  do
    f_video_link_args+=(! -links "${f_links}")
  done < <(printf '%s\n' \
    "$(f_media_option media_links_movie 2)" \
    "$(f_media_option media_links_series 3)" \
    "$(f_media_option media_links_musicvideo 2)" \
    "$(f_media_option media_links_documentary 2)" \
    "$(f_media_option media_links_3d 3)" | sort -u)
  find "${g_video_upload}" ! -name .vidconvdone "${f_video_link_args[@]}" -type f \
    | sort \
    | while IFS= read -r f_line
  do
    f_report_line video "Anomalie: ${f_line}"
  done
fi

f_findings="$(wc -l <"${f_report}" | tr -d '[:space:]')"
if (( f_findings > 0 ))
then
  f_media_notify "Medien-Audit: ${f_findings} Auffälligkeit(en)" \
    "Bericht: ${f_report}"
else
  printf '%s | audit | keine Auffälligkeiten\n' "$(date '+%Y-%m-%d %H:%M:%S')" \
    >>"${f_report}"
fi
exit 0
