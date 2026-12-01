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

"""Template context processors for the DB-free WebUI."""

import os

import yaml

from .constants import CONFIG_PATH
from .settings_menu import SETTINGS_MENU

# (mtime, value) cache: inventory.yml is only re-parsed when it changed.
_base_domain_cache = {'mtime': None, 'value': ''}


def _read_base_domain():
    """Read base_domain from inventory.yml ('' when unset or unreadable)."""
    try:
        with open(CONFIG_PATH) as fh:
            cfg = yaml.safe_load(fh) or {}
        return str(cfg.get('all', {}).get('vars', {}).get('base_domain') or '')
    except Exception:
        return ''


def user(request):
    # Expose request.user to templates the same way the removed
    # django.contrib.auth context processor used to.
    return {'user': request.user}


def settings_menu(request):
    # Static menu data for the settings sidebar (see settings_menu.py).
    return {'settings_menu': SETTINGS_MENU}


def base_domain(request):
    # Expose the configured base domain to templates (browser tab title);
    # a changed inventory.yml is picked up without a container restart.
    global _base_domain_cache
    try:
        mtime = os.stat(CONFIG_PATH).st_mtime
    except OSError:
        mtime = None
    if mtime != _base_domain_cache['mtime']:
        _base_domain_cache = {'mtime': mtime, 'value': _read_base_domain()}
    return {'base_domain': _base_domain_cache['value']}
