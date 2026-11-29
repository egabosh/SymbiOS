#!/bin/bash
# SymbiOS - Read effective rename rules from the settings config.
#
# Thin runtime helper for consumers of symbios-file-rename.pl. It always reads
# through symbios-settings-rename.sh so stored rules have one source of truth.
# Audit ignore lists are handled by symbios-settings-media-audit.sh instead.

function f_usage {
  cat << EOF
Usage: $(basename "$0") <command> [args]

Read SymbiOS rename rule sets.

Commands:
  list                    Print configured rule names, one per line
  get <name>              Print one named rule block to stdout
  file <kind> <path>      Combine all rules of <kind> into <path>
  resolve <selector>...   Print combined Perl code for names or purposes

Purposes: audio, video, articles, custom
A selector matching a rule name wins; otherwise it is treated as a purpose.
Comma-separated selectors are accepted as well.

Exit codes:
  0  ok
  1  technical error (config unreadable, rule missing, write failed)
  2  usage error (unknown command, purpose or rule name)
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
  file)
    [[ $# -eq 2 ]] || f_fail_usage
    # Delegate to the settings CLI: it validates the purpose, combines all
    # matching blocks in stored order and writes the Perl rule file.
    "${g_rename_settings}" file "$1" "$2"
    exit $?
    ;;
  get)
    [[ $# -eq 1 ]] || f_fail_usage
    g_name="$1"
    [[ "${g_name}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || f_fail_usage
    ;;
  resolve)
    [[ $# -ge 1 ]] || f_fail_usage
    g_selectors=()
    for g_selector in "$@"
    do
      IFS=',' read -r -a f_parts <<<"${g_selector}"
      for f_part in "${f_parts[@]}"
      do
        [[ -n "${f_part}" ]] || f_fail_usage
        [[ "${f_part}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || f_fail_usage
        g_selectors+=("${f_part}")
      done
    done
    set -- "${g_selectors[@]}"
    ;;
  *)
    f_fail_usage
    ;;
esac

g_json="$("${g_rename_settings}" get --json 2>&1)" \
  || f_fail "Cannot read rename rules: ${g_json}"

# Named selectors are combined in the order given; a selector without a
# matching rule name is resolved as a purpose. Missing selectors are an error
# so a typo cannot silently disable a rename step.
if [[ "${g_command}" == "resolve" ]]
then
  printf '%s' "${g_json}" | jq -j --args '
    def f_blocks($f_selector):
      ([.rules[]? | select(.name == $f_selector) | .code]) as $f_named
      | if ($f_named | length) > 0
        then $f_named
        else [.rules[]? | select(.kind == $f_selector) | .code]
        end;
    [ $ARGS.positional[] as $f_selector
      | f_blocks($f_selector)
      | if length == 0 then error("no rules for " + $f_selector) else . end
    ]
    | add
    | map(sub("\n+$"; ""))
    | join("\n")
  ' "$@" 2>/dev/null \
    || f_fail "Cannot resolve requested rename rules"
  exit 0
fi

jq -e --arg g_name "${g_name}" \
  'any(.rules[]?; .name == $g_name)' <<<"${g_json}" >/dev/null 2>&1 \
  || f_fail "Rule ${g_name} is missing"
jq -j --arg g_name "${g_name}" \
  '.rules[] | select(.name == $g_name) | .code' <<<"${g_json}" \
  || f_fail "Cannot render rule ${g_name}"
exit 0
