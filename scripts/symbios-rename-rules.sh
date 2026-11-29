#!/bin/bash
# SymbiOS - Read effective rename/ignore rules from the settings config.
#
# Thin runtime helper for consumers of symbios-file-rename.pl and grep-based
# ignore lists. It always reads through symbios-settings-rename.sh so the
# shipped defaults and stored overrides have one source of truth.

function f_usage {
  cat << EOF
Usage: $(basename "$0") <command> [args]

Read SymbiOS rename and ignore rule sets.

Commands:
  list                    Print rule names, one per line
  get <name>              Print one rule to stdout (no trailing newline)
  file <name> <path>      Write one rule to <path> for Perl/grep consumers

Names: audio, video, articles, track_ignore, duplicate_ignore

Exit codes:
  0  ok
  1  technical error (config unreadable, rule missing, write failed)
  2  usage error (unknown command or rule name)
EOF
}

if [[ -r /etc/bash/gaboshlib.include ]]
then
  # shellcheck disable=SC1091
  source /etc/bash/gaboshlib.include
fi
g_rename_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
g_rename_settings="${g_rename_dir}/symbios-settings-rename.sh"

function f_fail_usage {
  f_usage >&2
  exit 2
}

function f_fail {
  local f_msg="$1"
  if declare -F g_echo_error >/dev/null 2>&1
  then
    g_echo_error "${f_msg}"
  else
    echo "Error: ${f_msg}" >&2
  fi
  exit 1
}

[[ $# -gt 0 ]] || f_fail_usage
case "$1" in
  -h|--help)
    f_usage
    exit 0
    ;;
esac

g_command="$1"
shift

case "${g_command}" in
  list)
    [[ $# -eq 0 ]] || f_fail_usage
    "${g_rename_settings}" list
    exit $?
    ;;
  get|file)
    [[ $# -ge 1 ]] || f_fail_usage
    g_name="$1"
    shift
    if [[ "${g_command}" == "file" ]]
    then
      [[ $# -eq 1 ]] || f_fail_usage
      g_path="$1"
    else
      [[ $# -eq 0 ]] || f_fail_usage
    fi
    [[ "${g_name}" =~ ^[a-z0-9_]+$ ]] || f_fail_usage
    ;;
  *)
    f_fail_usage
    ;;
esac

# Validate the name against the settings script before reading the value, so
# a typo is a usage error instead of a generic "rule missing" failure.
"${g_rename_settings}" list | grep -qx "${g_name}" || f_fail_usage

g_json="$("${g_rename_settings}" get --json 2>&1)" \
  || f_fail "Cannot read rename rules: ${g_json}"
jq -e --arg g_name "${g_name}" 'has($g_name) and (.[$g_name] | type == "string")' \
  <<<"${g_json}" >/dev/null 2>&1 || f_fail "Rule ${g_name} is missing"
g_rule="$(jq -r --arg g_name "${g_name}" '.[$g_name]' <<<"${g_json}")"

if [[ "${g_command}" == "get" ]]
then
  printf '%s' "${g_rule}"
  exit 0
fi

# Rule text is written without an extra newline: an empty pattern line in an
# ignore file would make grep -v filter every line.
[[ -n "${g_path}" ]] || f_fail_usage
printf '%s' "${g_rule}" >"${g_path}" || f_fail "Cannot write ${g_path}"
exit 0
