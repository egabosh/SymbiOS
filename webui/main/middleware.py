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

import subprocess
import os
import socket
import struct
import yaml
from django.shortcuts import redirect
from django.http import HttpResponseNotFound

from .auth_user import SymbiosUser, AnonymousUser
from .constants import LDAP_URI


def _trusted_proxy_addresses():
    # Only the reverse proxy (Traefik) may assert the Authelia forward-auth
    # Remote-User header. Any other source (e.g. a client on the docker network
    # hitting :8080 directly) must not be able to spoof "Remote-User: admin".
    # Traefik is resolved via Docker DNS so the allowlist tracks its (possibly
    # changing) container IP.
    addrs = set()
    for family in (socket.AF_INET, socket.AF_INET6):
        try:
            for info in socket.getaddrinfo('traefik', None, family, 0, socket.SOCK_STREAM):
                addrs.add(info[4][0])
        except Exception:
            pass
    return addrs


# Container port that serves the LAN emergency access (password required,
# never passwordless break-glass). The host-local break-glass publish maps to
# container port 8080 instead, so the two paths are distinguished by the port
# gunicorn accepted the request on (SERVER_PORT), not by a spoofable header.
# Keep in sync with webui/Dockerfile and base-services/symbios-ui.yml.
LAN_EMERGENCY_PORT = '8082'


def _host_source_addresses():
    # Addresses from which the operator may use the passwordless break-glass
    # admin on the host-local listener (container port 8080).
    #  * 127.0.0.1/::1: reached when exec'ing into the container and hitting
    #    its own loopback.
    #  * host.docker.internal: the host as seen from the container.
    #  * the default-route gateway: when the host reaches the published port via
    #    the docker-proxy, the source IP is NAT'd to the bridge gateway address,
    #    so we must treat that gateway as "from the host". This is ONLY trusted
    #    on the break-glass listener (port 8080), never on the LAN emergency
    #    listener (port 8082), so a LAN/container client can never gain
    #    passwordless admin by appearing as the bridge gateway.
    addrs = {'127.0.0.1', '::1'}
    for family in (socket.AF_INET, socket.AF_INET6):
        try:
            for info in socket.getaddrinfo('host.docker.internal', None, family, 0, socket.SOCK_STREAM):
                addrs.add(info[4][0])
        except Exception:
            pass
    try:
        with open('/proc/net/route') as f:
            for line in f.readlines()[1:]:
                parts = line.split()
                if len(parts) >= 4 and parts[1] == '00000000' and parts[2] != '00000000':
                    gw = int(parts[2], 16)
                    addrs.add(socket.inet_ntoa(struct.pack('<I', gw)))
    except Exception:
        pass
    # The IPv6 loopback publish goes through the IPv6 docker-proxy, whose
    # bridge gateway is the socket peer. Without it, "[::1]:8080" would ask
    # for a password even though it is just as host-local as 127.0.0.1:8080.
    zero_v6 = '00000000000000000000000000000000'
    try:
        with open('/proc/net/ipv6_route') as f:
            for line in f:
                parts = line.split()
                if len(parts) >= 5 and parts[0] == zero_v6 and parts[1] == '00' and parts[4] != zero_v6:
                    addrs.add(socket.inet_ntop(socket.AF_INET6, bytes.fromhex(parts[4])))
    except Exception:
        pass
    return addrs


def _base_domain():
    """Configured public base domain, used to detect the portal host."""
    try:
        with open(os.environ.get('CONFIG_PATH', '/config/inventory.yml')) as f:
            config = yaml.safe_load(f) or {}
        return str(config.get('all', {}).get('vars', {}).get('base_domain') or '')
    except Exception:
        return ''


def _admin_password_status():
    """Check the LDAP admin password against the default one.

    Returns:
      'default'     - bind with the default password succeeds
      'changed'     - bind fails with invalid credentials (password was changed)
      'unavailable' - LDAP server not reachable or another LDAP error
    """
    try:
        import yaml
        config_path = os.environ.get('CONFIG_PATH', '/config/inventory.yml')
        with open(config_path) as f:
            config = yaml.safe_load(f) or {}
        base_dn = config.get('all', {}).get('vars', {}).get('ldap_basedn', 'dc=openldap,dc=local')
    except Exception:
        base_dn = 'dc=openldap,dc=local'
    admin_dn = f'uid=admin,ou=users,{base_dn}'
    proc = subprocess.run(
        ['ldapwhoami', '-x', '-H', LDAP_URI, '-D', admin_dn, '-w', 'admin'],
        capture_output=True, text=True, timeout=10,
    )
    if proc.returncode == 0:
        return 'default'
    if proc.returncode == 49:
        return 'changed'
    return 'unavailable'


class SecurityHeadersMiddleware:
    """Emit Cross-Origin-Opener-Policy only on trustworthy origins.

    Browsers ignore COOP (and log a console warning) when the response is
    served over plain HTTP on a non-localhost host. Django's SecurityMiddleware
    sends the header unconditionally, so it is disabled in settings and set
    here only when the request is actually secure (HTTPS via the Traefik proxy,
    i.e. X-Forwarded-Proto: https) or served from localhost, which browsers
    treat as trustworthy even without TLS.
    """

    def __init__(self, get_response):
        self.get_response = get_response

    def __call__(self, request):
        response = self.get_response(request)
        host = request.get_host().split(':')[0]
        if request.is_secure() or host in ('localhost', '127.0.0.1', '::1'):
            response.headers['Cross-Origin-Opener-Policy'] = 'same-origin'
        return response


class AutheliaMiddleware:
    def __init__(self, get_response):
        self.get_response = get_response
        # Resolve proxy/host allowlists once at startup; container IPs are stable
        # for the process lifetime and Docker DNS churn within a boot is rare.
        self._trusted = _trusted_proxy_addresses()
        self._host = _host_source_addresses()

    def __call__(self, request):
        remote_addr = request.META.get('REMOTE_ADDR', '')
        # Gunicorn binds [::] (dual stack), so IPv4 peers such as the
        # docker-proxy bridge gateway arrive as "::ffff:192.168.41.1". Strip
        # the prefix before comparing against the IPv4 host allowlist,
        # otherwise the host-local break-glass silently stops working.
        if remote_addr.startswith('::ffff:'):
            remote_addr = remote_addr[7:]
        user = None

        # Host-local break-glass: 127.0.0.1:8080 is only reachable from the
        # host itself (loopback, or via SSH tunnel to the host). The docker-proxy
        # may mask the source as the bridge gateway, which we also trust as
        # "host", but only on the loopback break-glass listener (port 8080). The
        # LAN emergency listener (port 8082) must always require a password
        # login, even if the source appears as the bridge gateway.
        server_port = str(request.META.get('SERVER_PORT', ''))
        if server_port != LAN_EMERGENCY_PORT and remote_addr in self._host:
            user = SymbiosUser('admin', is_staff=True, is_superuser=True)
        else:
            remote_user = request.META.get('HTTP_REMOTE_USER')
            # Only honor the forward-auth header when it originates from the
            # proxy; drop it otherwise so it cannot be spoofed. Traefik also
            # forwards Authelia's Remote-Groups header, so membership in the
            # infrastructure admin group grants full WebUI access for SSO
            # users; the host-local break-glass above stays admin-only.
            if remote_user and remote_addr in self._trusted:
                remote_groups = request.META.get('HTTP_REMOTE_GROUPS', '')
                groups = [g.strip() for g in remote_groups.split(',') if g.strip()]
                webui_admin = remote_user in ('admin', 'root') or 'ldap-admins' in groups
                user = SymbiosUser(
                    remote_user,
                    is_staff=webui_admin,
                    is_superuser=webui_admin,
                )
                # Keep the groups from the trusted forward-auth response on
                # the user so the portal can filter tiles without re-reading
                # an unvalidated header.
                user.groups = groups
                if remote_user == 'admin' and 'force_password_change' not in request.session:
                    if _admin_password_status() == 'default':
                        request.session['force_password_change'] = True
            elif request.session.get('lan_admin'):
                # LAN break-glass: password-authenticated against LDAP on the
                # login page (no Authelia/Traefik in the path).
                user = SymbiosUser('admin', is_staff=True, is_superuser=True)

        request.user = user if user is not None else AnonymousUser()

        if request.user.is_authenticated and request.session.get('force_password_change'):
            # Paths that must stay reachable while the flag is active.
            bypass = request.path in ('/change-password/', '/exec/start/', '/exec/output/',
                                      '/logout/', '/authelia-logout/', '/login/')
            # A password change submitted through the exec modal runs
            # asynchronously, so it can only be confirmed against LDAP on a
            # later request. Only clear the flag once it is actually confirmed:
            # - on /change-password/: once the password is no longer the
            #   default, clear the flag and leave the forced page
            # - on other bypass paths (e.g. /exec/output/ polling): leave the
            #   flag untouched so the reload after the modal still redirects
            # - on all other pages: force the change unless it was confirmed
            if request.path == '/change-password/':
                if _admin_password_status() == 'changed':
                    request.session['force_password_change'] = False
                    return redirect('/')
            elif not bypass:
                if _admin_password_status() != 'changed':
                    # Password is still the default (or LDAP is unavailable, so
                    # the change cannot be confirmed) - keep forcing the change.
                    return redirect('/change-password/')
                request.session['force_password_change'] = False

        return self.get_response(request)


class SetupRequiredMiddleware:
    _bypass_paths = frozenset((
        '/setup/',
        '/login/',
        '/health/',
        '/health/data/',
        '/settings/dns/',
        '/settings/localization/',
        '/settings/port-forwarding/',
        '/logout/',
        '/authelia-logout/',
        '/change-password/',
        '/exec/start/',
        '/exec/output/',
        '/static/',
        '/favicon.ico',
    ))

    def __init__(self, get_response):
        self.get_response = get_response

    def __call__(self, request):
        path = request.path.rstrip('/') or '/'
        if any(path.startswith(p) or path == p.rstrip('/') for p in self._bypass_paths):
            return self.get_response(request)

        config_path = os.environ.get('CONFIG_PATH', '/config/inventory.yml')
        try:
            with open(config_path) as f:
                cfg = yaml.safe_load(f) or {}
            base_domain = cfg.get('all', {}).get('vars', {}).get('base_domain', '')
        except Exception:
            base_domain = ''

        if not base_domain or base_domain in ('none', '0'):
            return redirect('/setup/')

        return self.get_response(request)


class PortalHostMiddleware:
    """Keep the portal host limited to the read-only launcher page.

    The same Django app answers on the apex (management WebUI) and on
    ``portal.<base_domain>``. Only the root page is meaningful on the portal
    host; everything else must not expose the management UI there. The
    forced-password-change page stays reachable so an admin with the default
    password is not locked out of the portal.
    """

    _allowed_paths = ('/', '/change-password/')

    def __init__(self, get_response):
        self.get_response = get_response
        self._portal_host = 'portal.' + _base_domain()

    def __call__(self, request):
        host = request.get_host().split(':')[0]
        if self._portal_host and host == self._portal_host:
            path = request.path
            if path not in self._allowed_paths and not path.startswith('/static/'):
                return HttpResponseNotFound('Not found')
        return self.get_response(request)
