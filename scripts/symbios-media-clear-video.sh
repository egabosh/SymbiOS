#!/bin/bash
# Import videos from the single inbox into the inventory-driven libraries.
# Files are staged, renamed and compressed in _work, then hard-linked into the
# configured views. Originals land in the configured upload-date archive.

function f_usage {
  cat << EOF
Usage: $(basename "$0")
No arguments. Imports media_inbox/video into the libraries derived from
media_movies, media_series and media_videos in inventory.yml.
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

# Build the video view list from inventory options. Movies and series use the
# existing media_movies/media_series paths; all other view directories are
# named by Settings -> Media. Prefixes are stored without a trailing space
# because the inventory reader trims one; add the separator at runtime.
function f_media_prefix {
  local f_word
  f_word="$(f_media_option "$1" "$2")"
  if [[ -n "${f_word}" ]]
  then
    printf '%s ' "${f_word}"
  fi
}

function f_media_views_json {
  local f_movies f_series f_musicvideos f_documentaries f_threed
  local f_movie_prefix f_series_prefix f_musicvideo_prefix f_documentary_prefix
  local f_threed_pattern

  f_movies="$(f_symbios_var media_movies '')"
  f_series="$(f_symbios_var media_series '')"
  f_musicvideos="${g_video_root}/$(f_media_option media_view_video_musicvideos 'Music Videos')"
  f_documentaries="${g_video_root}/$(f_media_option media_view_video_documentaries 'Documentaries')"
  f_threed="${g_video_root}/$(f_media_option media_view_video_3d '3D')"
  f_movie_prefix="$(f_media_prefix media_prefix_movie 'Movie')"
  f_series_prefix="$(f_media_prefix media_prefix_series 'Series')"
  f_musicvideo_prefix="$(f_media_prefix media_prefix_musicvideo 'Music')"
  f_documentary_prefix="$(f_media_prefix media_prefix_documentary 'Doc')"
  f_threed_pattern="$(f_media_option media_pattern_3d '*3D SBS')"

  jq -nc \
    --arg movies "${f_movies}" \
    --arg series "${f_series}" \
    --arg musicvideos "${f_musicvideos}" \
    --arg documentaries "${f_documentaries}" \
    --arg threed "${f_threed}" \
    --arg movie_prefix "${f_movie_prefix}" \
    --arg series_prefix "${f_series_prefix}" \
    --arg musicvideo_prefix "${f_musicvideo_prefix}" \
    --arg documentary_prefix "${f_documentary_prefix}" \
    --arg threed_pattern "${f_threed_pattern}" \
    --argjson movie_links "$(f_media_option media_links_movie 2)" \
    --argjson series_links "$(f_media_option media_links_series 3)" \
    --argjson musicvideo_links "$(f_media_option media_links_musicvideo 2)" \
    --argjson documentary_links "$(f_media_option media_links_documentary 2)" \
    --argjson threed_links "$(f_media_option media_links_3d 3)" \
    '[
      {target:$movies, prefix:$movie_prefix, pattern:"", links:$movie_links, series_dirs:false},
      {target:$series, prefix:$series_prefix, pattern:"", links:$series_links, series_dirs:true},
      {target:$musicvideos, prefix:$musicvideo_prefix, pattern:"", links:$musicvideo_links, series_dirs:false},
      {target:$documentaries, prefix:$documentary_prefix, pattern:"", links:$documentary_links, series_dirs:false},
      {target:$threed, prefix:"", pattern:$threed_pattern, links:$threed_links, series_dirs:false}
    ]'
}

f_views="$(f_media_views_json)"
f_ingest="${g_media_inbox}/$(f_media_option media_inbox_video 'video')"
[[ -d "${f_ingest}" ]] || exit 0

f_count="$(find "${f_ingest}" -mindepth 1 -maxdepth 1 \
  ! -name "${g_media_stage}" -printf '.' | wc -c)"
if (( f_count == 0 ))
then
  g_echo_note "No new videos in ${f_ingest}"
  exit 0
fi

f_media_log "Importing ${f_count} video item(s) from ${f_ingest}"
f_stage="$(f_media_stage "${f_ingest}")"

# Normalise incoming names with the WebUI-managed video rules.
f_media_rules_file video "${g_tmp}/rename-video"
"${g_media_tools_dir}/symbios-file-rename.pl" -r "${g_tmp}/rename-video" -p "${f_stage}"

# Compress in staging, before any hard link is created.
while IFS= read -r -d '' f_file
do
  "${g_media_tools_dir}/symbios-media-compress.sh" video "${f_file}" || true
done < <(find "${f_stage}" -type f \( -iname "*.mp4" -o -iname "*.mkv" \) -print0)

# Restamp compressed files, then move originals into the canonical archive.
find "${f_stage}" -exec touch {} +
mkdir -p "${g_video_upload}"
find "${f_stage}" -maxdepth 1 -type f -exec mv -t "${g_video_upload}" {} + 2>/dev/null || true

# Hard-link each archive original into its configured views.
while IFS= read -r f_view
do
  f_target="$(jq -r '.target' <<<"${f_view}")"
  f_prefix="$(jq -r '.prefix // ""' <<<"${f_view}")"
  f_pattern="$(jq -r '.pattern // ""' <<<"${f_view}")"
  f_series_dirs="$(jq -r '.series_dirs // false' <<<"${f_view}")"
  [[ -n "${f_target}" ]] || continue
  mkdir -p "${f_target}"

  if [[ -n "${f_pattern}" ]]
  then
    find "${g_video_upload}" -maxdepth 1 -type f \
      \( -name "${f_pattern}.mp4" -o -name "${f_pattern}.mkv" \) \
      -exec ln -t "${f_target}" {} + 2>/dev/null || true
  else
    find "${g_video_upload}" -maxdepth 1 -type f \
      \( -name "${f_prefix}*.mp4" -o -name "${f_prefix}*.mkv" \) \
      -exec ln -t "${f_target}" {} + 2>/dev/null || true
  fi

  # Apply the shared rename rules, then drop the import prefix in the view.
  f_media_rules_file video "${g_tmp}/rename-video"
  "${g_media_tools_dir}/symbios-file-rename.pl" -r "${g_tmp}/rename-video" -p "${f_target}"
  if [[ -n "${f_prefix}" ]]
  then
    printf 's/^%s//\n' "${f_prefix}" >"${g_tmp}/video-prefix"
    "${g_media_tools_dir}/symbios-file-rename.pl" -p "${f_target}" -r "${g_tmp}/video-prefix"
  fi

  # Series get one directory per show.
  if [[ "${f_series_dirs}" == "true" ]]
  then
    (
      cd "${f_target}" || exit 0
      find . -maxdepth 1 -type f -size +1M ! -name "*.done" -printf '%f\n' \
        | perl -pe 's/S[0-9][0-9]E[0-9][0-9].+$//' | sort -u \
        | while IFS= read -r f_serie
      do
        mkdir -p "${f_serie}"
        mv "${f_serie} S"* "${f_serie}"/ 2>/dev/null || true
      done
    )
  fi
done < <(jq -c '.[]' <<<"${f_views}")

# Legacy housekeeping on the movie view: articles to the end, then sort.
f_media_rules_file articles "${g_tmp}/rename-articles"
"${g_media_tools_dir}/symbios-file-rename.pl" -r "${g_tmp}/rename-articles" -p "${g_media_movies}"
"${g_media_tools_dir}/symbios-file-sort-az.sh" "${g_media_movies}" -i

# Restore spaces to underscores in the archive names (legacy behaviour).
(
  cd "${g_video_upload}" || exit 0
  for f_entry in *
  do
    [[ -e "${f_entry}" ]] || continue
    f_underscore="${f_entry// /_}"
    if [[ "${f_underscore}" != "${f_entry}" ]]
    then
      mv -- "${f_entry}" "${f_underscore}" 2>/dev/null || true
    fi
  done
)

# Rights: read-only libraries, writable ingress.
chgrp -R "${g_media_gid}" "${g_video_root}" 2>/dev/null || true
find "${g_video_root}" -type d -exec chmod 0755 {} \; 2>/dev/null || true
find "${g_video_root}" -type f -exec chmod 0464 {} \; 2>/dev/null || true
mkdir -p "${g_video_ingress}"
chmod -R 0775 "${g_video_ingress}"
chown "root:${g_media_gid}" "${g_video_ingress}"

# Report files without one of the configured link counts.
f_link_args=()
while IFS= read -r f_links
do
  f_link_args+=(! -links "${f_links}")
done < <(jq -r '.[].links' <<<"${f_views}" | sort -u)
find "${g_video_upload}" ! -name .vidconvdone "${f_link_args[@]}" -type f \
  | sort | f_media_notify "Anomalien in ${g_video_root}"

# Prepare the inbox for the next upload.
rm -rf "${f_stage}"
mkdir -p "${f_stage}"
chgrp -R "${g_media_gid}" "${f_ingest}" 2>/dev/null || true
chmod -R 0770 "${f_ingest}"
f_media_log "Finished video import"
exit 0
