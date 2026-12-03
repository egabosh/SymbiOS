#!/bin/bash
# SymbiOS - manage the explicit TLS policy of Mailcow's Dovecot and Postfix
#
# Mailcow ships permissive library defaults and Postfix pins a classic-only
# curve list, so Mailcow never negotiates a hybrid post-quantum key exchange
# on its own. This script writes the two override files Mailcow reads at
# container start:
#   data/conf/dovecot/extra.conf   (!include_try from dovecot.conf)
#   data/conf/postfix/extra.cf     (appended to main.cf by /opt/postfix.sh)
#
# It sets a TLS 1.2 floor and AEAD-only TLS 1.2 suites for Dovecot. TLS 1.3
# keeps the OpenSSL defaults everywhere, so a capable client negotiates
# X25519MLKEM768. For Postfix the hybrid group is added to the front of its
# curve list, but only when the running container advertises it - older
# images would refuse to start with an unknown curve name.

function f_usage {
  cat << USAGE
Usage: $(basename "$0") [OPTIONS]

Write the SymbiOS-managed TLS policy into Mailcow's override files:
  data/conf/dovecot/extra.conf
  data/conf/postfix/extra.cf

Options:
  -h, --help    Show this help and exit
  --check       Report what would change without writing anything

Output:
  The last line is mailcow-tls-changed or mailcow-tls-unchanged.

Exit codes:
  0 - ok, files changed or unchanged
  1 - technical error (Mailcow directory not found or write failed)
  2 - usage error
USAGE
}

g_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ -r /etc/bash/gaboshlib.include ]] && source /etc/bash/gaboshlib.include || true
source "${g_script_dir}/symbios-lib.sh"

# Parse options
g_check=0
while [[ $# -gt 0 ]]
do
  case "$1" in
    -h|--help)
      f_usage
      exit 0
      ;;
    --check)
      g_check=1
      shift
      ;;
    *)
      g_echo_error "Unknown option: $1"
      f_usage >&2
      exit 2
      ;;
  esac
done

g_mailcow_root="${g_services_root}/mailcow"
if [[ ! -d "$g_mailcow_root" ]]
then
  g_echo_error "Mailcow directory not found: ${g_mailcow_root}"
  exit 1
fi

g_marker="mailcow-tls"
g_changed=0

# Replace only the SymbiOS-managed block and keep operator content.
function f_replace_block {
  local f_path="$1" f_content="$2" f_tmp f_old=""

  mkdir -p "$(dirname "$f_path")"
  f_tmp="$(mktemp "${f_path}.tmp.XXXXXX")"

  if [[ -f "$f_path" ]]
  then
    f_old="$(cat "$f_path")"
    f_cat_block_file "$f_path" "$f_content" > "$f_tmp"
  else
    f_cat_block_file "" "$f_content" > "$f_tmp"
  fi

  if [[ "$f_old" == "$(cat "$f_tmp")" ]]
  then
    rm -f "$f_tmp"
    return 0
  fi

  if [[ "$g_check" -eq 1 ]]
  then
    g_echo "would update ${f_path}"
    rm -f "$f_tmp"
    g_changed=1
    return 0
  fi

  if ! install -o root -g docker -m 0640 "$f_tmp" "$f_path"
  then
    rm -f "$f_tmp"
    g_echo_error "Could not write ${f_path}"
    exit 1
  fi
  rm -f "$f_tmp"
  g_echo "updated ${f_path}"
  g_changed=1
}

# Emit the existing file with the managed block inserted or replaced.
function f_cat_block_file {
  local f_path="$1" f_content="$2"
  local f_start="# BEGIN ANSIBLE MANAGED BLOCK ${g_marker}"
  local f_end="# END ANSIBLE MANAGED BLOCK ${g_marker}"

  if [[ -z "$f_path" ]]
  then
    printf '%s\n%s\n%s\n' "$f_start" "$f_content" "$f_end"
    return 0
  fi

  awk -v start="$f_start" -v end="$f_end" -v content="$f_content" '
    BEGIN { inblock = 0; found = 0 }
    $0 == start { inblock = 1; found = 1; print; print content; next }
    inblock == 1 && $0 == end { inblock = 0; print; next }
    inblock == 1 { next }
    { print }
    END {
      if (!found) {
        print start
        print content
        print end
      }
    }
  ' "$f_path"
}

# The hybrid group only works when the running Postfix image knows it.
function f_postfix_hybrid_supported {
  local f_id f_groups

  f_id="$(docker ps -qaf name=postfix-mailcow 2>/dev/null | head -n 1)"
  [[ -n "$f_id" ]] || return 1
  f_groups="$(docker exec "$f_id" openssl list -tls-groups -tls1_3 2>/dev/null || true)"
  [[ -n "$f_groups" ]] || return 1
  tr ':' '\n' <<< "$f_groups" | grep -qx 'X25519MLKEM768'
}

# Dovecot: TLS 1.2 floor, AEAD-only TLS 1.2 suites, server preference.
# TLS 1.3 ciphersuites and groups stay at the OpenSSL defaults (hybrid KEX).
g_dovecot_block="$(cat << 'EOF'
ssl_min_protocol = TLSv1.2
ssl_prefer_server_ciphers = yes
ssl_cipher_list = ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305:DHE-RSA-AES128-GCM-SHA256:DHE-RSA-AES256-GCM-SHA384:DHE-RSA-CHACHA20-POLY1305
EOF
)"

# Postfix in-bounds hardening. The cipher list stays at the library default
# for port 25: generic senders must keep working, and OpenSSL already rejects
# the weak legacy suites. Only the protocol floor and the group list change.
if f_postfix_hybrid_supported
then
  g_postfix_curves="tls_eecdh_auto_curves = X25519MLKEM768 X25519 X448 prime256v1 secp384r1 secp521r1"
  g_postfix_pq="hybrid"
else
  g_postfix_curves="# The running Postfix image does not advertise X25519MLKEM768; keeping its default curves."
  g_postfix_pq="classic"
fi

g_postfix_block="$(cat << EOF
${g_postfix_curves}
tls_preempt_cipherlist = yes
smtpd_tls_protocols = >=TLSv1.2
smtpd_tls_mandatory_protocols = >=TLSv1.2
smtps_smtpd_tls_mandatory_protocols = >=TLSv1.2
submission_smtpd_tls_mandatory_protocols = >=TLSv1.2
EOF
)"

f_replace_block "${g_mailcow_root}/data/conf/dovecot/extra.conf" "$g_dovecot_block"
f_replace_block "${g_mailcow_root}/data/conf/postfix/extra.cf" "$g_postfix_block"

g_echo "postfix-pq: ${g_postfix_pq}"
if [[ "$g_changed" -eq 1 ]]
then
  g_echo "mailcow-tls-changed"
else
  g_echo "mailcow-tls-unchanged"
fi
