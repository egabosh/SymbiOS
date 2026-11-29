#!/bin/bash
# SymbiOS - Manage named ignore lists for the media audit.
#
# Lists are stored in <config_dir>/media-audit.yml through symbios-config.py.
# Administrators can define any number of named lists and assign each one a
# purpose. The audit materialises all lists of a purpose as a grep pattern
# file. No defaults are shipped: a fresh host has no ignore lists.

function f_usage {
  cat << EOF
Usage: $(basename "$0") <command> [options]

Manage SymbiOS media-audit ignore lists.

Commands:
  get [--json]                    Print all lists (JSON object with --json)
  set --json-stdin [--check] [--no-apply]
                                  Replace all lists from a JSON object:
                                  {"lists":[{"name":"...","kind":"...",
                                  "patterns":"..."}]}
  list                            Print list names, one per line
  file <kind> <path>              Write all patterns of <kind> to <path>
                                  (kinds: tracks, duplicates, custom)
  schema                          Print the structure as JSON
  apply [--dry-run]               No consuming playbooks (runtime reads);
                                  reports "Nothing to apply."

Patterns are grep regular expressions, one per line. Lists with kind
"tracks" filter the album track-number check; lists with kind "duplicates"
filter the artist-typo check. "custom" lists are stored for future checks.
Empty patterns are allowed.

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

g_audit_config_file="media-audit.yml"
g_audit_kinds="tracks duplicates custom"

# Read the config document. A missing file is an empty list collection; a
# broken file is a technical error, never silently ignored.
function f_read_config {
  local f_path="${g_config_dir}/${g_audit_config_file}"
  local f_out
  [[ -f "${f_path}" ]] || { printf '%s' '{"lists":[]}'; return 0; }
  f_out="$("${g_ss_dir}/symbios-config.py" --config-dir "${g_config_dir}" \
    --file "${g_audit_config_file}" get --json 2>&1)" \
    || f_ss_fail_technical "Cannot read ${g_audit_config_file}: ${f_out}"
  # Normalise legacy/empty documents to the expected shape.
  printf '%s' "${f_out}" \
    | jq -c 'if type == "object" and ((.lists | type) == "array") then {lists: .lists} else {lists: []} end' \
    || f_ss_fail_technical "Invalid ${g_audit_config_file} structure"
}

function f_kind_ok {
  local f_wanted="$1"
  local f_kind
  for f_kind in ${g_audit_kinds}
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
    if [[ "$(jq -r '.lists | length' <<<"${f_cfg}")" -eq 0 ]]
    then
      g_echo_note "No ignore lists configured."
      exit 0
    fi
    while IFS=$'\t' read -r f_name f_kind f_patterns
    do
      printf '=== %s (%s) ===\n' "${f_name}" "${f_kind}"
      printf '%s\n' "${f_patterns}"
    done < <(jq -r '.lists[] | [.name, .kind, .patterns] | @tsv' <<<"${f_cfg}")
    exit 0
    ;;

  list)
    [[ $# -eq 0 ]] || f_ss_fail_usage
    jq -r '.lists[]?.name // empty' <<<"$(f_read_config)"
    exit 0
    ;;

  file)
    [[ $# -eq 2 ]] || f_ss_fail_usage
    f_kind="$1"
    f_path="$2"
    f_kind_ok "${f_kind}" || f_ss_fail_usage
    # Strip trailing newlines per list so joining cannot create an empty
    # pattern line: grep -v -f with an empty pattern filters everything.
    jq -j --arg f_kind "${f_kind}" \
      '[.lists[]? | select(.kind == $f_kind) | (.patterns | sub("\n+$"; ""))]
       | join("\n")' <<<"$(f_read_config)" >"${f_path}" \
      || f_ss_fail_technical "Cannot write ${f_path}"
    exit 0
    ;;

  schema)
    [[ $# -eq 0 ]] || f_ss_fail_usage
    cat <<'EOF'
{"fields":[
  {"name":"lists[].name","type":"text","label":"List name",
   "required":false,"default":"","secret":false,"group":"Ignore lists",
   "help":"Unique lowercase name for this list."},
  {"name":"lists[].kind","type":"select","label":"Purpose",
   "required":false,"default":"","secret":false,"group":"Ignore lists",
   "help":"tracks filters album track checks, duplicates filters artist typo checks, custom is unused for now."},
  {"name":"lists[].patterns","type":"multiline","label":"Patterns",
   "required":false,"default":"","secret":false,"group":"Ignore lists",
   "help":"One grep regular expression per line. Leave empty for no patterns."}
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
f_unknown="$(jq -r 'keys - ["lists"] | .[]' <<<"${f_input}")"
[[ -z "${f_unknown}" ]] \
  || f_ss_fail_validation "Unknown field(s): ${f_unknown//$'\n'/, }"
jq -e 'has("lists") and (.lists | type == "array")' <<<"${f_input}" >/dev/null 2>&1 \
  || f_ss_fail_validation "lists must be an array"

# Validate every row, then write one canonical document.
f_bad="$(jq -r '
  .lists
  | to_entries[]
  | .key as $i
  | .value as $row
  | if ($row | type) != "object" then "\($i): must be an object"
    elif (($row | keys - ["name","kind","patterns"]) | length) > 0
      then "\($i): unknown field(s): \((($row | keys - ["name","kind","patterns"]) | join(",")))"
    elif (($row.name | type) != "string")
         or (($row.name | test("^[a-z0-9][a-z0-9_-]*$")) | not)
      then "\($i): invalid name"
    elif (($row.kind | type) != "string")
         or ((["tracks","duplicates","custom"] | index($row.kind)) == null)
      then "\($i): invalid kind"
    elif (($row.patterns | type) != "string")
      then "\($i): patterns must be a string"
    else empty
    end
' <<<"${f_input}")"
[[ -z "${f_bad}" ]] || f_ss_fail_validation "Invalid list(s): ${f_bad//$'\n'/, }"

f_dupes="$(jq -r '.lists[].name' <<<"${f_input}" | sort | uniq -d)"
[[ -z "${f_dupes}" ]] || f_ss_fail_validation "Duplicate list name(s): ${f_dupes//$'\n'/, }"

f_doc="$(jq -c '{lists: [.lists[] | {name, kind, patterns}]}' <<<"${f_input}")" \
  || f_ss_fail_technical "Cannot build media-audit JSON"

f_flags=()
[[ "${f_check}" == "yes" ]] && f_flags+=(--check)
f_out="$(printf '%s' "${f_doc}" \
  | "${g_ss_dir}/symbios-config.py" --config-dir "${g_config_dir}" \
    --file "${g_audit_config_file}" write "${f_flags[@]}" 2>&1)" \
  || f_ss_fail_technical "Cannot write ${g_audit_config_file}: ${f_out}"
f_ss_result "${f_out}" "media-audit" "${f_check}"

f_ss_finish
exit $?
