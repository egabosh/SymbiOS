#!/bin/bash
# SymbiOS - List external-services playbooks installed on external systems.
#
# Read-only view of <config>/external-systems/installed-playbooks.yml, the
# state file symbios-run-remote-playbook.sh writes after a successful remote
# run. Its keys look like "external-services/openwrt_master.yml @ openwrt-vm"
# and map to the run timestamp. This script answers "which external playbook
# is installed on which external system" from the CLI; the WebUI shows the
# same data on the playbook detail page and under Settings -> External
# Systems.

g_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -f /etc/bash/gaboshlib.include ]]
then
  . /etc/bash/gaboshlib.include
fi
source "${g_script_dir}/symbios-lib.sh"

function f_usage {
  cat << EOF
Usage: $(basename "$0") list [--target <id>] [--playbook <pb>] [--json]

List the external-services playbooks installed on the external systems,
read from ${g_config_dir}/external-systems/installed-playbooks.yml (written
by symbios-run-remote-playbook.sh after a successful remote run).

Arguments:
  list              the only subcommand: print the installed playbooks

Options:
  --target <id>     only entries of this external system (id from
                    external-systems.yml)
  --playbook <pb>   only this playbook; a bare file name (openwrt_master.yml)
                    or the full path (external-services/openwrt_master.yml)
  --json            print a JSON array of {playbook, target, last_run}
  -h, --help        show this help and exit

Output (default): a table with the columns TARGET, PLAYBOOK, LAST RUN.
Output (--json):  [{"playbook": "...", "target": "...", "last_run": "..."}]

Examples:
  $(basename "$0") list
  $(basename "$0") list --target openwrt-vm
  $(basename "$0") list --playbook openwrt_master.yml --json

Exit codes:
  0  ok (also when nothing is installed)
  1  technical error (unreadable state file, yq failure)
  2  usage error (unknown option, missing value, stray argument)
EOF
}

function f_fail {
  g_echo_error "$1"
  exit "${2:-1}"
}

# --- arguments --------------------------------------------------------------

g_cmd=""
g_filter_target=""
g_filter_playbook=""
g_json=0

while [[ $# -gt 0 ]]
do
  case "$1" in
    -h|--help)
      f_usage
      exit 0
      ;;
    list)
      if [[ -n "$g_cmd" ]]
      then
        f_usage >&2
        f_fail "Duplicate subcommand: $1" 2
      fi
      g_cmd="list"
      ;;
    --target)
      g_filter_target="${2:-}"
      [[ -n "$g_filter_target" ]] || { f_usage >&2; f_fail "--target needs a value" 2; }
      shift
      ;;
    --playbook)
      g_filter_playbook="${2:-}"
      [[ -n "$g_filter_playbook" ]] || { f_usage >&2; f_fail "--playbook needs a value" 2; }
      shift
      ;;
    --json)
      g_json=1
      ;;
    *)
      f_usage >&2
      f_fail "Unknown argument: $1" 2
      ;;
  esac
  shift
done

if [[ -z "$g_cmd" ]]
then
  f_usage >&2
  f_fail "Missing subcommand (list)" 2
fi

# --- collect entries ----------------------------------------------------------
# State file: YAML mapping "external-services/<pb> @ <target>: <timestamp>".
# A missing file simply means nothing is installed yet.

g_state_file="${g_config_dir}/external-systems/installed-playbooks.yml"
g_entries=""

if [[ -f "$g_state_file" ]]
then
  if ! g_entries=$(yq -r 'to_entries[] | .key + "\t" + .value' "$g_state_file" 2>/dev/null)
  then
    f_fail "Cannot parse ${g_state_file}" 1
  fi
fi

# --- filter and normalize -----------------------------------------------------
# Each line becomes "playbook<TAB>target<TAB>timestamp". The key is split at
# " @ "; a bare --playbook value matches the file name, a full path matches
# the whole key.

g_rows=""
while IFS=$'\t' read -r f_key f_ts
do
  [[ -n "$f_key" ]] || continue
  f_pb="${f_key%% @ *}"
  f_target="${f_key##* @ }"
  if [[ "$f_target" == "$f_key" ]]
  then
    # No " @ " in the key: malformed entry, keep it target-less.
    f_target=""
  fi
  if [[ -n "$g_filter_target" && "$f_target" != "$g_filter_target" ]]
  then
    continue
  fi
  if [[ -n "$g_filter_playbook" ]]
  then
    f_pb_name="${f_pb##*/}"
    if [[ "$g_filter_playbook" != "$f_pb" && "$g_filter_playbook" != "$f_pb_name" ]]
    then
      continue
    fi
  fi
  g_rows+="${f_pb}"$'\t'"${f_target}"$'\t'"${f_ts}"$'\n'
done <<< "$g_entries"

# --- output -------------------------------------------------------------------

if (( g_json ))
then
  printf '%s' "$g_rows" | jq -Rn \
    '[inputs | select(length > 0) | split("\t") |
      {playbook: .[0], target: .[1], last_run: .[2]}]'
  exit 0
fi

# Table: column widths from the data, header included.
{
  printf 'TARGET\tPLAYBOOK\tLAST RUN\n'
  printf '%s' "$g_rows"
} | awk -F'\t' '
  {
    if (length($1) > w1) { w1 = length($1) }
    if (length($2) > w2) { w2 = length($2) }
    rows[NR] = $0
  }
  END {
    for (i = 1; i <= NR; i++) {
      split(rows[i], c, "\t")
      printf "%-*s  %-*s  %s\n", w1, c[1], w2, c[2], c[3]
    }
  }
'
