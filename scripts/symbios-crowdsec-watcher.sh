#!/bin/bash
# SymbiOS - provision the CrowdSec web UI watcher machine and its password.
#
# The web UI authenticates against the CrowdSec local API as a watcher. The
# password is generated inside the engine container, copied to the host and
# stored in the central encrypted secret store. No credential is passed as an
# argv value.

function f_usage {
  cat << EOF
Usage: $(basename "$0") provision <service-dir>

Provision the CrowdSec LAPI watcher used by the CrowdSec web UI.

Commands:
  provision <service-dir>   Ensure the watcher machine, password file and
                            central secret store entry exist. The service dir
                            must contain secrets/ and machine/ subdirectories.
  -h, --help                Show this help and exit

Output: one machine-readable token per run: changed or unchanged.

Examples:
  $(basename "$0") provision /symbios/base-services/crowdsec

Exit codes:
  0  success (also when nothing changed)
  2  usage error
  1  technical error
EOF
}

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]
then
  f_usage
  exit 0
fi

[[ -r /etc/bash/gaboshlib.include ]] && source /etc/bash/gaboshlib.include || true
g_symbios_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "${g_symbios_dir}/symbios-lib.sh"

if [[ "${1:-}" != "provision" ]]
then
  g_echo_error "Unknown or missing command: ${1:-}"
  f_usage >&2
  exit 2
fi
shift
if [[ $# -ne 1 ]]
then
  g_echo_error "provision needs exactly one service directory"
  f_usage >&2
  exit 2
fi

g_lockfile

function f_fail {
  g_echo_error "$*"
  exit 1
}

function f_provision_watcher {
  local f_dir="$1"
  local f_password_file="${f_dir}/secrets/lapi_password"
  local f_credentials_file="${f_dir}/machine/lapi-credentials.yaml"
  local f_container_credentials="/tmp/symbios-crowdsec-web-ui.yaml"
  local f_machine_present=0
  local f_password_state=""

  [[ -d "$f_dir" ]] || f_fail "service directory not found: $f_dir"
  mkdir -p "${f_dir}/secrets" "${f_dir}/machine" || f_fail "cannot create credential directories"

  # The placeholder lets Compose start the engine before the real watcher
  # password exists; the UI container is recreated after provisioning.
  if [[ ! -s "$f_password_file" ]]
  then
    printf '%s\n' "placeholder" > "$f_password_file" || f_fail "cannot create password file"
    chmod 0600 "$f_password_file" || f_fail "cannot chmod password file"
  fi

  docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "symbios-base-crowdsec" || f_fail "CrowdSec container is not running"

  # A missing password file or a missing machine both require a fresh watcher
  # credential, because CrowdSec cannot replay a stored password on demand.
  if docker exec symbios-base-crowdsec cscli machines list -o json 2>/dev/null | jq -e 'any(.[]?; .machineId == "crowdsec-web-ui")' >/dev/null 2>&1
  then
    f_machine_present=1
  fi
  f_password_state="$(cat "$f_password_file" 2>/dev/null || true)"
  if [[ "$f_machine_present" == "1" && -s "$f_password_file" && "$f_password_state" != "placeholder" ]]
  then
    g_echo "unchanged"
    return 0
  fi

  docker exec symbios-base-crowdsec cscli machines add crowdsec-web-ui --auto --force -f "$f_container_credentials" >/dev/null 2>&1 || f_fail "cannot register CrowdSec watcher"
  docker cp "symbios-base-crowdsec:${f_container_credentials}" "$f_credentials_file" >/dev/null 2>&1 || f_fail "cannot copy watcher credentials"
  yq -r '.password' "$f_credentials_file" > "$f_password_file" || f_fail "cannot read watcher password"
  chmod 0600 "$f_password_file" || f_fail "cannot chmod password file"
  shred -u "$f_credentials_file" 2>/dev/null || rm -f "$f_credentials_file"
  docker exec symbios-base-crowdsec rm -f "$f_container_credentials" >/dev/null 2>&1 || true

  "${g_git_root}/scripts/symbios-secret.sh" init >/dev/null || f_fail "cannot initialize secret store"
  "${g_git_root}/scripts/symbios-secret.sh" put crowdsec/lapi_password --file "$f_password_file" >/dev/null || f_fail "cannot store watcher password"
  g_echo "changed"
}

f_provision_watcher "$1"
