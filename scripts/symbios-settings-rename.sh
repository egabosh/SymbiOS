#!/bin/bash
# SymbiOS - Manage named Perl rename rule lists.
#
# Rules are stored in <config_dir>/rename-rules.yml through symbios-config.py,
# not in the git checkout. Administrators can define any number of named rule
# blocks and assign each one a purpose. The media helpers combine all blocks
# of a purpose in stored order. A fresh host starts with the standard rule
# lists from symbios-rename-defaults.json; a stored config wins, including an
# intentionally empty rules array.
#
# Rule code is Perl passed to symbios-file-rename.pl. Keep it in config so it
# is backed up and editable from Settings -> Rename instead of versioned files.

function f_usage {
  cat << EOF
Usage: $(basename "$0") <command> [options]

Manage SymbiOS rename rule lists.

Commands:
  get [--json]                    Print all rule blocks (JSON with --json)
  set --json-stdin [--check] [--no-apply]
                                  Replace all rules from a JSON object:
                                  {"rules":[{"name":"...","kind":"...",
                                  "code":"..."}]}
  list                            Print rule names, one per line
  file <kind> <path>              Write all code of <kind> to <path>
                                  (kinds: audio, video, articles, custom)
  schema                          Print the structure as JSON
  apply [--dry-run]               No consuming playbooks (runtime reads);
                                  reports "Nothing to apply."

Purposes:
  audio      staged audio and audiobook names
  video      incoming and archived video names
  articles   legacy article-to-end pass on the movie view
  custom     stored for later use, not applied by current helpers

Rule code is Perl code passed to symbios-file-rename.pl. Review changes before
saving; a broken rule affects the next import.

Exit codes:
  0  ok / unchanged
  1  technical error
  2  usage or validation error
EOF
}

# Runtime-only config: no playbook bakes these values into state.
f_managed_vars=""

if [[ -r /etc/bash/gaboshlib.include ]]
then
  # shellcheck disable=SC1091
  source /etc/bash/gaboshlib.include
fi
g_symbios_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck disable=SC1090
source "$g_symbios_dir/symbios-lib.sh"
# shellcheck disable=SC1091
source "$g_symbios_dir/symbios-settings-lib.sh"

g_rename_config_file="rename-rules.yml"
g_rename_defaults_file="${g_symbios_dir}/symbios-rename-defaults.json"
g_rename_kinds="audio video articles custom"

# Read the config document. A missing file means "fresh host" and yields the
# shipped standard lists; a stored document wins, including an explicit empty
# rules array. Broken files are technical errors, never silently ignored.
# Legacy documents with the old audio/video/articles string keys are
# normalised in memory so old installations keep working until saved again.
function f_read_config {
  local f_path="${g_config_dir}/${g_rename_config_file}"
  local f_out
  if [[ ! -f "${f_path}" ]]
  then
    [[ -r "${g_rename_defaults_file}" ]] \
      || f_ss_fail_technical "Cannot read ${g_rename_defaults_file}"
    jq -c '.' "${g_rename_defaults_file}" \
      || f_ss_fail_technical "Invalid ${g_rename_defaults_file}"
    return 0
  fi
  f_out="$("${g_ss_dir}/symbios-config.py" --config-dir "${g_config_dir}" \
    --file "${g_rename_config_file}" get --json 2>&1)" \
    || f_ss_fail_technical "Cannot read ${g_rename_config_file}: ${f_out}"
  printf '%s' "${f_out}" | jq -c '
    if type == "object" and ((.rules | type) == "array") then
      {rules: [.rules[] | select(type == "object") | {
        name: (.name // ""), kind: (.kind // "custom"), code: (.code // "")
      }]}
    elif type == "object" and (has("audio") or has("video") or has("articles")) then
      {rules: [
        {name: "audio-main", kind: "audio", code: (.audio // "")},
        {name: "video-main", kind: "video", code: (.video // "")},
        {name: "articles-main", kind: "articles", code: (.articles // "")}
      ] | map(select(.code | type == "string"))}
    else
      {rules: []}
    end' || f_ss_fail_technical "Invalid ${g_rename_config_file} structure"
}

function f_kind_ok {
  local f_wanted="$1"
  local f_kind
  for f_kind in ${g_rename_kinds}
  do
    [[ "${f_wanted}" == "${f_kind}" ]] && return 0
  done
  return 1
}

f_command="${1:-}"
case "${f_command}" in
  -h|--help|"")
    f_usage
    exit 0
    ;;
  get|set|schema|list|file|apply)
    shift
    ;;
  *)
    echo "Unknown command: ${f_command}" >&2
    f_ss_fail_usage
    ;;
esac

case "${f_command}" in
  get)
    f_json="no"
    [[ "${1:-}" == "--json" ]] && { f_json="yes"; shift; }
    [[ $# -eq 0 ]] || f_ss_fail_usage
    f_cfg="$(f_read_config)"
    if [[ "${f_json}" == "yes" ]]
    then
      printf '%s\n' "${f_cfg}"
      exit 0
    fi
    if [[ "$(jq -r '.rules | length' <<<"${f_cfg}")" -eq 0 ]]
    then
      g_echo_note "No rename rules configured."
      exit 0
    fi
    while IFS=$'\t' read -r f_name f_kind f_code
    do
      printf '=== %s (%s) ===\n' "${f_name}" "${f_kind}"
      printf '%s\n' "${f_code}"
    done < <(jq -r '.rules[] | [.name, .kind, .code] | @tsv' <<<"${f_cfg}")
    exit 0
    ;;

  list)
    [[ $# -eq 0 ]] || f_ss_fail_usage
    jq -r '.rules[]?.name // empty' <<<"$(f_read_config)"
    exit 0
    ;;

  file)
    [[ $# -eq 2 ]] || f_ss_fail_usage
    f_kind="$1"
    f_path="$2"
    f_kind_ok "${f_kind}" || f_ss_fail_usage
    # Strip trailing newlines per block so joining cannot add empty code
    # lines. Perl accepts blank lines, but keeping them out makes the generated
    # rule file easier to read.
    jq -j --arg f_kind "${f_kind}" \
      '[.rules[]? | select(.kind == $f_kind) | (.code | sub("\n+$"; ""))]
       | join("\n")' <<<"$(f_read_config)" >"${f_path}" \
      || f_ss_fail_technical "Cannot write ${f_path}"
    exit 0
    ;;

  schema)
    [[ $# -eq 0 ]] || f_ss_fail_usage
    cat <<'EOF'
{"fields":[
  {"name":"rules[].name","type":"text","label":"Rule name",
   "required":false,"default":"","secret":false,"group":"Rename rules",
   "help":"Unique name: letters, digits, dot, hyphen or underscore."},
  {"name":"rules[].kind","type":"select","label":"Purpose",
   "required":false,"default":"","secret":false,"group":"Rename rules",
   "help":"audio, video and articles are applied by the media helpers; custom is stored for later use."},
  {"name":"rules[].code","type":"multiline","label":"Perl rules",
   "required":false,"default":"","secret":false,"group":"Rename rules",
   "help":"Perl substitutions resolved by symbios-file-rename.pl -R, one per line. Review before saving."}
]}
EOF
    exit 0
    ;;

  apply)
    f_ss_apply_cmd "$@"
    exit $?
    ;;
esac

# --- subcommand: set -----------------------------------------------------------

f_check="no"
f_json_stdin="no"
while [[ $# -gt 0 ]]
do
  case "$1" in
    --check)
      f_check="yes"
      shift
      ;;
    --no-apply)
      g_ss_no_apply="yes"
      shift
      ;;
    --json-stdin)
      f_json_stdin="yes"
      shift
      ;;
    -h|--help)
      f_usage
      exit 0
      ;;
    *)
      echo "Unknown option for set: $1" >&2
      f_ss_fail_usage
      ;;
  esac
done

[[ "${f_json_stdin}" == "yes" ]] || f_ss_fail_validation "set requires --json-stdin"

f_input="$(cat)"
jq -e 'type == "object"' <<<"${f_input}" >/dev/null 2>&1 \
  || f_ss_fail_validation "stdin must hold a JSON object"
f_unknown="$(jq -r 'keys - ["rules"] | .[]' <<<"${f_input}")"
[[ -z "${f_unknown}" ]] \
  || f_ss_fail_validation "Unknown field(s): ${f_unknown//$'\n'/, }"
jq -e 'has("rules") and (.rules | type == "array")' <<<"${f_input}" >/dev/null 2>&1 \
  || f_ss_fail_validation "rules must be an array"

# Validate every row, then write one canonical document.
f_bad="$(jq -r '
  .rules
  | to_entries[]
  | .key as $i
  | .value as $row
  | if ($row | type) != "object" then "\($i): must be an object"
    elif (($row | keys - ["name","kind","code"]) | length) > 0
      then "\($i): unknown field(s): \((($row | keys - ["name","kind","code"]) | join(",")))"
    elif (($row.name | type) != "string")
         or (($row.name | test("^[A-Za-z0-9][A-Za-z0-9._-]*$")) | not)
      then "\($i): invalid name"
    elif (($row.kind | type) != "string")
         or ((["audio","video","articles","custom"] | index($row.kind)) == null)
      then "\($i): invalid kind"
    elif (($row.code | type) != "string")
      then "\($i): code must be a string"
    else empty
    end
' <<<"${f_input}")"
[[ -z "${f_bad}" ]] || f_ss_fail_validation "Invalid rule(s): ${f_bad//$'\n'/, }"

f_dupes="$(jq -r '.rules[].name' <<<"${f_input}" | sort | uniq -d)"
[[ -z "${f_dupes}" ]] || f_ss_fail_validation "Duplicate rule name(s): ${f_dupes//$'\n'/, }"

f_doc="$(jq -c '{rules: [.rules[] | {name, kind, code}]}' <<<"${f_input}")" \
  || f_ss_fail_technical "Cannot build rename rules JSON"

f_flags=()
[[ "${f_check}" == "yes" ]] && f_flags+=(--check)
f_out="$(printf '%s' "${f_doc}" \
  | "${g_ss_dir}/symbios-config.py" --config-dir "${g_config_dir}" \
    --file "${g_rename_config_file}" write "${f_flags[@]}" 2>&1)" \
  || f_ss_fail_technical "Cannot write ${g_rename_config_file}: ${f_out}"
f_ss_result "${f_out}" "rename-rules" "${f_check}"

f_ss_finish
exit $?
