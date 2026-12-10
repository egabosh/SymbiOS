#!/bin/bash
# SymbiOS - Install the host's SSH public key on an external system.
#
# One-time bootstrap: opens a single password-authenticated SSH connection to
# the target and appends the host's ed25519 public key to its authorized_keys,
# so every later connection (playbook runs, syncs, tests) is key-based.
#
# The authorized_keys location depends on the target's SSH server:
#   - OpenSSH            -> ~/.ssh/authorized_keys
#   - Dropbear (OpenWrt) -> /etc/dropbear/authorized_keys for root,
#                           ~/.ssh/authorized_keys otherwise
# The script detects a running Dropbear daemon (falling back to the installed
# binary when no OpenSSH daemon is present) and picks the file accordingly.
#
# The one-time password is read from stdin (never argv / audit log) and is only
# used for this first login - it is not stored anywhere.
#
# Usage:
#   echo '<password>' | symbios-remote-install-key.sh [--sudo] [--user <name>] <target_id>

g_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -f /etc/bash/gaboshlib.include ]]
then
  . /etc/bash/gaboshlib.include
fi
source "${g_script_dir}/symbios-lib.sh"

function f_usage {
  cat << EOF
Usage: $(basename "$0") [--sudo] [--user <name>] <target_id>

Install the host's public SSH key (/root/.ssh/id_ed25519.pub) on an external
system so that later logins are key-based. The one-time password is read from
stdin (first line) and never appears on the command line or in the audit log.

With --sudo the remote install command runs via "sudo -S" as root, so the key
is deposited in root's authorized_keys even when logging in as a non-root user.
The same password from stdin is used for the SSH login and for sudo.

Arguments:
  <target_id>      id of an entry in ${g_config_dir}/external-systems.yml

Options:
  --sudo           Run the remote install as root via sudo -S (uses the
                   password from stdin for both SSH login and sudo)
  --user <name>    SSH login user for this connection (overrides the configured
                   user; use a jump user here when you need to sudo to root)
  -h, --help       Show this help and exit

Examples:
  echo 'secret' | $(basename "$0") openwrt1
  echo 'secret' | $(basename "$0") --sudo my-server
  echo 'secret' | $(basename "$0") --sudo --user admin my-server

Exit codes:
  0  key installed (or already present)
  1  technical error (target unknown, SSH failed, ...)
  2  usage error
EOF
}

function f_fail {
  g_echo_error "$1"
  exit "${2:-1}"
}

# --- arguments --------------------------------------------------------------
g_use_sudo=false
g_target=""
g_login_user=""
while [[ $# -gt 0 ]]
do
  case "$1" in
    -h|--help)
      f_usage
      exit 0
      ;;
    --sudo)
      g_use_sudo=true
      shift
      ;;
    --user)
      g_login_user="${2:-}"
      if [[ -z "${g_login_user}" ]]
      then
        g_echo_error "Option --user requires a value"
        f_usage >&2
        exit 2
      fi
      shift 2
      ;;
    --*)
      g_echo_error "Unknown option: $1"
      f_usage >&2
      exit 2
      ;;
    *)
      if [[ -n "${g_target}" ]]
      then
        g_echo_error "Unexpected argument: $1"
        f_usage >&2
        exit 2
      fi
      g_target="$1"
      shift
      ;;
  esac
done

if [[ -z "${g_target}" ]]
then
  f_usage >&2
  exit 2
fi

# --- resolve target ---------------------------------------------------------
if ! f_external_target "${g_target}"
then
  f_fail "Unknown external system: ${g_target} (see ${g_config_dir}/external-systems.yml)"
fi

# Optional login user override (jump user for sudo-to-root key install).
if [[ -n "${g_login_user}" ]]
then
  if [[ ! "${g_login_user}" =~ ^[a-zA-Z0-9._-]+$ ]]
  then
    f_fail "Invalid login user: ${g_login_user}" 2
  fi
  g_ext_user="${g_login_user}"
fi

# --- read the one-time password from stdin ----------------------------------
# Read all of stdin and drop a single trailing newline so the secret is exact.
g_password="$(cat /dev/stdin)"
g_password="${g_password%$'\n'}"
if [[ -z "${g_password}" ]]
then
  f_fail "No password received on stdin"
fi

# --- host public key --------------------------------------------------------
g_pubkey="/root/.ssh/id_ed25519.pub"
if [[ ! -r "${g_pubkey}" ]]
then
  f_fail "Host public key not found: ${g_pubkey} (run ssh-keygen first)"
fi
# Build a key line with a stable comment (symbios-<hostname>) so the target
# can identify which SymbiOS system the key belongs to.
g_key_type="$(awk '{print $1}' "${g_pubkey}")"
g_key_data="$(awk '{print $2}' "${g_pubkey}")"
g_key_comment="symbios-$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo symbios)"
g_key_line="${g_key_type} ${g_key_data} ${g_key_comment}"
# Base64 (single line) so the key survives both shell layers unquoted.
g_key_b64="$(printf '%s\n' "${g_key_line}" | base64 -w0)"

if ! command -v sshpass > /dev/null
then
  f_fail "sshpass is not installed on the host"
fi

# --- install the key on the target ------------------------------------------
# SSHPASS env + sshpass -e keeps the password out of argv. The remote command
# detects the SSH server, picks the right authorized_keys file, decodes the key,
# appends it idempotently and tightens permissions.
#
# Build the remote command as one string: single-quoted segments are literal
# (their $ variables expand on the target), while the double-quoted segment
# expands ${g_key_b64} here so the key is embedded before the transfer.
g_remote_cmd='keyfile="$HOME/.ssh/authorized_keys"
if ps 2>/dev/null | grep -qw dropbear; then
  is_dropbear=1
elif { command -v dropbear >/dev/null 2>&1 || [ -x /usr/sbin/dropbear ]; } && ! ps 2>/dev/null | grep -qw sshd; then
  is_dropbear=1
else
  is_dropbear=0
fi
if [ "$is_dropbear" = "1" ] && [ "$(id -un)" = "root" ]; then
  keyfile=/etc/dropbear/authorized_keys
fi
mkdir -p "$(dirname "$keyfile")"
[ "$(dirname "$keyfile")" = "$HOME/.ssh" ] && chmod 700 "$HOME/.ssh"
echo '"${g_key_b64}"' | base64 -d > /tmp/.symbios_key
read -r _ktype _keydata _krest < /tmp/.symbios_key
if [ -n "$_keydata" ]; then
  if [ -f "$keyfile" ] && grep -qF "$_keydata" "$keyfile" 2>/dev/null; then
    grep -vF "$_keydata" "$keyfile" > /tmp/.symbios_keytmp || true
    mv /tmp/.symbios_keytmp "$keyfile"
  fi
  cat /tmp/.symbios_key >> "$keyfile"
fi
chmod 600 "$keyfile"
rm -f /tmp/.symbios_key /tmp/.symbios_keytmp'

g_echo_note "Installing SSH key on ${g_target} (${g_ext_user}@${g_ext_host}:${g_ext_port})"
if [[ "${g_use_sudo}" == "true" ]]
then
  # Feed the password to sudo -S on the remote side via stdin. sshpass reads
  # the SSH login password from SSHPASS (env), not from stdin, so the piped
  # line reaches the remote command. sudo -S consumes that one line, then runs
  # the install command as root (so the key lands in root's authorized_keys).
  printf '%s\n' "${g_password}" | SSHPASS="${g_password}" sshpass -e ssh \
    -o StrictHostKeyChecking=accept-new \
    -o ConnectTimeout=10 \
    -p "${g_ext_port}" "${g_ext_user}@${g_ext_host}" \
    "sudo -S -p '' sh -c $(printf '%q' "${g_remote_cmd}")"
  g_rc=$?
else
  SSHPASS="${g_password}" sshpass -e ssh \
    -o StrictHostKeyChecking=accept-new \
    -o ConnectTimeout=10 \
    -p "${g_ext_port}" "${g_ext_user}@${g_ext_host}" \
    "${g_remote_cmd}"
  g_rc=$?
fi

# Wipe the secret from memory as soon as it is no longer needed.
unset g_password

if (( g_rc != 0 ))
then
  if [[ "${g_use_sudo}" == "true" ]]
  then
    f_fail "SSH login or sudo failed (wrong password, missing sudo rights, host unreachable or sshd rejects password auth)" "${g_rc}"
  fi
  f_fail "SSH login failed (wrong password, host unreachable or sshd rejects password auth)" "${g_rc}"
fi

g_echo_note "SSH key installed on ${g_target}."
