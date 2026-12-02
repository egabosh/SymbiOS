#!/bin/bash
# SymbiOS - Run an Ansible playbook with standard flags

function f_usage {
  cat << EOF
Usage: $(basename "$0") [--tags <tag[,tag...]>] <playbook_path>

Run an Ansible playbook with the standard SymbiOS flags
(--connection=local, --limit localhost, inventory from the WebUI config).
Ansible output and exit status are passed through. JSON errors on stderr
are emitted only for a missing or invalid playbook path.

Arguments:
  <playbook_path>   path relative to the SymbiOS repo
                    (e.g. base-services/smtp.yml) or absolute

Options:
  --tags <tags>       run only tasks carrying one of these tags (Ansible
                      --tags semantics; give a comma-separated list). Tasks
                      without a matching tag are skipped, so pass this only
                      for a deliberately narrow change (e.g. traefik-route).
  -h, --help          Show this help and exit

Exit codes: Ansible's exit code (0 ok, 2 failed, 4 unreachable, ...);
2 for a usage error, 1 for a missing playbook.
EOF
}

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]
then
  f_usage
  exit 0
fi

# The playbook_path is relative to the SymbiOS repo (e.g. base-services/smtp.yml)

source /etc/bash/gaboshlib.include
g_symbios_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$g_symbios_dir/symbios-lib.sh"

g_playbook=""
g_tags=""

# Parse the optional tag filter, then the single positional playbook path.
while [[ $# -gt 0 ]]
do
  case "$1" in
    --tags)
      if [[ $# -lt 2 ]]
      then
        echo "Missing value for --tags" >&2
        f_usage >&2
        exit 2
      fi
      g_tags="$2"
      shift 2
      ;;
    --tags=*)
      g_tags="${1#--tags=}"
      shift
      ;;
    -h|--help)
      f_usage
      exit 0
      ;;
    -*)
      echo "Unknown option: $1" >&2
      f_usage >&2
      exit 2
      ;;
    *)
      if [[ -n "${g_playbook}" ]]
      then
        echo "Unexpected argument: $1" >&2
        f_usage >&2
        exit 2
      fi
      g_playbook="$1"
      shift
      ;;
  esac
done

g_repo="${g_git_root}"

if [[ -z "$g_playbook" ]]
then
  echo '{"ok":false,"error":"Usage: symbios-run-playbook.sh [--tags <tags>] <playbook_path>"}' >&2
  exit 1
fi

# Build full path if relative
if [[ "$g_playbook" != /* ]]
then
  g_full_path="${g_repo}/${g_playbook}"
else
  g_full_path="$g_playbook"
fi

if [[ ! -f "$g_full_path" ]]
then
  echo "{\"ok\":false,\"error\":\"Playbook not found: ${g_playbook}\"}" >&2
  exit 1
fi

# An empty tag value would make Ansible fail; treat it as "no filter".
f_audit_event cli playbook-run "playbook=${g_playbook}${g_tags:+ tags=${g_tags}}"

if [[ -n "${g_tags}" ]]
then
  g_tag_args=("--tags" "${g_tags}")
else
  g_tag_args=()
fi

exec ansible-playbook \
  --connection=local \
  --limit localhost \
  --inventory "$g_inventory" \
  -e ansible_python_interpreter=/usr/bin/python3 \
  ${g_tag_args[@]+"${g_tag_args[@]}"} \
  "$g_full_path"
