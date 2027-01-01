#!/bin/bash
# SymbiOS - Run a playbook action command on an external system.
#
# Resolves the action command from the playbook's docs.actions and the target
# from <config>/external-systems.yml, then executes the command over SSH on the
# target. Used by the WebUI so external-service actions never run on the local
# SymbiOS host.
#
# Usage:
#   symbios-run-remote-action.sh <target_id> <playbook> <action>

g_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -r /etc/bash/gaboshlib.include ]]
then
  . /etc/bash/gaboshlib.include
fi
source "${g_script_dir}/symbios-lib.sh"

function f_usage {
  cat << EOF
Usage: $(basename "$0") <target_id> <playbook> <action>

Run one docs.actions command from a playbook on an external system.

Arguments:
  <target_id>      id of an entry in ${g_config_dir}/external-systems.yml
  <playbook>       playbook path (e.g. external-services/mint_llamacpp_cpu_coder.yml)
  <action>         action name defined in the playbook's docs.actions

Options:
  -h, --help       Show this help and exit

Output: the remote command output. Exit code is the remote command's exit code.
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]
then
  f_usage
  exit 0
fi

g_target="${1:-}"
g_playbook="${2:-}"
g_action="${3:-}"
if [[ -z "${g_target}" || -z "${g_playbook}" || -z "${g_action}" || $# -ne 3 ]]
then
  f_usage >&2
  exit 2
fi

g_systems_file="${g_config_dir}/external-systems.yml"
g_playbook_file="${g_git_root}/${g_playbook}"

if [[ ! -f "${g_systems_file}" ]]
then
  g_echo_error "External systems config not found: ${g_systems_file}"
  exit 1
fi
if [[ ! -f "${g_playbook_file}" ]]
then
  g_echo_error "Playbook not found: ${g_playbook_file}"
  exit 1
fi

# Resolve target SSH parameters and action command (structured YAML parsing).
g_resolved="$(python3 - "${g_systems_file}" "${g_playbook_file}" "${g_target}" "${g_action}" <<'PY'
import sys, yaml

systems_file, playbook_file, target_id, action = sys.argv[1:5]

with open(systems_file) as fh:
    data = yaml.safe_load(fh) or {}
systems = data.get('external_systems', []) or []
target = None
for s in systems:
    if isinstance(s, dict) and s.get('id') == target_id:
        target = s
        break
if not target:
    print('ERR\tUnknown target: ' + target_id)
    sys.exit(2)

host = str(target.get('host', '')).strip()
user = str(target.get('user', 'root')).strip() or 'root'
port = str(target.get('port', 22)).strip() or '22'
if not host:
    print('ERR\tTarget has no host configured: ' + target_id)
    sys.exit(2)

# Parse docs.actions from the leading comment block.
lines = open(playbook_file).read().splitlines()
comment_lines = []
in_comment = False
for line in lines:
    s = line.strip()
    if s.startswith('#'):
        in_comment = True
        comment_lines.append(line)
    elif in_comment and s == '':
        continue
    elif in_comment:
        break
yaml_lines = []
in_docs = False
for line in comment_lines:
    content = line[2:] if line.startswith('# ') else line[1:]
    if not in_docs:
        if content.startswith('docs:'):
            in_docs = True
            yaml_lines.append(content)
    else:
        yaml_lines.append(content)
docs = {}
if yaml_lines:
    doc = yaml.safe_load('\n'.join(yaml_lines)) or {}
    if isinstance(doc, dict):
        docs = doc.get('docs') or {}

actions = docs.get('actions') or {}
if action not in actions:
    print('ERR\tUnknown action: ' + action)
    sys.exit(2)
cmd = actions.get(action)
if not isinstance(cmd, str) or not cmd.strip():
    print('ERR\tAction has no command: ' + action)
    sys.exit(2)

# Tab-separated output: host, port, user, command
print('OK\t' + host + '\t' + port + '\t' + user + '\t' + cmd)
PY
)"
g_py_rc=$?
if [[ ${g_py_rc} -ne 0 ]]
then
  if [[ "${g_resolved}" == ERR$'\t'* ]]
  then
    g_echo_error "${g_resolved#ERR$'\t'}"
  else
    g_echo_error "Failed to resolve remote action (rc=${g_py_rc})"
  fi
  exit ${g_py_rc}
fi

g_status="${g_resolved%%$'\t'*}"
if [[ "${g_status}" != "OK" ]]
then
  g_echo_error "${g_resolved#ERR$'\t'}"
  exit 2
fi

g_rest="${g_resolved#OK$'\t'}"
g_host="${g_rest%%$'\t'*}"; g_rest="${g_rest#*$'\t'}"
g_port="${g_rest%%$'\t'*}"; g_rest="${g_rest#*$'\t'}"
g_user="${g_rest%%$'\t'*}"; g_cmd="${g_rest#*$'\t'}"

exec ssh -o StrictHostKeyChecking=accept-new -o BatchMode=yes -p "${g_port}" "${g_user}@${g_host}" -- "${g_cmd}"
