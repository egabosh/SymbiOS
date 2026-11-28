#!/bin/bash
# Query the Matter server for node availability.

function f_usage {
  cat << EOF
Usage: $(basename "$0") [--json]

Prints Matter node availability as JSON with node_id, available and addresses.
Without --json, prints a manual diagnostic of unavailable nodes that still
answer to ping. ha_pingcheck uses --json once per minute to map nodes to hosts.

Options:
  --json       Print all nodes as JSON instead of the ping-based diagnostic.
  -h, --help   Show this help and exit
EOF
}

g_json_output=false
while [[ $# -gt 0 ]]
do
  case "$1" in
    --json)
      g_json_output=true
      shift
      ;;
    -h|--help)
      f_usage
      exit 0
      ;;
    *)
      printf 'Unknown argument: %s (expected --json or --help)\n' "$1" >&2
      f_usage >&2
      exit 2
      ;;
  esac
done

[[ -r /etc/bash/gaboshlib.include ]] && source /etc/bash/gaboshlib.include || true
g_symbios_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "${g_symbios_dir}/symbios-lib.sh"

# The Matter server is optional; stay quiet when it is not installed.
if ! docker inspect matter >/dev/null 2>&1
then
  exit 0
fi

# Query the Matter server API from inside its container. A listener task must
# run while commands are sent, otherwise the client never consumes results.
function f_matter_nodes_json {
  local f_all="$1"
  docker exec -i matter python3 - "$f_all" <<'PY'
import asyncio
import json
import sys

import aiohttp
from matter_server.client.client import MatterClient


async def main():
    all_nodes = len(sys.argv) > 1 and sys.argv[1] == "all"
    async with aiohttp.ClientSession() as session:
        client = MatterClient("ws://127.0.0.1:5580/ws", session)
        listener = asyncio.create_task(client.start_listening())
        for _ in range(50):
            if client._nodes:
                break
            await asyncio.sleep(0.1)
        # ha_pingcheck needs all nodes to map addresses to DHCP hostnames;
        # default mode only probes unavailable nodes. Query in parallel so a
        # stale node cannot block either caller.
        if all_nodes:
            node_ids = list(client._nodes)
        else:
            node_ids = [
                node_id
                for node_id, node in client._nodes.items()
                if not node.available
            ]

        async def f_addresses(node_id):
            try:
                return await asyncio.wait_for(
                    client.get_node_ip_addresses(node_id, prefer_cache=True), 3
                )
            except Exception:
                return []

        f_all_addresses = await asyncio.gather(
            *(f_addresses(node_id) for node_id in node_ids)
        )
        result = [
            {
                "node_id": node_id,
                "available": bool(client._nodes[node_id].available),
                "addresses": addresses,
            }
            for node_id, addresses in zip(node_ids, f_all_addresses)
        ]
        print(json.dumps(result))
        listener.cancel()
        try:
            await listener
        except asyncio.CancelledError:
            pass


asyncio.run(main())
PY
}

# Probe one address. Strip the zone suffix; iot0 supplies it for link-local.
function f_ping_addr {
  local f_addr="${1%%%*}"
  if [[ "$f_addr" == *:* ]]
  then
    ping6 -c 2 -W 2 -I iot0 "$f_addr" >/dev/null 2>&1
  else
    ping -c 2 -W 2 "$f_addr" >/dev/null 2>&1
  fi
}

if [[ "$g_json_output" == true ]]
then
  f_mode="all"
else
  f_mode="unavailable"
fi

f_json="$(f_matter_nodes_json "$f_mode" 2>/dev/null || true)"
[[ -n "$f_json" ]] || exit 0

if [[ "$g_json_output" == true ]]
then
  printf '%s\n' "$f_json"
  exit 0
fi

while IFS=$'\t' read -r f_node f_available f_addrs
do
  [[ "$f_available" == "false" ]] || continue
  IFS=',' read -ra f_addr_list <<< "$f_addrs"
  for f_addr in "${f_addr_list[@]}"
  do
    [[ -n "$f_addr" ]] || continue
    if f_ping_addr "$f_addr"
    then
      g_echo "Matter node ${f_node} unavailable but pingable via ${f_addr}"
      break
    fi
  done
done < <(jq -r '.[] | [.node_id, (.available | tostring), (.addresses | join(","))] | @tsv' <<< "$f_json")
