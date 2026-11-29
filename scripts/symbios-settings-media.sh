#!/bin/bash
# SymbiOS - Manage media paths and import options.
#
# Settings CLI-first architecture: the WebUI page /settings/media/ is a
# thin wrapper around this script, which owns validation and the
# inventory.yml write. The inventory write goes through
# symbios-inventory.py (merge, one transaction). See mediapaths.md and the
# AGENTS.md media rules for the semantics (read-only libraries, single
# writable inbox, group shares base) - this script only stores the values,
# directories are owned by base-services/media.yml.
#
# Import options (compression, WoL target, resolution threshold, view names,
# link counts and audiobook title flattening) are runtime reads in
# scripts/symbios-media-*.sh. They are kept out of f_managed_vars on purpose:
# no playbook bakes them into state. The WoL target references the existing
# entry from Settings -> Wake-on-LAN.

function f_usage {
  cat << EOF
Usage: $(basename "$0") <command> [options]

Manage SymbiOS media paths and import options.

Commands:
  get [--json]                    Print current values (key=value lines,
                                  or a JSON object with --json)
  set [<path-option> P ...] [<import-option> V ...] [--json-stdin] [--check]
                                  Validate and write to inventory.yml.
                                  --json-stdin reads inventory key names
                                  (booleans and numbers are accepted).
                                  Options left out keep their current
                                  value. --check changes nothing.

Path options:
  --media-root, --audio, --images, --videos, --movies, --series, --books,
  --audiobooks, --documents, --inbox, --shared

Import options:
  --compress-enabled BOOL         Enable compression globally
  --compress-host HOST            Remote compression host (empty = legacy)
  --compress-ssh-port PORT        Remote SSH port (empty = legacy)
  --compress-video BOOL           Compress staged videos
  --compress-audio BOOL           Compress staged audio
  --compress-threads N            Threads, 0 = all cores
  --compress-wol-target NAME      WoL target from Settings -> Wake-on-LAN
                                  (empty = do not wake)
  --compress-min-width N          Minimum video width to compress
  --compress-min-height N         Minimum video height to compress
  --audiobooks-flatten-titel BOOL Flatten nested audiobook title dirs

View options:
  --inbox-audio/--inbox-audiobooks/--inbox-video NAME
  --view-upload-date NAME         Shared upload-date directory
  --view-music-artist NAME        --view-music-artist-albums NAME
  --view-music-genre NAME         --view-sampler NAME --view-year NAME
  --view-audiobook-author NAME    --view-audiobook-author-only NAME
  --view-audiobook-genre NAME     --view-audiobook-title NAME
  --view-video-ingress NAME       --view-video-musicvideos NAME
  --view-video-documentaries NAME --view-video-3d NAME
  --prefix-movie TEXT             --prefix-series TEXT
  --prefix-musicvideo TEXT        --prefix-documentary TEXT
  --pattern-3d GLOB               --links-audio N --links-movie N
  --links-series N                --links-musicvideo N
  --links-documentary N           --links-3d N
                                  Prefixes are single words; the import adds
                                  the separating space. Empty disables one.

Other commands:
  schema                          Print the field description as JSON
                                  (for generic WebUI form rendering)
  apply [--dry-run]               Resolve consuming playbooks (or show them
                                  with --dry-run) and run each in order.
  -h, --help                      Show this help and exit

Output: human status lines. The final line carries a machine-readable
state token (media-changed / media-unchanged).

Options:
  --no-apply                      Skip the automatic playbook apply after a
                                  real inventory change (smoke tests).

Exit codes:
  0  ok, or nothing to do (unchanged)
  2  validation or usage error (empty or relative path, ...)
  1  technical error (inventory unreadable, ...)
EOF
}

# Inventory keys managed here (for apply + coverage check). Import options are
# runtime reads and intentionally absent: no playbook bakes them into state.
f_managed_vars="media_root media_audio media_images media_videos media_movies media_series media_books media_audiobooks media_documents media_inbox media_shared"

source /etc/bash/gaboshlib.include
g_symbios_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")" )" && pwd)"
source "$g_symbios_dir/symbios-lib.sh"
source "$g_symbios_dir/symbios-settings-lib.sh"

# Domain fields in stable order: "inventory-key|flag-name".
f_fields="media_root|--media-root media_audio|--audio media_images|--images media_videos|--videos media_movies|--movies media_series|--series media_books|--books media_audiobooks|--audiobooks media_documents|--documents media_inbox|--inbox media_shared|--shared media_compress_enabled|--compress-enabled media_compress_host|--compress-host media_compress_ssh_port|--compress-ssh-port media_compress_video|--compress-video media_compress_audio|--compress-audio media_compress_threads|--compress-threads media_compress_wol_target|--compress-wol-target media_compress_min_width|--compress-min-width media_compress_min_height|--compress-min-height media_audiobooks_flatten_titel|--audiobooks-flatten-titel media_inbox_audio|--inbox-audio media_inbox_audiobooks|--inbox-audiobooks media_inbox_video|--inbox-video media_view_upload_date|--view-upload-date media_view_music_artist|--view-music-artist media_view_music_artist_albums|--view-music-artist-albums media_view_music_genre|--view-music-genre media_view_sampler|--view-sampler media_view_year|--view-year media_view_audiobook_author|--view-audiobook-author media_view_audiobook_author_only|--view-audiobook-author-only media_view_audiobook_genre|--view-audiobook-genre media_view_audiobook_title|--view-audiobook-title media_view_video_ingress|--view-video-ingress media_view_video_musicvideos|--view-video-musicvideos media_view_video_documentaries|--view-video-documentaries media_view_video_3d|--view-video-3d media_prefix_movie|--prefix-movie media_prefix_series|--prefix-series media_prefix_musicvideo|--prefix-musicvideo media_prefix_documentary|--prefix-documentary media_pattern_3d|--pattern-3d media_links_audio|--links-audio media_links_movie|--links-movie media_links_series|--links-series media_links_musicvideo|--links-musicvideo media_links_documentary|--links-documentary media_links_3d|--links-3d"

function f_field_type {
  case "$1" in
    media_compress_enabled|media_compress_video|media_compress_audio|media_audiobooks_flatten_titel)
      echo "bool"
      ;;
    media_compress_threads|media_compress_min_width|media_compress_min_height|\
media_links_audio|media_links_movie|media_links_series|media_links_musicvideo|\
media_links_documentary|media_links_3d)
      echo "number"
      ;;
    *)
      echo "text"
      ;;
  esac
}

function f_field_default {
  case "$1" in
    media_compress_enabled|media_compress_video)
      echo "true"
      ;;
    media_compress_audio|media_audiobooks_flatten_titel)
      echo "false"
      ;;
    media_compress_threads)
      echo "0"
      ;;
    media_compress_min_width)
      echo "1280"
      ;;
    media_compress_min_height)
      echo "720"
      ;;
    media_inbox_audio)
      echo "audio"
      ;;
    media_inbox_audiobooks)
      echo "audiobooks"
      ;;
    media_inbox_video)
      echo "video"
      ;;
    media_view_upload_date)
      echo "Upload Date"
      ;;
    media_view_music_artist)
      echo "Artists"
      ;;
    media_view_music_artist_albums)
      echo "Artists [Albums Only]"
      ;;
    media_view_music_genre|media_view_audiobook_genre)
      echo "Genre"
      ;;
    media_view_sampler)
      echo "Compilations"
      ;;
    media_view_year)
      echo "Release Year"
      ;;
    media_view_audiobook_author)
      echo "Author"
      ;;
    media_view_audiobook_author_only)
      echo ".Author-Only"
      ;;
    media_view_audiobook_title)
      echo "Titles"
      ;;
    media_view_video_ingress)
      echo "Incoming"
      ;;
    media_view_video_musicvideos)
      echo "Music Videos"
      ;;
    media_view_video_documentaries)
      echo "Documentaries"
      ;;
    media_view_video_3d)
      echo "3D"
      ;;
    media_prefix_movie)
      echo "Movie"
      ;;
    media_prefix_series)
      echo "Series"
      ;;
    media_prefix_musicvideo)
      echo "Music"
      ;;
    media_prefix_documentary)
      echo "Doc"
      ;;
    media_pattern_3d)
      echo "*3D SBS"
      ;;
    media_links_audio)
      echo "5"
      ;;
    media_links_movie|media_links_musicvideo|media_links_documentary)
      echo "2"
      ;;
    media_links_series|media_links_3d)
      echo "3"
      ;;
    *)
      echo ""
      ;;
  esac
}

# Extract a JSON scalar (string, bool or number) for one inventory key.
# jq handles escaped strings and keeps false / empty strings distinct from a
# missing key (the marker makes even an empty value detectable).
function f_json_scalar {
  local f_val
  f_val="$(jq -r --arg f_key "$1" \
    'if has($f_key) then "__SET__" + (.[$f_key] | tostring) else "" end' \
    <<<"$2")" || return 1
  [[ "${f_val:0:7}" == "__SET__" ]] || return 1
  printf '%s' "${f_val:7}"
}

f_command="${1:-}"
case "${f_command}" in
  -h|--help|"")
    f_usage
    exit 0
    ;;
  get|set|schema|apply)
    shift
    ;;
  *)
    echo "Unknown command: ${f_command}" >&2
    f_ss_fail_usage
    ;;
esac

if [[ "${f_command}" == "apply" ]]
then
  f_ss_apply_cmd "$@"
  exit $?
fi

if [[ "${f_command}" == "schema" ]]
then
  cat << 'EOF'
[
  {"name": "media_root", "type": "path", "label": "Media root",
   "required": true, "default": "/symbios/media", "secret": false,
   "group": "Library paths",
   "help": "Base directory for all media libraries. Changing it does not move existing files."},
  {"name": "media_audio", "type": "path", "label": "Audio library",
   "required": true, "default": "/symbios/media/Upload Date", "secret": false,
   "group": "Library paths",
   "help": "Where the structured music library is linked."},
  {"name": "media_images", "type": "path", "label": "Images library",
   "required": true, "default": "/symbios/media/images", "secret": false,
   "group": "Library paths",
   "help": "Read-only image library used by media consumers."},
  {"name": "media_videos", "type": "path", "label": "Videos library",
   "required": true, "default": "/symbios/media/videos", "secret": false,
   "group": "Library paths",
   "help": "Base directory for video libraries and downloads."},
  {"name": "media_movies", "type": "path", "label": "Movies library",
   "required": true, "default": "/symbios/media/videos/Movies", "secret": false,
   "group": "Library paths",
   "help": "Structured movie library; imports create hard links here."},
  {"name": "media_series", "type": "path", "label": "Series library",
   "required": true, "default": "/symbios/media/videos/Series", "secret": false,
   "group": "Library paths",
   "help": "Structured series library; imports create hard links here."},
  {"name": "media_books", "type": "path", "label": "Books library",
   "required": true, "default": "/symbios/media/books", "secret": false,
   "group": "Library paths",
   "help": "E-book library."},
  {"name": "media_audiobooks", "type": "path", "label": "Audiobooks library",
   "required": true, "default": "/symbios/media/audiobooks", "secret": false,
   "group": "Library paths",
   "help": "Spoken-word library; separate from music."},
  {"name": "media_documents", "type": "path", "label": "Documents archive",
   "required": true, "default": "/symbios/media/documents", "secret": false,
   "group": "Library paths",
   "help": "Document archive used by Paperless and Nextcloud."},
  {"name": "media_inbox", "type": "path", "label": "Inbox",
   "required": true, "default": "/symbios/media/inbox", "secret": false,
   "group": "Library paths",
   "help": "Single upload root; imports read from subdirectories below it."},
  {"name": "media_shared", "type": "path", "label": "Shares base",
   "required": true, "default": "/symbios/media/shared", "secret": false,
   "group": "Library paths",
   "help": "Base directory for group shares and private home folders."},
  {"name": "media_compress_enabled", "type": "bool", "label": "Enable compression",
   "required": false, "default": true, "secret": false,
   "group": "Compression",
   "help": "Master switch for the compression step during imports."},
  {"name": "media_compress_host", "type": "text", "label": "Compression host",
   "required": false, "default": "", "secret": false,
   "group": "Compression",
   "help": "SSH host that runs video compression; empty uses the legacy fallback.",
   "note": "Empty keeps the legacy COMPUTENODE fallback."},
  {"name": "media_compress_ssh_port", "type": "text", "label": "Compression SSH port",
   "required": false, "default": "", "secret": false,
   "group": "Compression",
   "help": "SSH port on the compression host; empty uses the legacy fallback.",
   "pattern": "^[0-9]{0,5}$", "note": "Empty keeps the legacy port fallback."},
  {"name": "media_compress_video", "type": "bool", "label": "Compress videos",
   "required": false, "default": true, "secret": false,
   "group": "Compression",
   "help": "Compress video files before they are linked into the library."},
  {"name": "media_compress_audio", "type": "bool", "label": "Compress audio",
   "required": false, "default": false, "secret": false,
   "group": "Compression",
   "help": "Compress audio files before linking; off by default to preserve quality."},
  {"name": "media_compress_threads", "type": "number", "label": "Compression threads",
   "required": false, "default": 0, "secret": false,
   "group": "Compression",
   "help": "Encoder threads; 0 lets the encoder choose automatically.",
   "note": "0 = all cores."},
  {"name": "media_compress_wol_target", "type": "text", "label": "Wake-on-LAN target",
   "required": false, "default": "", "secret": false,
   "group": "Compression",
   "help": "Wake-on-LAN target used to start the compression host; empty disables waking.",
   "pattern": "^[a-z0-9][a-z0-9-]*$|$",
   "note": "Name of an existing target from Settings -> Wake-on-LAN; empty disables waking."},
  {"name": "media_compress_min_width", "type": "number", "label": "Minimum video width",
   "required": false, "default": 1280, "secret": false,
   "group": "Compression",
   "help": "Videos narrower than this are left untouched."},
  {"name": "media_compress_min_height", "type": "number", "label": "Minimum video height",
   "required": false, "default": 720, "secret": false,
   "group": "Compression",
   "help": "Videos shorter than this are left untouched."},
  {"name": "media_audiobooks_flatten_titel", "type": "bool",
   "label": "Flatten audiobook title directories",
   "required": false, "default": false, "secret": false,
   "group": "Import & inbox",
   "help": "Remove the title directory level from audiobook hard links."},
  {"name": "media_inbox_audio", "type": "text", "label": "Audio inbox directory",
   "required": false, "default": "audio", "secret": false,
   "group": "Import & inbox",
   "help": "Subdirectory of the inbox that receives music uploads."},
  {"name": "media_inbox_audiobooks", "type": "text", "label": "Audiobook inbox directory",
   "required": false, "default": "audiobooks", "secret": false,
   "group": "Import & inbox",
   "help": "Subdirectory of the inbox that receives audiobook uploads."},
  {"name": "media_inbox_video", "type": "text", "label": "Video inbox directory",
   "required": false, "default": "video", "secret": false,
   "group": "Import & inbox",
   "help": "Subdirectory of the inbox that receives video uploads."},
  {"name": "media_view_upload_date", "type": "text", "label": "Upload date view",
   "required": false, "default": "Upload Date", "secret": false,
   "group": "Shared views",
   "help": "Chronological view created for music, audiobooks and video originals.",
   "note": "Shared upload-date directory for music, audiobooks and video originals."},
  {"name": "media_view_music_artist", "type": "text", "label": "Music artist view",
   "required": false, "default": "Artists", "secret": false,
   "group": "Music views",
   "help": "Directory name for the view grouped by artist."},
  {"name": "media_view_music_artist_albums", "type": "text",
   "label": "Music artist albums view",
   "required": false, "default": "Artists [Albums Only]", "secret": false,
   "group": "Music views",
   "help": "Directory name for the artist view that excludes compilations."},
  {"name": "media_view_music_genre", "type": "text", "label": "Music genre view",
   "required": false, "default": "Genre", "secret": false,
   "group": "Music views",
   "help": "Directory name for the music genre view."},
  {"name": "media_view_sampler", "type": "text", "label": "Sampler view",
   "required": false, "default": "Compilations", "secret": false,
   "group": "Music views",
   "help": "Directory name for compilation albums."},
  {"name": "media_view_year", "type": "text", "label": "Release year view",
   "required": false, "default": "Release Year", "secret": false,
   "group": "Music views",
   "help": "Directory name for the release-year view."},
  {"name": "media_view_audiobook_author", "type": "text", "label": "Audiobook author view",
   "required": false, "default": "Author", "secret": false,
   "group": "Audiobook views",
   "help": "Directory name for the author view."},
  {"name": "media_view_audiobook_author_only", "type": "text",
   "label": "Audiobook author-only view",
   "required": false, "default": ".Author-Only", "secret": false,
   "group": "Audiobook views",
   "help": "Directory name for the author view without compilations."},
  {"name": "media_view_audiobook_genre", "type": "text", "label": "Audiobook genre view",
   "required": false, "default": "Genre", "secret": false,
   "group": "Audiobook views",
   "help": "Directory name for the audiobook genre view."},
  {"name": "media_view_audiobook_title", "type": "text", "label": "Audiobook title view",
   "required": false, "default": "Titles", "secret": false,
   "group": "Audiobook views",
   "help": "Directory name for the title view."},
  {"name": "media_view_video_ingress", "type": "text", "label": "Video ingress directory",
   "required": false, "default": "Incoming", "secret": false,
   "group": "Video views",
   "help": "Directory where unclassified video imports land first."},
  {"name": "media_view_video_musicvideos", "type": "text", "label": "Music videos view",
   "required": false, "default": "Music Videos", "secret": false,
   "group": "Video views",
   "help": "Directory name for music videos."},
  {"name": "media_view_video_documentaries", "type": "text", "label": "Documentaries view",
   "required": false, "default": "Documentaries", "secret": false,
   "group": "Video views",
   "help": "Directory name for documentaries."},
  {"name": "media_view_video_3d", "type": "text", "label": "3D view",
   "required": false, "default": "3D", "secret": false,
   "group": "Video views",
   "help": "Directory name for 3D videos."},
  {"name": "media_prefix_movie", "type": "text", "label": "Movie import prefix",
   "required": false, "default": "Movie", "secret": false,
   "group": "Import prefixes",
   "help": "Word prepended to imported movie files; the script adds the separator."},
  {"name": "media_prefix_series", "type": "text", "label": "Series import prefix",
   "required": false, "default": "Series", "secret": false,
   "group": "Import prefixes",
   "help": "Word prepended to imported series files; the script adds the separator."},
  {"name": "media_prefix_musicvideo", "type": "text", "label": "Music video import prefix",
   "required": false, "default": "Music", "secret": false,
   "group": "Import prefixes",
   "help": "Word prepended to imported music videos; the script adds the separator."},
  {"name": "media_prefix_documentary", "type": "text", "label": "Documentary import prefix",
   "required": false, "default": "Doc", "secret": false,
   "group": "Import prefixes",
   "help": "Word prepended to imported documentaries; the script adds the separator."},
  {"name": "media_pattern_3d", "type": "text", "label": "3D file pattern",
   "required": false, "default": "*3D SBS", "secret": false,
   "group": "Import prefixes",
   "help": "Filename pattern that marks a video as 3D."},
  {"name": "media_links_audio", "type": "number", "label": "Audio link count",
   "required": false, "default": 5, "secret": false,
   "group": "Link counts",
   "help": "Number of hard links created for each music or audiobook file."},
  {"name": "media_links_movie", "type": "number", "label": "Movie link count",
   "required": false, "default": 2, "secret": false,
   "group": "Link counts",
   "help": "Number of hard links created for each movie file."},
  {"name": "media_links_series", "type": "number", "label": "Series link count",
   "required": false, "default": 3, "secret": false,
   "group": "Link counts",
   "help": "Number of hard links created for each series file."},
  {"name": "media_links_musicvideo", "type": "number", "label": "Music video link count",
   "required": false, "default": 2, "secret": false,
   "group": "Link counts",
   "help": "Number of hard links created for each music video."},
  {"name": "media_links_documentary", "type": "number", "label": "Documentary link count",
   "required": false, "default": 2, "secret": false,
   "group": "Link counts",
   "help": "Number of hard links created for each documentary."},
  {"name": "media_links_3d", "type": "number", "label": "3D link count",
   "required": false, "default": 3, "secret": false,
   "group": "Link counts",
   "help": "Number of hard links created for each 3D video."}
]
EOF
  exit 0
fi

if [[ "${f_command}" == "get" ]]
then
  if [[ "${1:-}" == "--json" ]]
  then
    f_json="{"
    f_first="yes"
    for f_pair in ${f_fields}
    do
      f_key="${f_pair%%|*}"
      [[ "${f_first}" == "yes" ]] || f_json="${f_json}, "
      f_first="no"
      f_val="$(f_symbios_var "${f_key}" "$(f_field_default "${f_key}")")"
      case "$(f_field_type "${f_key}")" in
        bool)
          f_val="$(f_ss_parse_bool "${f_val}")" || f_val="$(f_field_default "${f_key}")"
          f_json="${f_json}\"${f_key}\": ${f_val}"
          ;;
        number)
          [[ "${f_val}" =~ ^[0-9]+$ ]] || f_val="$(f_field_default "${f_key}")"
          f_json="${f_json}\"${f_key}\": ${f_val}"
          ;;
        *)
          f_json="${f_json}\"${f_key}\": $(printf '%s' "${f_val}" | f_json_escape)"
          ;;
      esac
    done
    echo "${f_json}}"
    exit 0
  elif [[ $# -gt 0 ]]
  then
    echo "Unknown option for get: $1" >&2
    f_ss_fail_usage
  fi
  for f_pair in ${f_fields}
  do
    f_key="${f_pair%%|*}"
    echo "${f_key}=$(f_symbios_var "${f_key}" "$(f_field_default "${f_key}")")"
  done
  exit 0
fi

# --- subcommand: set -----------------------------------------------------------

f_check="no"
f_given_any="no"
# Shell variables per key are created via printf -v (never eval: values
# come from WebUI forms and may hold quotes or $()+backticks), and read
# back via indirect expansion. The field list above stays the single
# source of truth.
for f_pair in ${f_fields}
do
  f_key="${f_pair%%|*}"
  printf -v "f_val_${f_key}" '%s' ""
  printf -v "f_given_${f_key}" '%s' "no"
done

while [[ $# -gt 0 ]]
do
  f_matched="no"
  for f_pair in ${f_fields}
  do
    f_key="${f_pair%%|*}"
    f_flag="${f_pair#*|}"
    if [[ "$1" == "${f_flag}" ]]
    then
      [[ $# -ge 2 ]] || f_ss_fail_usage
      printf -v "f_val_${f_key}" '%s' "$2"
      printf -v "f_given_${f_key}" '%s' "yes"
      f_given_any="yes"
      f_matched="yes"
      shift 2
      break
    fi
  done
  if [[ "${f_matched}" == "no" ]]
  then
    case "$1" in
      --json-stdin)
        # Full field object for generic callers (keys are inventory names).
        f_json="$(cat)"
        for f_pair in ${f_fields}
        do
          f_key="${f_pair%%|*}"
          [[ "${f_json}" == *'"'"${f_key}"'"'* ]] || continue
          f_val="$(f_json_scalar "${f_key}" "${f_json}")" || continue
          printf -v "f_val_${f_key}" '%s' "${f_val}"
          printf -v "f_given_${f_key}" '%s' "yes"
          f_given_any="yes"
        done
        shift
        ;;
      --no-apply)
        g_ss_no_apply="yes"
        shift
        ;;
      --check)
        f_check="yes"
        shift
        ;;
      -h|--help)
        f_usage
        exit 0
        ;;
      *)
        echo "Unknown option: $1" >&2
        f_ss_fail_usage
        ;;
    esac
  fi
done

[[ "${f_given_any}" == "yes" ]] \
  || f_ss_fail_validation "Nothing to set - pass at least one option"

# Validate by field type. Paths stay strict; booleans are normalised, numbers
# get range checks, and empty host/port/WoL target values keep their legacy
# fallbacks (no wake for an empty target). View names are restricted to a
# single path component so inventory cannot redirect imports outside the tree.
for f_pair in ${f_fields}
do
  f_key="${f_pair%%|*}"
  f_ref="f_given_${f_key}"
  f_given="${!f_ref}"
  [[ "${f_given}" == "yes" ]] || continue
  f_ref="f_val_${f_key}"
  f_val="${!f_ref}"
  f_type="$(f_field_type "${f_key}")"

  case "${f_type}" in
    bool)
      if ! f_normal="$(f_ss_parse_bool "${f_val}")"
      then
        f_ss_fail_validation "${f_key} must be true or false"
      fi
      printf -v "f_val_${f_key}" '%s' "${f_normal}"
      ;;
    number)
      [[ "${f_val}" =~ ^[0-9]+$ ]] \
        || f_ss_fail_validation "${f_key} must be a non-negative integer"
      f_num=$((10#${f_val}))
      case "${f_key}" in
        media_compress_min_width|media_compress_min_height|media_links_*)
          (( f_num > 0 )) \
            || f_ss_fail_validation "${f_key} must be greater than 0"
          ;;
      esac
      printf -v "f_val_${f_key}" '%s' "${f_num}"
      ;;
    text)
      case "${f_key}" in
        media_compress_ssh_port)
          if [[ -n "${f_val}" ]]
          then
            [[ "${f_val}" =~ ^[0-9]+$ ]] \
              || f_ss_fail_validation "${f_key} must be a port number"
            f_num=$((10#${f_val}))
            (( f_num >= 1 && f_num <= 65535 )) \
              || f_ss_fail_validation "${f_key} must be between 1 and 65535"
            printf -v "f_val_${f_key}" '%s' "${f_num}"
          fi
          ;;
        media_compress_wol_target)
          if [[ -n "${f_val}" && ! "${f_val}" =~ ^[a-z0-9][a-z0-9-]*$ ]]
          then
            f_ss_fail_validation "${f_key} must be a WoL target name"
          fi
          ;;
        media_compress_host)
          [[ "${f_val}" =~ ^[A-Za-z0-9._-]*$ ]] \
            || f_ss_fail_validation "${f_key} must be a hostname"
          ;;
        media_inbox_*|media_view_*)
          if [[ -z "${f_val}" || "${f_val}" == */* || "${f_val}" == *$'\n'* \
                || "${f_val}" == "." || "${f_val}" == ".." \
                || "${f_val}" =~ ^[[:space:]] || "${f_val}" =~ [[:space:]]$ ]]
          then
            f_ss_fail_validation "${f_key} must be a single directory or file name"
          fi
          ;;
        media_prefix_*)
          if [[ "${f_val}" == */* || "${f_val}" == *$'\n'* \
                || "${f_val}" =~ ^[[:space:]] || "${f_val}" =~ [[:space:]]$ ]]
          then
            f_ss_fail_validation "${f_key} must not contain a slash, newline or edge space"
          fi
          ;;
        media_pattern_3d)
          if [[ -z "${f_val}" || "${f_val}" == */* || "${f_val}" == *$'\n'* ]]
          then
            f_ss_fail_validation "${f_key} must be a file pattern"
          fi
          ;;
        *)
          [[ -n "${f_val}" ]] \
            || f_ss_fail_validation "Media path for ${f_key} is required"
          if [[ "${f_val}" != /* || "${f_val}" == *$'\n'* ]]
          then
            f_ss_fail_validation "Media path for ${f_key} must be an absolute single-line path"
          fi
          ;;
      esac
      ;;
  esac
done

# --- transactional write -------------------------------------------------------

f_merge="{"
f_merge_first="yes"
for f_pair in ${f_fields}
do
  f_key="${f_pair%%|*}"
  f_ref="f_given_${f_key}"
  f_given="${!f_ref}"
  [[ "${f_given}" == "yes" ]] || continue
  f_ref="f_val_${f_key}"
  f_val="${!f_ref}"
  [[ "${f_merge_first}" == "yes" ]] || f_merge="${f_merge}, "
  f_merge_first="no"
  case "$(f_field_type "${f_key}")" in
    bool|number)
      # Real JSON booleans/numbers let the generic WebUI compare typed values
      # with `get --json`; quoted strings would re-save on every form submit.
      f_merge="${f_merge}\"${f_key}\": ${f_val}"
      ;;
    *)
      f_merge="${f_merge}\"${f_key}\": $(printf '%s' "${f_val}" | f_json_escape)"
      ;;
  esac
done
f_merge="${f_merge}}"

f_ss_merge "${f_merge}" "media" "${f_check}"
f_ss_finish
exit $?
