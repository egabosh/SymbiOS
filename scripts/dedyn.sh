#!/bin/bash
# Copyright (c) 2026, Oliver Bohlen
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program.  If not, see <https://www.gnu.org/licenses/>.

function f_usage {
  cat << EOF
Usage: $(basename "$0")

SymbiOS deSEC DynDNS updater. Reads the API token from the central secret
store and ddns_host/ddns_ipv6 from inventory.yml, ensures the domain exists on
desec.io and updates the DNS record(s) to the current public IPv4 (and IPv6
if enabled) address.
Runs from cron; no arguments. Logs to <log>/dedyn.log.

Options:
  -h, --help          Show this help and exit
EOF
}

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]
then
  f_usage
  exit 0
fi

# Source gaboshlib for utility functions
. /etc/bash/gaboshlib.include
g_symbios_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$g_symbios_dir/symbios-lib.sh"
f_no_args "$@"
g_lockfile

# Log to shared log file
g_dedyn_log="${g_log_dir}/dedyn.log"
exec > >(tee -a "$g_dedyn_log") 2>&1

# Skip silently when DDNS is not used on this host. This must happen before
# touching the secret store: self-managed hosts have no ddns_apikey, and a
# failed lookup would notify on every cron tick (g_echo_error -> notify.sh).
# Only an explicit "self-managed" skips; legacy hosts with an empty dns_mode
# but a configured ddns_host keep working as before.
dedynhosts="$(f_symbios_var ddns_host '')"
doipv6="$(f_symbios_var ddns_ipv6 '')"
if [[ "$(f_symbios_var dns_mode '')" == "self-managed" || -z "${dedynhosts}" ]]
then
  exit 0
fi

# deDyn/deSEC-Settings: the API token comes from the central secret store.
# ddns_host and ddns_ipv6 stay in inventory (they are not secrets).
dedynpw=""
if f_secret_get_to_file ddns_apikey
then
  dedynpw="$(<"${g_secret_file_path}")"
else
  # Migration fallback: read a legacy plaintext inventory value. New installs
  # always use the store (settings script writes only a reference there).
  dedynpw="$(f_symbios_var ddns_apikey '')"
  if [[ "${dedynpw}" == secret:* ]]
  then
    dedynpw=""
  fi
fi

# Keep the token out of curl's argv: -K reads the Authorization header from a
# transient 0600 config file, shredded on exit with the other secret files.
if [[ -n "${dedynpw}" ]]
then
  g_dedyn_curl_cfg=$(mktemp "${g_config_dir}/.dedyn-curl-XXXXXX") || exit 1
  chmod 0600 "${g_dedyn_curl_cfg}" || exit 1
  printf 'header = "Authorization: Token %s"\n' "${dedynpw}" > "${g_dedyn_curl_cfg}" || exit 1
  g_secret_files+=("${g_dedyn_curl_cfg}")
  f_secret_cleanup_register
fi

# Validate config
if [[ -z "${dedynpw}" ]]
then
  g_echo_error "ddns_apikey not set in the secret store or inventory.yml"
  exit 1
fi

# Ensure domain exists on desec.io (create if not)
function f_ensure_domain {
  local f_domain="$1"
  local f_exists f_attempt f_wait f_headers
  # Check if domain already exists. On HTTP 429 (rate limited) retry a few
  # times honouring Retry-After (capped so one cron tick can never outlive its
  # 5-minute interval): the per-account sliding window usually frees up within
  # seconds-to-minutes, and giving up here would abort the whole run over a
  # transient throttle.
  for f_attempt in 1 2 3; do
    f_headers=$(curl -s -D- -o /dev/null \
      "https://desec.io/api/v1/domains/${f_domain}/" \
      --config "${g_dedyn_curl_cfg}")
    f_exists=$(echo "${f_headers}" | grep '^HTTP' | tail -1 | awk '{print $2}')
    [[ "${f_exists}" != "429" ]] && break
    f_wait=$(echo "${f_headers}" | grep -i '^retry-after:' | tail -1 | tr -dc '0-9')
    [[ -z "${f_wait}" || "${f_wait}" -gt 130 ]] && f_wait=65
    g_echo_note "Rate limited checking domain ${f_domain}, waiting ${f_wait}s (attempt ${f_attempt}/3)..."
    sleep "${f_wait}"
  done
  if [[ "${f_exists}" == "404" ]]
  then
    # Domain does not exist, create it
    g_echo_ok "Creating domain ${f_domain} on desec.io..."
    local f_create
    f_create=$(curl -s -o /dev/null -w "%{http_code}" \
      -X POST "https://desec.io/api/v1/domains/" \
      --config "${g_dedyn_curl_cfg}" \
      --header "Content-Type: application/json" \
      --data "{\"name\": \"${f_domain}\"}")
    if [[ "${f_create}" == "201" ]]
    then
      g_echo_ok "Domain ${f_domain} created successfully"
    else
      g_echo_error "Failed to create domain ${f_domain} (HTTP ${f_create})"
      return 1
    fi
  elif [[ "${f_exists}" == "200" ]]
  then
    g_echo_ok "Domain ${f_domain} already exists"
  else
    g_echo_error "Cannot check domain ${f_domain} (HTTP ${f_exists})"
    return 1
  fi
}

# Fetch the RRsets of a domain as JSON via the deSEC API (authoritative, unlike
# a DNS lookup: routers that hijack port 53 answer local addresses for
# *.dedyn.io and would make every run see "stale" records and re-update).
# Retries on HTTP 429 honouring Retry-After (capped); prints nothing when the
# API stays unreachable, so callers must treat empty output as "unknown, skip".
function f_dedyn_rrsets {
  local f_domain="$1"
  local f_code f_attempt f_wait f_headers
  for f_attempt in 1 2 3; do
    f_headers=$(curl -s -D- -o "${g_tmp}/.rrsets-body" \
      "https://desec.io/api/v1/domains/${f_domain}/rrsets/" \
      --config "${g_dedyn_curl_cfg}")
    f_code=$(echo "${f_headers}" | grep '^HTTP' | tail -1 | awk '{print $2}')
    if [[ "${f_code}" == "200" ]]
    then
      cat "${g_tmp}/.rrsets-body"
      return 0
    fi
    if [[ "${f_code}" != "429" ]]
    then
      g_echo_error "Cannot fetch RRsets for ${f_domain} (HTTP ${f_code})"
      return 1
    fi
    f_wait=$(echo "${f_headers}" | grep -i '^retry-after:' | tail -1 | tr -dc '0-9')
    [[ -z "${f_wait}" || "${f_wait}" -gt 130 ]] && f_wait=65
    g_echo_note "Rate limited fetching RRsets for ${f_domain}, waiting ${f_wait}s (attempt ${f_attempt}/3)..."
    sleep "${f_wait}"
  done
  g_echo_error "RRsets for ${f_domain} still rate limited after 3 attempts"
  return 1
}

# Check whether an exact IP is present in the apex A/AAAA RRset of a zone JSON
function f_dedyn_zone_has_ip {
  local f_zone="$1"
  local f_type="$2"
  local f_ip="$3"
  echo "${f_zone}" | jq -r --arg t "${f_type}" \
    '.[] | select(.subname=="" and .type==$t) | .records[]' 2>/dev/null | grep -qxF "${f_ip}"
}

# Get IP(s)
g_ipv4=""
g_ipv6=""

# Fetch IPv6 address if enabled. Prefer the locally configured stable GUA:
# the default-route interface's global address without a temporary/deprecated
# flag (GUA = first hex digit 2 or 3, i.e. 2000::/3). With privacy extensions
# enabled the outbound source is a rotating temporary address, so the echo
# services would publish that rotating address instead of the stable one that
# inbound traffic reaches. Fall back to the echo service when no local stable
# GUA exists (e.g. behind NAT64 or a non-SLAAC uplink).
if [[ -n "${doipv6}" ]]
then
  g_echo_note "Fetching IPv6 address..."
  f_uplink=$(ip -6 route show default 2>/dev/null | awk '{for (i = 1; i <= NF; i++) if ($i == "dev") {print $(i+1); exit}}')
  if [[ -n "${f_uplink}" ]]
  then
    # Field layout of `ip -6 -o addr`: 1=idx: 2=dev 3=inet6 4=addr/plen, flags from $7.
    # GUA filter: first hex digit 2 or 3 (2000::/3); skip temporary/deprecated/
    # tentative/dadfailed/optimistic addresses so only the stable one remains.
    g_ipv6=$(ip -6 -o addr show dev "${f_uplink}" scope global 2>/dev/null | awk '
      $4 ~ /^[23]/ {
        skip = 0
        for (i = 7; i <= NF; i++)
          if ($i == "temporary" || $i == "deprecated" || $i == "tentative" || $i == "dadfailed" || $i == "optimistic")
            skip = 1
        if (!skip) {split($4, a, "/"); print a[1]; exit}
      }')
  fi
  if [[ -n "${g_ipv6}" ]]
  then
    g_echo_ok "IPv6 (local stable GUA): ${g_ipv6}"
  else
    g_echo_note "No local stable GUA found, falling back to echo service"
    g_ipv6=$(curl -s https://checkipv6.dedyn.io/ 2>/dev/null)
  fi
  if ! g_valid_ipv6 "${g_ipv6}"
  then
    g_echo_error "Did not receive a valid IPv6 address: ${g_ipv6}"
    doipv6=""
  else
    g_echo_ok "IPv6: ${g_ipv6}"
  fi
fi

# Fetch IPv4 address if not IPv6-only
if ! echo "${doipv6}" | grep -q "only"
then
  g_echo_note "Fetching IPv4 address..."
  g_ipv4=$(curl -s https://checkipv4.dedyn.io/ 2>/dev/null)
  if ! g_valid_ipv4 "${g_ipv4}"
  then
    g_echo_error_exit "Did not receive a valid IPv4 address: ${g_ipv4}"
  fi
  g_echo_ok "IPv4: ${g_ipv4}"
fi

# Determine update server and string based on IP mode
g_updatesrv="update.dedyn.io"
if echo "${doipv6}" | grep -q "only"
then
  g_updatesrv="update6.dedyn.io"
  g_updatestring="myipv6=${g_ipv6}"
elif [[ -n "${doipv6}" ]]
then
  g_updatestring="myipv4=${g_ipv4}&myipv6=${g_ipv6}"
else
  g_updatestring="myipv4=${g_ipv4}"
fi

# Iterate over all configured DynDNS hosts
for g_dynaddr in ${dedynhosts}
do
  g_changed=""
  g_dynaddr="${g_dynaddr%.dedyn.io}"
  g_dynaddr="${g_dynaddr}.dedyn.io"

  # Ensure domain exists on desec.io
  f_ensure_domain "${g_dynaddr}" || continue

  # Fetch the current zone via the API instead of a DNS lookup: routers that
  # hijack port 53 answer local addresses for *.dedyn.io, which made every run
  # see "stale" records and re-update forever (rate-limit storm). If the zone
  # cannot be fetched, skip this domain for this run - blind updates against an
  # unknown state are what exhausted the API quota in the first place.
  g_zone=$(f_dedyn_rrsets "${g_dynaddr}")
  if [[ -z "${g_zone}" ]]
  then
    continue
  fi

  for g_ip in ${g_ipv4} ${g_ipv6}
  do
    if [[ -z "${g_ip}" ]]
    then
      continue
    fi
    # Record type from the address family
    if echo "${g_ip}" | grep -q ":"
    then
      g_ip_type="AAAA"
    else
      g_ip_type="A"
    fi
    # Check if IP is already up to date (exact match in the apex RRset)
    if f_dedyn_zone_has_ip "${g_zone}" "${g_ip_type}" "${g_ip}"
    then
      g_echo_ok "DynDNS IP ${g_ip} for ${g_dynaddr} up to date"
    else
      # Update DynDNS record with new IP
      g_echo_note "Updating DynDNS IP ${g_ip} for ${g_dynaddr}..."
      g_response=$(curl -s -o /dev/null -w "%{http_code}" \
        "https://${g_updatesrv}/?hostname=${g_dynaddr}&${g_updatestring}" \
        --config "${g_dedyn_curl_cfg}")
      if [[ "${g_response}" == "200" ]] || [[ "${g_response}" == "204" ]]
      then
        g_echo_ok "DynDNS IP ${g_ip} for ${g_dynaddr} renewed"
        g_changed=1
        # Restart Traefik if ACME errors detected
        if [[ -f "${g_base_services_root}/traefik/docker-compose.yml" ]]
        then
          if docker compose -f "${g_base_services_root}/traefik/docker-compose.yml" logs 2>/dev/null | grep -q "error.*acme-challenge"
          then
            docker compose -f "${g_base_services_root}/traefik/docker-compose.yml" up -d --force-recreate
          fi
        fi
        [[ -x "${g_services_root}/turn/newip.sh" ]] && "${g_services_root}/turn/newip.sh"
      else
        g_echo_error "Failed to update DynDNS IP ${g_ip} for ${g_dynaddr} (HTTP ${g_response})"
      fi
    fi
  done

  # IPv6-only mode: delete A record if present
  if echo "${doipv6}" | grep -q "only"
  then
    # Check if A record exists and delete it
    if echo "${g_zone}" | jq -r '.[] | select(.subname=="" and .type=="A") | .records[]' 2>/dev/null | grep -q .
    then
      g_echo_note "Deleting A record (IPv6-only mode)..."
      g_del_response=$(curl -s -o /dev/null -w "%{http_code}" -X DELETE \
        "https://desec.io/api/v1/domains/${g_dynaddr}/rrsets/%40/A/" \
        --config "${g_dedyn_curl_cfg}")
      if [[ "${g_del_response}" == "200" ]] || [[ "${g_del_response}" == "204" ]]
      then
        g_echo_ok "A record deleted"
        g_changed=1
      else
        g_echo_error "Failed to delete A record for ${g_dynaddr} (HTTP ${g_del_response})"
      fi
    fi
  fi

  # Post-update actions if domain was changed
  if [[ "${g_changed}" == "1" ]]
  then
    # Ensure wildcard CNAME record exists (zone already fetched above)
    if ! echo "${g_zone}" | jq -r '.[] | select(.subname=="*" and .type=="CNAME") | .records[]' 2>/dev/null | grep -q "^${g_dynaddr}\.$"
    then
      g_echo_note "Creating wildcard CNAME for ${g_dynaddr}..."
      g_cname_response=$(curl -s -o /dev/null -w "%{http_code}" -X POST \
        "https://desec.io/api/v1/domains/${g_dynaddr}/rrsets/" \
        --config "${g_dedyn_curl_cfg}" \
        --header "Content-Type: application/json" \
        --data "{\"subname\": \"*\", \"type\": \"CNAME\", \"ttl\": 3600, \"records\": [\"${g_dynaddr}.\"]}")
      if [[ "${g_cname_response}" == "201" ]]
      then
        g_echo_ok "Wildcard CNAME created"
      else
        g_echo_error "Failed to create wildcard CNAME for ${g_dynaddr} (HTTP ${g_cname_response})"
      fi
    fi
    # Ensure Let's Encrypt CAA record exists
    if ! echo "${g_zone}" | jq -r '.[] | select(.subname=="" and .type=="CAA") | .records[]' 2>/dev/null | grep -q '128 issue "letsencrypt.org"'
    then
      g_echo_note "Creating CAA record for Let's Encrypt..."
      g_caa_response=$(curl -s -o /dev/null -w "%{http_code}" -X POST \
        "https://desec.io/api/v1/domains/${g_dynaddr}/rrsets/" \
        --config "${g_dedyn_curl_cfg}" \
        --header "Content-Type: application/json" \
        --data "{\"subname\": \"\", \"type\": \"CAA\", \"ttl\": 3600, \"records\": [\"128 issue \\\"letsencrypt.org\\\"\"]}")
      if [[ "${g_caa_response}" == "201" ]]
      then
        g_echo_ok "CAA record created"
      else
        g_echo_error "Failed to create CAA record for ${g_dynaddr} (HTTP ${g_caa_response})"
      fi
    fi
    # Wait for API rate limiting
    g_echo_note "Waiting for API rate limit..."
    sleep "$(shuf -i 61-120 -n 1)"
  fi
done
