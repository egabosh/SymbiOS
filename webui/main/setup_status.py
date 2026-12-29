# SymbiOS - Debian-based server management platform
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

"""Setup status derivation for the WebUI.

Derives the state of every setup step from real configuration
(inventory.yml + runchecks-results.json), so the /setup/ assistant and
the per-page status badges never go stale and are never duplicated.

No host execution happens here - only local file reads inside the
container (/config and /log mounts).
"""

import json
import os

RUNCHECKS_FILE = '/log/runchecks-results.json'

# Plain-language explanations shown on each settings page ("What is this page for?").
PAGE_EXPLAIN = {
    'dns': (
        'The server needs a name on the internet, e.g. '
        '<code>my-server.dedyn.io</code>. All services will be reachable '
        'under this name and Let\u2019s Encrypt will issue certificates for it.'
    ),
    'resolver': (
        'Which DNS servers the system resolver uses. '
        '<code>Digitalcourage (DNS-over-TLS)</code> suits hosts whose '
        'network provides no DNS of its own. With the switch off, the DNS '
        'assigned via DHCP (e.g. your router) is used - LAN names such as '
        '<code>compute.lan</code> only resolve this way.'
    ),
    'mailserver': (
        'For notifications and 2-Factor Authentication (2FA), the server '
        'needs the ability to send emails. For that, an SMTP account is '
        'configured.'
    ),
    'notifications': (
        'Health-check alerts and system mails to <code>root</code> are '
        'delivered by email and/or into an encrypted matrix room. '
        'At least one of the two channels must be configured.'
    ),
    'news': (
        'SymbiOS reads an RSS/Atom feed (by default the release notes of '
        'this project) and shows new posts in the WebUI. Posts marked as '
        'security or critical raise a health warning and a notification '
        'until you mark them as read.'
    ),
    'matrix': (
        'Sender account for matrix notifications. Messages are sent '
        'E2EE-encrypted into a single room by the matrix-client daemon.'
    ),
    'auth': (
        'Authelia protects all web services with a login. With 2FA, a code '
        'or TOTP token is additionally required when logging in \u2014 this '
        'protects you even if your password is stolen.'
    ),
    'acme': (
        'To prevent the browser from showing a security warning, valid TLS '
        'certificates from Let\u2019s Encrypt are obtained for all services '
        'and renewed automatically.'
    ),
    'ssh-keys': (
        'Here you define which SSH keys may log in as root on the server. '
        'This is more secure than a password.'
    ),
    'backup': (
        'Your data deserves protection: every night SymbiOS automatically '
        'saves a complete snapshot of all data - either only on this server '
        'or additionally on your own backup server (optionally encrypted). '
        'The backup runs before the updates inside the daily maintenance '
        'window (Settings -> Maintenance). If something breaks, you can '
        'restore individual services or the whole system from any day.'
    ),
    'port-forwarding': (
        'For the server to be reachable from outside, ports 80 (HTTP) and '
        '443 (HTTPS) must be forwarded from the router to the server. '
        'SymbiOS can open these ports for you automatically on the router '
        '(or you can do it manually).'
    ),
    'network-bridges': (
        'Physical network interfaces that are not in use (e.g. <code>wlan0</code>) '
        'can be attached to an existing Linux bridge. The assignment is applied '
        'immediately and restored after every reboot from <code>/etc/rc.local</code>. '
        'Docker and SymbiOS-managed bridges are hidden so they cannot be modified.'
    ),
    'disk': (
        'By default, all data is stored on the system SD card. A separate '
        'hard disk provides more space and \u2014 optionally encrypted \u2014 '
        'more security. You can also unlock an encrypted disk or adopt '
        'an existing filesystem without formatting it.'
    ),
    'raid-md': (
        'Classic Linux RAID (mdadm) for whole disks or partitions, '
        'including RAID1 and RAID5 (always ext4). Replace failed disks, '
        'add spares and grow arrays.'
    ),
    'raid-btrfs': (
        'Modern btrfs multi-device storage (usually RAID1 for data and '
        'metadata). Create a new RAID1 for /symbios or /symbios/media, '
        'or manage an existing one: replace disks, add or remove devices, '
        'run scrubs and balances, and watch per-device error counters.'
    ),
    'disk-tools': (
        'Tools for individual disks: identify a disk by its activity LED, '
        'wipe a disk for reuse, or unlock/lock an encrypted LUKS volume '
        'for inspection (without mounting or formatting).'
    ),
    'localization': (
        'Timezone, keyboard and language are used so that times and input '
        'on the server and in the web interface are correct.'
    ),
    'security': (
        'Configure the global password policy for all user accounts. '
        'This applies to the initial admin password change, user creation, '
        'and password resets. You can also set a maximum uptime: a pending '
        'reboot warns immediately on the Health page, and if enabled the host '
        'reboots in the daily maintenance window once that uptime is reached.'
    ),
    'access': (
        'Decide whether the Traefik hosts of your services accept traffic '
        'from the internet or only from internal networks (LAN/VPN). Internet '
        'access is the default; internal hosts get the same source-IP '
        'restriction as the former LAN-only WebUI. Authelia logins still work '
        'as before. Individual services can override the global default on '
        'their detail page.'
    ),
    'updates': (
        'SymbiOS keeps your server up to date automatically once a day: '
        'the operating system, your installed apps and SymbiOS itself. '
        'Updates run after the backup inside the daily maintenance window '
        '(Settings -> Maintenance). On this page you can see the status and '
        'start updates manually at any time - for example right now, without '
        'waiting for the daily run.'
    ),
    'maintenance': (
        'Backup and updates share one daily maintenance window. The backup '
        '(when enabled) always runs first, followed by all update modules, '
        'so the two jobs can never overlap. Change the time here; the '
        'individual settings and manual actions stay on the Backup and '
        'Updates pages.'
    ),
    'ai': (
        'Here you can configure an OpenAI-compatible AI endpoint. The '
        'server URL is stored in the inventory, and an optional API key '
        'can be added if the endpoint requires authentication.'
    ),
    'ai-speech': (
        'Speech-to-text (Whisper) and text-to-speech endpoints used by '
        'OpenWebUI voice features. Keys fall back to the LLM API key '
        'when left empty.'
    ),
    'ai-image': (
        'ComfyUI server for image generation and image editing in '
        'OpenWebUI, plus the checkpoints to use. The edit fields fall '
        'back to the generation values when left empty.'
    ),
    'ai-search': (
        'Retrieval backends for OpenWebUI: the Tika server extracts text '
        'from uploaded documents, SearXNG answers web-search queries.'
    ),
    'media': (
        'Central locations for music, photos, videos, books, documents '
        'and the shared inbox. Services mount these instead of inventing '
        'their own paths; missing directories are created on apply.'
    ),
    'rename': (
        'Any number of named Perl rule lists for the media import tools. Give '
        'each list a purpose: audio and video rules run during imports, '
        'articles runs the legacy movie pass, and custom is stored for later '
        'use. Media helpers select lists by name through '
        'symbios-file-rename.pl -R; purposes can be selected as well. All '
        'lists of one purpose are combined in the order shown here. A fresh '
        'host starts with the SymbiOS standard lists; saving here '
        'overrides them, including with an empty list.'
    ),
    'media-audit': (
        'Any number of named ignore lists for the read-only media audit. '
        'Give each list a purpose: track-check lists hide known special albums, '
        'duplicate lists hide known artist aliases. All lists of one purpose '
        'are combined; custom lists are stored for future checks.'
    ),
    'openvpn': (
        'OpenVPN client tunnels connect the server to remote networks '
        '(e.g. an IoT network behind another router). Each tunnel is '
        'either uploaded once or refreshed from a fetch command on a '
        'schedule.'
    ),
    'wireguard': (
        'WireGuard client tunnels connect the server to remote networks '
        '(e.g. an IoT network behind another router) or to a VPN provider. '
        'Upload the config of the peer, the server applies a sanitized '
        'copy and starts the tunnel.'
    ),
    'secrets': (
        'SymbiOS stores credentials encrypted with age instead of keeping '
        'them in plain text in inventory files or service directories. '
        'The list shows names and rotation metadata only. An explicit reveal '
        'button can show one value in the browser on demand. Rotations are '
        'event-driven and can be rolled back once.'
    ),
}

# Map settings page -> runchecks check name (for the status badge).
PAGE_CHECK = {
    'mailserver': 'smtp',
    'auth': 'twofa',
    'acme': 'certs',
    'disk': 'disk',
    'backup': 'backup',
    'raid-md': 'raid-mdadm',
    'raid-btrfs': 'raid-mdadm',
}


def _load_runchecks():
    """Read the runchecks daemon output, return {name: status}."""
    try:
        with open(RUNCHECKS_FILE) as f:
            data = json.load(f)
    except (FileNotFoundError, json.JSONDecodeError, ValueError):
        return {}
    result = {}
    for c in data.get('checks', []):
        name = c.get('name')
        if name:
            result[name] = c.get('status', 'unknown')
    return result


def _matrix_account_complete(inventory_vars):
    """True when the matrix sender account is fully configured."""
    return bool(inventory_vars.get('matrix_homeserver')
                and inventory_vars.get('matrix_user')
                and inventory_vars.get('matrix_room')
                and (inventory_vars.get('matrix_password')
                     or inventory_vars.get('matrix_token')))


def get_page_badge(page_key, inventory_vars):
    """Compute the status badge for a settings page.

    Returns (status, label, text) where status is one of
    'ok' / 'warn' / 'missing' / 'none'.
    """
    checks = _load_runchecks()

    if page_key == 'localization':
        if inventory_vars.get('localization_configured'):
            return ('ok', 'Configured',
                    'Timezone and keyboard are set up.')
        return ('missing', 'Not configured',
                'Timezone and keyboard are not set up yet.')

    if page_key == 'dns':
        if inventory_vars.get('dns_configured'):
            return ('ok', 'Configured',
                    'The DNS name is set up.')
        return ('missing', 'Not configured',
                'The server has no name on the internet yet.')

    if page_key == 'resolver':
        if inventory_vars.get('resolver_dot') is False:
            return ('ok', 'Configured',
                    'The system resolver uses the DHCP-assigned DNS.')
        return ('ok', 'Configured',
                'The system resolver uses Digitalcourage via DNS-over-TLS.')

    if page_key == 'ai':
        if inventory_vars.get('ai_server'):
            return ('ok', 'Configured',
                    'An OpenAI-compatible endpoint is configured.')
        return ('missing', 'Not configured',
                'No AI endpoint is configured yet.')

    if page_key == 'ai-speech':
        if inventory_vars.get('ai_stt_url') or inventory_vars.get('ai_tts_url'):
            return ('ok', 'Configured',
                    'Speech endpoints are configured.')
        return ('missing', 'Not configured',
                'No speech endpoint is configured yet.')

    if page_key == 'ai-image':
        if inventory_vars.get('ai_image_url'):
            return ('ok', 'Configured',
                    'A ComfyUI image server is configured.')
        return ('missing', 'Not configured',
                'No image server is configured yet.')

    if page_key == 'ai-search':
        if inventory_vars.get('ai_tika_url') or inventory_vars.get('ai_searxng_url'):
            return ('ok', 'Configured',
                    'Retrieval backends are configured.')
        return ('missing', 'Not configured',
                'No retrieval backend is configured yet.')

    if page_key == 'openvpn':
        if inventory_vars.get('openvpn_clients'):
            return ('ok', 'Configured',
                    'At least one OpenVPN client tunnel is configured.')
        return ('missing', 'Not configured',
                'No OpenVPN client tunnel is configured yet.')

    if page_key == 'wireguard':
        if inventory_vars.get('wireguard_clients'):
            return ('ok', 'Configured',
                    'At least one WireGuard client tunnel is configured.')
        return ('missing', 'Not configured',
                'No WireGuard client tunnel is configured yet.')

    if page_key == 'media':
        if inventory_vars.get('media_root'):
            return ('ok', 'Configured',
                    'Shared media directories are configured.')
        return ('missing', 'Not configured',
                'No media root is configured yet.')

    if page_key == 'port-forwarding':
        if inventory_vars.get('port_forwarding_configured'):
            return ('ok', 'All good',
                    'Ports 80/443 are forwarded to the server.')
        if inventory_vars.get('base_domain'):
            return ('warn', 'Configured',
                    'DNS is set up. Open ports 80/443 on the router '
                    '(Port Forwarding page).')
        return ('missing', 'DNS required',
                'First set up a name under DNS.')

    if page_key == 'matrix':
        if _matrix_account_complete(inventory_vars):
            return ('ok', 'Configured',
                    'The matrix sender account is set up.')
        if (inventory_vars.get('matrix_homeserver')
                or inventory_vars.get('matrix_user')
                or inventory_vars.get('matrix_room')):
            return ('warn', 'Incomplete',
                    'The matrix account is only partially configured.')
        return ('missing', 'Not configured',
                'No matrix sender account is configured yet.')

    if page_key == 'notifications':
        mail_on = bool(inventory_vars.get('notify_mail_enabled'))
        matrix_on = bool(inventory_vars.get('notify_matrix_enabled'))
        smtp_ok = bool(inventory_vars.get('smtp_server')
                       and inventory_vars.get('smtp_from'))
        matrix_ok = _matrix_account_complete(inventory_vars)
        if (mail_on and smtp_ok) or (matrix_on and matrix_ok):
            return ('ok', 'Active',
                    'Notifications are delivered via the enabled channels.')
        if (mail_on and not smtp_ok) or (matrix_on and not matrix_ok):
            return ('error', 'Channel broken',
                    'A notification channel is enabled but its backend '
                    '(SMTP / matrix account) is not configured.')
        return ('none', 'Not set up yet',
                'Neither mail nor matrix notifications are enabled.')

    check_name = PAGE_CHECK.get(page_key)
    status = checks.get(check_name) if check_name else None
    if status == 'ok':
        return ('ok', 'All good', 'The service is running and configured.')
    if status == 'error':
        return ('error', 'Problem found',
                'The service reports a problem \u2014 see details on the Health page.')
    if status == 'warn':
        return ('warn', 'Warning', 'The service reports a warning.')
    return ('none', 'Not set up yet', 'This service is not set up yet.')


def setup_steps(inventory_vars, ldap_users=None):
    """Compute the ordered list of setup steps for the /setup/ assistant.

    The steps must be completed in order: the server connection type first
    (it decides which of the following steps are needed), then localization,
    DNS, port forwarding and user creation. Optional settings (disk, TLS,
    SMTP, 2FA) are handled on their own settings pages and are deliberately
    not part of the assistant.

    Each step is a dict: key, title, subtitle, optional, status
    ('done' / 'pending' / 'optional') and url.
    """
    network_type = inventory_vars.get('network_type', '')
    steps = []

    # Step 1: Connection type - first mandatory choice. Determines whether
    # the "Open Ports" step is needed at all.
    steps.append({
        'key': 'network',
        'title': 'Server connection type',
        'subtitle': ('First decision: home connection behind a router or '
                     'root server with its own public IP?'),
        'optional': False,
        'status': 'done' if network_type else 'pending',
        'url': '/setup/#step-network',
    })

    # Step 2: Localization - done only after the user explicitly confirmed the
    # settings in the WebUI (the shipped timezone/keyboard defaults alone do
    # not count as configuration).
    loc_done = bool(inventory_vars.get('localization_configured'))
    steps.append({
        'key': 'localization',
        'title': 'Language, Timezone & Keyboard',
        'subtitle': 'Foundation for correct times and input.',
        'optional': False,
        'status': 'done' if loc_done else 'pending',
        'url': '/settings/localization/?setup=1',
    })

    # Step 3: DNS - done after the user explicitly saved the DNS settings in
    # the WebUI (the runcheck status is not part of the setup state; it only
    # reflects whether the ddns updater currently works).
    dns_done = bool(inventory_vars.get('dns_configured'))
    if network_type == 'airgapped':
        dns_subtitle = ('Enterprise network without internet: enter your '
                        'internal domain and use <strong>self-managed DNS</strong> '
                        '(no public DDNS possible).')
    else:
        dns_subtitle = ('E.g. <code>my-server.dedyn.io</code> \u2014 prerequisite '
                        'for everything else.')
    steps.append({
        'key': 'dns',
        'title': 'Set up a Name (DNS)',
        'subtitle': dns_subtitle,
        'optional': False,
        'status': 'done' if dns_done else 'pending',
        'url': '/settings/dns/?setup=1',
    })

    # Step 4: Internet reachability (port forwarding) - only needed on a home
    # connection; a root server has its own public IP and ports 80/443 are
    # already reachable, an air-gapped intranet needs no public ports at all.
    ports_configured = bool(inventory_vars.get('port_forwarding_configured'))
    ports_optional = network_type in ('root', 'airgapped')
    if ports_optional and network_type == 'airgapped':
        ports_status = 'optional'
        ports_subtitle = ('Not needed \u2014 an intranet server is not reached '
                          'from the internet.')
    elif ports_optional:
        ports_status = 'optional'
        ports_subtitle = ('Not needed \u2014 a root server has its own '
                          'public IP.')
    elif ports_configured:
        ports_status = 'done'
        ports_subtitle = ('Your router sends internet traffic on ports 80/443 '
                          'to your server.')
    else:
        ports_status = 'pending'
        ports_subtitle = ('Your router sends internet traffic on ports 80/443 '
                          'to your server.')
    steps.append({
        'key': 'ports',
        'title': 'Make your server available from the Internet (forward ports)',
        'subtitle': ports_subtitle,
        'optional': ports_optional,
        'status': ports_status,
        'url': '/settings/port-forwarding/?setup=1',
    })

    # Step 5: Users - create standard accounts so the admin does not have to
    # work with the admin user everywhere. Done when at least one non-admin
    # user exists in LDAP.
    if ldap_users is None:
        ldap_users = []
    users_done = any(u.get('uid') != 'admin' for u in ldap_users)
    steps.append({
        'key': 'users',
        'title': 'Create Users',
        'subtitle': ('Create standard user accounts so you don\'t have to '
                     'work as admin everywhere.'),
        'optional': False,
        'status': 'done' if users_done else 'pending',
        'url': '/users/',
    })

    return steps


def is_setup_complete(inventory_vars, ldap_users=None):
    """True when all non-optional steps are done."""
    for step in setup_steps(inventory_vars, ldap_users=ldap_users):
        if not step['optional'] and step['status'] != 'done':
            return False
    return True


def network_type_label(network_type):
    """Human-readable label for the stored network type."""
    return {
        'home': 'Home connection (behind router)',
        'root': 'Root server (own public IP)',
        'airgapped': 'Air gapped / Intranet (no internet access)',
    }.get(network_type, '')
