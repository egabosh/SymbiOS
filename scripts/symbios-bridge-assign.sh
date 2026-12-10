#!/bin/bash
# SymbiOS - Apply interface-to-bridge assignments and persist them across
# reboots in /etc/rc.local.

function f_usage {
  cat << EOF
Usage: $(basename "$0")

Apply interface-to-bridge assignments and persist them across reboots in
/etc/rc.local. Reads a JSON dict (interface -> bridge) from stdin, applies
it immediately with \`ip link set ... master ...\`, releases interfaces that
were dropped, and regenerates the rc.local boot block. Without stdin (e.g.
a playbook reapply) the assignments from inventory.yml are re-applied.

Input example:
  echo '{"wlan0":"br-lan","eth1":"br-lan"}' | $(basename "$0")

Options:
  -h, --help          Show this help and exit
EOF
}

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]
then
  f_usage
  exit 0
fi

# Reads a JSON dict (interface -> bridge) from stdin, applies it immediately
# with `ip link set ... master ...`, releases interfaces that were dropped,
# and regenerates the rc.local boot block (markers below) so the assignments
# are restored once networking is up after boot.
#
# Only names matching [A-Za-z0-9_.@-] are accepted; everything else is
# rejected so command injection is impossible.

source /etc/bash/gaboshlib.include
g_symbios_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$g_symbios_dir/symbios-lib.sh"

g_marker="SymbiOS Network Bridge Assignments"
g_pairs_file="$(mktemp)"
g_old_pairs_file="$(mktemp)"
# Own temp files first, then the gaboshlib EXIT trap (rm -r $g_tmp).
# A plain trap ... EXIT here would replace it and leak the $g_tmp dir.
trap 'rm -f "${g_pairs_file}" "${g_old_pairs_file}"; eval "${g_trap_exit:-}"' EXIT

# Parse a JSON dict into "iface<TAB>bridge" lines (stdin -> stdout).
# Validates names against [A-Za-z0-9_.@-] and rejects non-object input.
f_parse_pairs() {
  printf '%s' "$1" | jq -r '
    def name_ok: test("^[A-Za-z0-9_.@-]+$");
    if type != "object" then ("invalid assignments" | halt_error(2)) else . end
    | to_entries
    | map([.key, (.value | tostring)])
    | if any(.[]; (.[0] | name_ok | not) or (.[1] | name_ok | not))
      then ("invalid interface or bridge name" | halt_error(2))
      else . end
    | sort_by(.[0])
    | .[] | "\(.[0])\t\(.[1])"
  ' 2>/dev/null
}

# Insert/replace the marker block in /etc/rc.local (idempotent). The ignored
# marker in the heredoc gets replaced at runtime via string substitution.
f_rc_update() {
  python3 - "$g_marker" "$1" <<'PYEOF'
import sys

marker, block = sys.argv[1], sys.argv[2]
rc_path = "/etc/rc.local"
begin = "# " + marker
end = "# " + marker + " end"

try:
    with open(rc_path) as fh:
        content = fh.read()
except FileNotFoundError:
    content = ""
if content and not content.endswith("\n"):
    content += "\n"

blocktext = ""
if block:
    blocktext = (
        "{begin}\n"
        "# Restore interface-to-bridge assignments (managed by "
        "Settings -> Network Bridges).\n"
        "{block}\n"
        "{end}\n"
    ).format(begin=begin, block=block, end=end)

# Build the new file line by line, dropping any old marker range (identical
# for first install and rerun, so the update is idempotent). Exact equality
# is used for the markers so the end marker ("<begin> end") cannot be
# mistaken for a new begin marker (startswith would match both).
lines = content.splitlines(keepends=True)
out = []
skipping = False
for line in lines:
    if line.strip() == begin:
        skipping = True
        continue
    if line.strip() == end:
        skipping = False
        continue
    if not skipping:
        out.append(line)

if blocktext:
    # Insert the (new) block before the final "exit 0" line. Leftover blank
    # lines from a previous block are dropped first, so repeated runs leave
    # the file byte-identical (no blank lines pile up).
    inserted = False
    result = []
    for line in out:
        if not inserted and line.strip() == "exit 0":
            while result and result[-1].strip() == "":
                result.pop()
            result.append("\n" + blocktext)
            inserted = True
        result.append(line)
    if not inserted:
        while result and result[-1].strip() == "":
            result.pop()
        if result and not result[-1].endswith("\n"):
            result[-1] += "\n"
        result.append(blocktext + "\n")
    out = result

new_content = "".join(out).rstrip("\n") + "\n"
if new_content == content.rstrip("\n") + "\n":
    sys.exit(0)  # unchanged

with open(rc_path, "w") as fh:
    fh.write(new_content)
try:
    import os
    os.chmod(rc_path, 0o755)
except Exception:
    pass
PYEOF
}

# Read the stored assignments dict from inventory.yml as compact JSON.
f_read_inventory_assignments() {
  f_symbios_var_json bridge_assignments
}

# Read the JSON from stdin (the WebUI/detached job pipes the .input file).
# Without stdin (e.g. playbook reapply) fall back to the inventory value so a
# reapply re-establishes the current assignments.
g_json="$(cat)"
if [[ -z "${g_json}" ]]
then
  g_json="$(f_read_inventory_assignments)"
fi
[[ -z "${g_json}" ]] && g_json='{}'

# Parse the submitted assignments.
if ! f_parse_pairs "${g_json}" > "${g_pairs_file}"
then
  f_json_error "Invalid bridge assignments: expected an object mapping interfaces to bridges"
fi

# Previous assignments from the inventory (state already applied before).
g_old_json="$(f_read_inventory_assignments)"
[[ -z "${g_old_json}" ]] && g_old_json='{}'
f_parse_pairs "${g_old_json}" > "${g_old_pairs_file}" 2>/dev/null || true

# Collect the new interface set so dropped interfaces can be released.
g_new_ifaces=""
while IFS=$'\t' read -r f_iface f_bridge
do
  [[ -z "${f_iface}" ]] && continue
  g_new_ifaces="${g_new_ifaces} ${f_iface}"
done < "${g_pairs_file}"

# 1. Release interfaces that are no longer assigned to any bridge.
if [[ -s "${g_old_pairs_file}" ]]
then
  while IFS=$'\t' read -r f_iface f_bridge
  do
    [[ -z "${f_iface}" ]] && continue
    if [[ " ${g_new_ifaces} " != *" ${f_iface} "* ]]
    then
      g_echo_debug "Releasing interface ${f_iface} from ${f_bridge}"
      ip link set "${f_iface}" nomaster 2>/dev/null || true
    fi
  done < "${g_old_pairs_file}"
fi

# 2. Apply the new assignments. The bridge must already exist; a missing
#    bridge is an error the WebUI user should see immediately.
g_error=""
while IFS=$'\t' read -r f_iface f_bridge
do
  [[ -z "${f_iface}" ]] && continue
  if ! ip -o link show type bridge 2>/dev/null | awk -F': ' '{print $2}' | grep -qx "${f_bridge}"
  then
    g_echo_error "Bridge '${f_bridge}' does not exist - cannot assign ${f_iface}"
    g_error="yes"
    continue
  fi
  g_echo "Assigning ${f_iface} to bridge ${f_bridge}"
  if ! ip link set "${f_iface}" master "${f_bridge}"
  then
    # A wireless interface in station mode cannot be enslaved. If a WLAN
    # access point is configured for it, start hostapd first: the mac80211
    # AP mode allows bridging, and this keeps the apply independent of boot
    # order (bridge assignments run before the hostapd rc.local block).
    if iw dev "${f_iface}" info >/dev/null 2>&1 && \
       [[ "$(f_symbios_var ap_configured false)" == "true" ]] && \
       [[ "$(f_symbios_var ap_enabled true)" == "true" ]] && \
       [[ "$(f_symbios_var ap_interface wlan0)" == "${f_iface}" ]]
    then
      g_echo_note "Starting hostapd so ${f_iface} can be bridged in AP mode"
      systemctl start hostapd 2>/dev/null || true
      sleep 2
      # brcmfmac enables power save on the AP VIF by default and the firmware
      # then stops transmitting beacons - force it off after the start.
      iw dev "${f_iface}" set power_save off 2>/dev/null || true
    fi
    if ! ip link set "${f_iface}" master "${f_bridge}"
    then
      g_echo_error "Failed to assign ${f_iface} to bridge ${f_bridge}"
      g_error="yes"
    fi
  fi
done < "${g_pairs_file}"

# 3. Regenerate the rc.local block with the submitted assignments. This is
#    done even when an error occurred above so the boot block always matches
#    the saved config.
g_rc_block=""
while IFS=$'\t' read -r f_iface f_bridge
do
  [[ -n "${g_rc_block}" ]] && g_rc_block="${g_rc_block}"$'\n'
  g_rc_block="${g_rc_block}ip link set ${f_iface} master ${f_bridge} >/dev/null 2>&1 || true"
done < "${g_pairs_file}"
f_rc_update "${g_rc_block}"

# 4. Keep assigned interfaces unmanaged by NetworkManager. Without this NM
#    may reconfigure a member (or drop it from the bridge) on carrier change
#    or replug, which breaks the assignment at runtime. The file is owned by
#    this script (separate from symbios-wlan-ap.conf).
g_nm_conf="/etc/NetworkManager/conf.d/symbios-bridge-assignments.conf"
g_nm_unmanaged=""
while IFS=$'\t' read -r f_iface f_bridge
do
  [[ -z "${f_iface}" ]] && continue
  if [[ -n "${g_nm_unmanaged}" ]]
  then
    g_nm_unmanaged="${g_nm_unmanaged};interface-name:${f_iface}"
  else
    g_nm_unmanaged="interface-name:${f_iface}"
  fi
done < "${g_pairs_file}"
if [[ -n "${g_nm_unmanaged}" ]]
then
  g_nm_new="# SymbiOS bridge members - see Settings -> Network Bridges"$'\n'"[keyfile]"$'\n'"unmanaged-devices=${g_nm_unmanaged}"$'\n'
  g_nm_old=""
  [[ -f "${g_nm_conf}" ]] && g_nm_old="$(cat "${g_nm_conf}")"
  if [[ "${g_nm_old}" != "${g_nm_new}" ]]
  then
    printf '%s' "${g_nm_new}" > "${g_nm_conf}"
    if command -v nmcli >/dev/null 2>&1 && nmcli -t -f RUNNING general status 2>/dev/null | grep -qx 'running'
    then
      nmcli general reload conf >/dev/null 2>&1 || true
      # Mark currently managed members unmanaged so NM stops touching them now.
      while IFS=$'\t' read -r f_iface f_bridge
      do
        [[ -z "${f_iface}" ]] && continue
        nmcli device set "${f_iface}" managed no >/dev/null 2>&1 || true
      done < "${g_pairs_file}"
    fi
  fi
else
  if [[ -f "${g_nm_conf}" ]]
  then
    rm -f "${g_nm_conf}"
    if command -v nmcli >/dev/null 2>&1 && nmcli -t -f RUNNING general status 2>/dev/null | grep -qx 'running'
    then
      nmcli general reload conf >/dev/null 2>&1 || true
    fi
  fi
fi

if [[ -n "${g_error}" ]]
then
  exit 1
fi
# The colliding comment on the inventory write is avoided: this script reports
# success, the WebUI already saved the assignments into inventory.yml before
# starting the job, so no write-back is needed here.
exit 0