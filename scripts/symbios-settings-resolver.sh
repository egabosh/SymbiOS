#!/bin/bash
# SymbiOS - Manage the system resolver setting (Digitalcourage DoT vs.
# the DHCP-assigned local DNS).
#
# Settings CLI-first architecture: the WebUI page /settings/resolver/ is a
# thin wrapper (generic registry entry) around this script, which owns
# validation and the inventory.yml write. basics.yml renders
# /etc/systemd/resolved.conf.d/10-symbios-dns.conf from resolver_dot:
# present (default) = Digitalcourage via DNS-over-TLS, absent = only the
# DNS the link provides (e.g. the router via DHCP), which LAN names need.

function f_usage {
  cat << EOF
Usage: $(basename "$0") <command> [options]

Manage the SymbiOS system resolver: which DNS servers systemd-resolved
uses for name resolution.

Commands:
  get [--json]                    Print current values (key=value lines,
                                  or a JSON object with --json)
  set [--dot | --no-dot | --json-stdin] [--check]
                                  Write resolver_dot to inventory.yml.
                                  --dot: Digitalcourage DNS-over-TLS
                                  (for networks without DNS of their own).
                                  --no-dot: the DNS assigned via DHCP
                                  (e.g. the router), which LAN names
                                  need. --json-stdin reads
                                  {"resolver_dot":..} from stdin.
                                  --check changes nothing.
  schema                          Print the field description as JSON
                                  (for generic WebUI form rendering)
  apply [--dry-run]               Resolve consuming playbooks (or show them
                                  with --dry-run) and run each in order.
  -h, --help                      Show this help and exit

Output: human status lines. The final line carries a machine-readable
state token (resolver-changed / resolver-unchanged).

Examples:
  $(basename "$0") get
  $(basename "$0") set --no-dot
  echo '{"resolver_dot":false}' | $(basename "$0") set --json-stdin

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
f_managed_vars="resolver_dot"

source /etc/bash/gaboshlib.include
g_symbios_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")" )" && pwd)"
source "$g_symbios_dir/symbios-lib.sh"
source "$g_symbios_dir/symbios-settings-lib.sh"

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
  {"name": "resolver_dot", "type": "bool",
   "label": "Digitalcourage DNS (DNS-over-TLS)",
   "required": false, "default": true, "secret": false,
   "help": "On: the system resolver uses the Digitalcourage DNS servers via DNS-over-TLS (for hosts whose network provides no DNS of its own). Off: the DNS assigned via DHCP is used (e.g. your router) - LAN names such as compute.lan only resolve this way."}
]
EOF
  exit 0
fi

# Current value: resolver_dot defaults to true - the DoT drop-in basics.yml
# writes when the key is unset, the historical behavior of every host.
f_cur_dot="$(f_symbios_var resolver_dot "true")"
f_cur_dot_bool="$(f_ss_parse_bool "${f_cur_dot,,}")" \
  || f_ss_fail_technical "resolver_dot holds a non-boolean value: ${f_cur_dot}"

if [[ "${f_command}" == "get" ]]
then
  if [[ "${1:-}" == "--json" ]]
  then
    printf '{"resolver_dot": %s}\n' "${f_cur_dot_bool}"
    exit 0
  elif [[ $# -gt 0 ]]
  then
    echo "Unknown option for get: $1" >&2
    f_ss_fail_usage
  fi
  echo "resolver_dot=${f_cur_dot_bool}"
  exit 0
fi

# --- subcommand: set -----------------------------------------------------------

f_new_dot=""
f_given_dot="no"
f_json_stdin="no"
f_check="no"

while [[ $# -gt 0 ]]
do
  case "$1" in
    --dot)
      f_new_dot="true"
      f_given_dot="yes"
      shift
      ;;
    --no-dot)
      f_new_dot="false"
      f_given_dot="yes"
      shift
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

if [[ "${f_json_stdin}" == "yes" ]]
then
  f_json="$(cat)"
  # The WebUI sends the field as a real JSON boolean ({"resolver_dot":
  # false}), which f_json_get cannot extract (strings only), so the raw
  # value is pulled here and quotes/braces stripped before bool parsing.
  if [[ "${f_json}" == *'"resolver_dot"'* ]]
  then
    f_val="${f_json#*\"resolver_dot\":}"
    f_val="${f_val## }"
    f_val="${f_val%%,*}"
    f_val="${f_val%\}}"
    f_val="${f_val//\"/}"
    f_new_dot="$(f_ss_parse_bool "${f_val,,}")" \
      || f_ss_fail_validation "resolver_dot must be a boolean"
    f_given_dot="yes"
  fi
fi

if [[ "${f_given_dot}" == "no" ]]
then
  f_ss_fail_validation "Nothing to set - pass --dot, --no-dot or --json-stdin"
fi

# --- transactional write -------------------------------------------------------

f_ss_merge "{\"resolver_dot\": ${f_new_dot}}" "resolver" "${f_check}"
f_ss_finish
exit $?
