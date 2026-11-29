#!/bin/bash
# Import music and audiobooks from the single inbox into the inventory-driven
# libraries. Paths, view names and link rules come from inventory.yml through
# symbios-media-env.sh. Compression runs in _work before linking.

function f_usage {
  cat << EOF
Usage: $(basename "$0")
No arguments. Imports media_inbox/audio and media_inbox/audiobooks into the
libraries defined by media_audio and media_audiobooks in inventory.yml.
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

# Import one audio kind (music or audiobooks) into its sorted views.
function f_import_kind {
  local f_kind="$1"
  local f_lib_root f_ingest f_stage f_count
  local f_inbox_key f_inbox_default
  local f_artist f_artist_albums f_upload_date f_genre f_genre_key f_title_view
  local f_audio f_album f_rel f_new
  local -a f_dirs

  case "${f_kind}" in
    music)
      f_lib_root="${g_music_root}"
      f_inbox_key="media_inbox_audio"
      f_inbox_default="audio"
      f_artist="$(f_media_option media_view_music_artist 'Artists')"
      f_artist_albums="$(f_media_option media_view_music_artist_albums 'Artists [Albums Only]')"
      f_genre_key="media_view_music_genre"
      ;;
    audiobooks)
      f_lib_root="${g_audio_root}"
      f_inbox_key="media_inbox_audiobooks"
      f_inbox_default="audiobooks"
      f_artist="$(f_media_option media_view_audiobook_author 'Author')"
      f_artist_albums="$(f_media_option media_view_audiobook_author_only '.Author-Only')"
      f_genre_key="media_view_audiobook_genre"
      ;;
  esac

  f_ingest="${g_media_inbox}/$(f_media_option "${f_inbox_key}" "${f_inbox_default}")"
  [[ -d "${f_ingest}" ]] || return 0

  f_count="$(find "${f_ingest}" -mindepth 1 -maxdepth 1 \
    ! -name "${g_media_stage}" -printf '.' | wc -c)"
  if (( f_count == 0 ))
  then
    g_echo_note "No new ${f_kind} files in ${f_ingest}"
    return 0
  fi

  f_media_log "Importing ${f_count} ${f_kind} item(s) from ${f_ingest}"
  f_stage="$(f_media_stage "${f_ingest}")"

  # Restamp and normalise names before compression or linking.
  find "${f_stage}" -exec touch {} +
  f_media_rules_file audio "${g_tmp}/media-rename"
  "${g_media_tools_dir}/symbios-file-rename.pl" -r "${g_tmp}/media-rename" -p "${f_stage}"

  # Report anything that is not an audio file or a cover.
  find "${f_stage}" -type f ! -name "*.m4a" ! -iname "cover.jpg" -printf '%p\n' \
    | f_media_notify "Ungültige Dateien in ${f_ingest}"

  # Compress in staging. The compress script honours the inventory switches.
  while IFS= read -r -d '' f_audio
  do
    "${g_media_tools_dir}/symbios-media-compress.sh" audio "${f_audio}" || true
  done < <(find "${f_stage}" -type f \
    \( -iname "*.m4a" -o -iname "*.mp3" -o -iname "*.flac" \
       -o -iname "*.aac" -o -iname "*.wav" \) -print0)

  # g_compress_audio may rename to .m4a; restamp before sorting.
  find "${f_stage}" -exec touch {} +

  # Hard-link into the sorted views (the legacy structure is preserved).
  f_upload_date="$(f_media_option media_view_upload_date 'Upload Date')"
  f_genre="$(f_media_option "${f_genre_key}" 'Genre')"
  g_audiotagsort "${f_stage}" "${f_lib_root}" \
    "${f_artist}" "${f_artist_albums}" "${f_upload_date}" "${f_genre}" \
    "$(f_media_option media_view_sampler 'Compilations')" \
    "$(f_media_option media_view_year 'Release Year')"

  # Optional legacy parity step: flatten nested audiobook title dirs. Off by
  # default so the first trial does not rename existing library content.
  f_title_view="$(f_media_option media_view_audiobook_title 'Titles')"
  if [[ "${f_kind}" == "audiobooks" \
        && "$(f_media_bool "$(f_media_option media_audiobooks_flatten_titel false)")" == "true" \
        && -d "${f_lib_root}/${f_title_view}" ]]
  then
    (
      cd "${f_lib_root}/${f_title_view}" || exit 0
      mapfile -d '' f_dirs < <(find . -mindepth 2 -type d -print0 | sort -rz)
      for f_album in "${f_dirs[@]}"
      do
        f_rel="${f_album#./}"
        f_new="${f_rel//\// -- }"
        if [[ "${f_new}" != "${f_rel}" ]]
        then
          mv -- "${f_rel}" "${f_new}" 2>/dev/null || true
        fi
      done
      find . -type d -empty -delete
    )
  fi

  # Clean staging and prepare the inbox for the next upload.
  rm -rf "${f_stage}"
  mkdir -p "${f_stage}"
  chgrp -R "${g_media_gid}" "${f_ingest}" 2>/dev/null || true
  chmod -R 0770 "${f_ingest}"
  f_media_log "Finished ${f_kind} import"
}

f_import_kind music
f_import_kind audiobooks
exit 0
