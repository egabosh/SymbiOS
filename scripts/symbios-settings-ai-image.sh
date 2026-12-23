#!/bin/bash
# SymbiOS - Manage AI image settings (generation/edit URLs and models).
#
# Settings CLI-first architecture: the WebUI page /settings/ai-image/ is a
# thin wrapper around this script, which owns validation and the
# inventory.yml write. The inventory write goes through
# symbios-inventory.py (merge, one transaction). Empty values delete the
# key (same as the WebUI before). This domain carries no secrets; plain
# flags work, and --json-stdin takes the full field object.

function f_usage {
  cat << EOF
Usage: $(basename "$0") <command> [options]

Manage SymbiOS AI image settings (image generation and editing).

Commands:
  get [--json]                    Print current values (key=value lines,
                                  or a JSON object with --json)
  set [--image-url URL --image-model M --image-edit-url URL
       --image-edit-model M | --json-stdin] [--check]
                                  Validate and write to inventory.yml.
                                  --json-stdin reads the full field object.
                                  Empty values delete the key.
                                  --check changes nothing.
  schema                          Print the field description as JSON
                                  (for generic WebUI form rendering)
  apply [--dry-run]               Resolve consuming playbooks (or show them
                                  with --dry-run) and run each in order.
  discover [--url URL]            Query the image server's /v1/status with
                                  the stored API key and print the image
                                  model name it serves (one line).
  -h, --help                      Show this help and exit

Output: human status lines. The final line carries a machine-readable
state token (ai-image-changed / ai-image-unchanged).

Options:
  --no-apply                      Skip the automatic playbook apply after a
                                  real inventory change (smoke tests).

Exit codes:
  0  ok, or nothing to do (unchanged)
  2  validation or usage error
  1  technical error (inventory unreadable, ...)
EOF
}

# Inventory keys managed here (for apply + coverage check).
f_managed_vars="ai_image_url ai_image_model ai_image_edit_url ai_image_edit_model"

source /etc/bash/gaboshlib.include
g_symbios_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")" )" && pwd)"
source "$g_symbios_dir/symbios-lib.sh"
source "$g_symbios_dir/symbios-settings-lib.sh"

f_fields="ai_image_url ai_image_model ai_image_edit_url ai_image_edit_model"

f_command="${1:-}"
case "${f_command}" in
  -h|--help|"")
    f_usage
    exit 0
    ;;
  get|set|schema|apply|discover)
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
  {"name": "ai_image_url", "type": "url", "label": "Image server URL",
   "required": false, "default": "", "secret": false},
  {"name": "ai_image_model", "type": "text", "label": "Image model (optional, default: qwen-image-2.1-turbo)",
   "required": false, "default": "", "secret": false},
  {"name": "ai_image_edit_url", "type": "url", "label": "Image edit server URL",
   "required": false, "default": "", "secret": false},
  {"name": "ai_image_edit_model", "type": "text", "label": "Image edit model",
   "required": false, "default": "", "secret": false}
]
EOF
  exit 0
fi

# --- subcommand: discover ------------------------------------------------------

# Probe the image server's /v1/status with the stored API key and print the
# image model name it serves. The name is a label (Strata ignores the
# request's model field); this only tells the admin what the server calls its
# image model. The key resolves from the inventory's ai_apikey reference
# (central secret store or legacy plaintext), never via argv.
if [[ "${f_command}" == "discover" ]]
then
  f_disc_url=""
  while [[ $# -gt 0 ]]
  do
    case "$1" in
      --url)
        [[ $# -ge 2 ]] || f_ss_fail_usage
        f_disc_url="$2"
        shift 2
        ;;
      -h|--help)
        f_usage
        exit 0
        ;;
      *)
        echo "Unknown option for discover: $1" >&2
        f_ss_fail_usage
        ;;
    esac
  done

  f_disc_url="${f_disc_url:-$(f_symbios_var ai_image_url "")}"
  if [[ -z "${f_disc_url}" ]]
  then
    f_ss_fail_validation "No image URL - pass --url or set ai_image_url"
  fi
  [[ "${f_disc_url}" == http* ]] || f_disc_url="https://${f_disc_url}"
  f_disc_url="${f_disc_url%/}"

  # Candidates: the URL as entered, plus the /v1 variant when it is missing
  # (the settings page may hold the base URL without the API prefix).
  f_disc_candidates=("${f_disc_url}/status")
  if [[ "${f_disc_url}" != */v1 ]]
  then
    f_disc_candidates+=("${f_disc_url}/v1/status")
  fi

  # API key from the inventory reference (secret store or legacy plaintext).
  f_disc_key="$(f_secret_var ai_apikey)"

  for f_disc_cand in "${f_disc_candidates[@]}"
  do
    f_disc_args=(-sS -m 10 -H "Accept: application/json")
    [[ -n "${f_disc_key}" ]] && f_disc_args+=(-H "Authorization: Bearer ${f_disc_key}")
    if f_disc_body="$(curl "${f_disc_args[@]}" "${f_disc_cand}")"
    then
      f_disc_model="$(printf '%s' "${f_disc_body}" | jq -r '.image_generation.model // empty')"
      if [[ -n "${f_disc_model}" ]]
      then
        echo "${f_disc_model}"
        exit 0
      fi
      f_disc_last="no image model reported by ${f_disc_cand}"
    else
      f_disc_last="could not reach ${f_disc_cand}"
    fi
  done
  f_ss_fail_technical "${f_disc_last}"
fi

if [[ "${f_command}" == "get" ]]
then
  if [[ "${1:-}" == "--json" ]]
  then
    f_json="{"
    f_first="yes"
    for f_field in ${f_fields}
    do
      [[ "${f_first}" == "yes" ]] || f_json="${f_json}, "
      f_first="no"
      f_val="$(f_symbios_var "${f_field}" "")"
      f_json="${f_json}\"${f_field}\": $(printf '%s' "${f_val}" | f_json_escape)"
    done
    echo "${f_json}}"
    exit 0
  elif [[ $# -gt 0 ]]
  then
    echo "Unknown option for get: $1" >&2
    f_ss_fail_usage
  fi
  for f_field in ${f_fields}
  do
    echo "${f_field}=$(f_symbios_var "${f_field}" "")"
  done
  exit 0
fi

# --- subcommand: set -----------------------------------------------------------

f_image_url=""
f_image_model=""
f_image_edit_url=""
f_image_edit_model=""
f_given_image_url="no"
f_given_image_model="no"
f_given_image_edit_url="no"
f_given_image_edit_model="no"
f_json_stdin="no"
f_check="no"

while [[ $# -gt 0 ]]
do
  case "$1" in
    --image-url)
      [[ $# -ge 2 ]] || f_ss_fail_usage
      f_image_url="$2"
      f_given_image_url="yes"
      shift 2
      ;;
    --image-model)
      [[ $# -ge 2 ]] || f_ss_fail_usage
      f_image_model="$2"
      f_given_image_model="yes"
      shift 2
      ;;
    --image-edit-url)
      [[ $# -ge 2 ]] || f_ss_fail_usage
      f_image_edit_url="$2"
      f_given_image_edit_url="yes"
      shift 2
      ;;
    --image-edit-model)
      [[ $# -ge 2 ]] || f_ss_fail_usage
      f_image_edit_model="$2"
      f_given_image_edit_model="yes"
      shift 2
      ;;
    --json-stdin)
      f_json_stdin="yes"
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
done

if [[ "${f_given_image_url}" == "no" && "${f_given_image_model}" == "no" \
   && "${f_given_image_edit_url}" == "no" \
   && "${f_given_image_edit_model}" == "no" && "${f_json_stdin}" == "no" ]]
then
  f_ss_fail_validation "Nothing to set - pass at least one field option"
fi

if [[ "${f_json_stdin}" == "yes" ]]
then
  f_json="$(cat)"
  for f_field in ai_image_url ai_image_model ai_image_edit_url ai_image_edit_model
  do
    [[ "${f_json}" == *'"'"${f_field}"'"'* ]] || continue
    f_val="$(f_json_get "${f_json}" "${f_field}")" || f_val=""
    case "${f_field}" in
      ai_image_url)
        f_image_url="${f_val}"
        f_given_image_url="yes"
        ;;
      ai_image_model)
        f_image_model="${f_val}"
        f_given_image_model="yes"
        ;;
      ai_image_edit_url)
        f_image_edit_url="${f_val}"
        f_given_image_edit_url="yes"
        ;;
      ai_image_edit_model)
        f_image_edit_model="${f_val}"
        f_given_image_edit_model="yes"
        ;;
    esac
  done
fi

# URLs must be single-line without whitespace (the WebUI test probe adds
# https:// itself when the scheme is missing, so no scheme is required);
# models must be single-line. Empty values are allowed (delete the key).
[[ -n "${f_image_url}" ]] && f_ss_require_url "ai_image_url" "${f_image_url}"
[[ -n "${f_image_edit_url}" ]] && f_ss_require_url "ai_image_edit_url" "${f_image_edit_url}"
[[ -n "${f_image_model}" ]] && f_ss_require_single_line "ai_image_model" "${f_image_model}"
[[ -n "${f_image_edit_model}" ]] && f_ss_require_single_line "ai_image_edit_model" "${f_image_edit_model}"

# --- transactional write (empty values delete the key) -------------------------

f_merge="{"
f_merge_first="yes"
f_ss_merge_add "ai_image_url" "${f_image_url}" "${f_given_image_url}"
f_ss_merge_add "ai_image_model" "${f_image_model}" "${f_given_image_model}"
f_ss_merge_add "ai_image_edit_url" "${f_image_edit_url}" "${f_given_image_edit_url}"
f_ss_merge_add "ai_image_edit_model" "${f_image_edit_model}" "${f_given_image_edit_model}"
f_merge="${f_merge}}"

f_ss_merge "${f_merge}" "ai-image" "${f_check}"
f_ss_finish
exit $?
