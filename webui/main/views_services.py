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

from django.shortcuts import render, Http404, redirect
from django.http import JsonResponse, HttpResponse
import threading
import uuid
import os
import re
import json
import time
import yaml
import shlex

from django.contrib import messages as flash_messages
from .decorators import login_required
from .playbook_catalog import get_catalog, get_playbook, docs_target_type
from .plugin_catalog import has_plugin
from .service_instances import (
    get_config_meta,
    get_service_name,
    load_instances,
)
from .utils.ssh_exec import (
    stream_log,
    stop_log,
    run_command,
    run_service_status,
    build_action_command,
    build_log_command,
)
from .utils.jobs import create_job, _JOBS, _JOBS_LOCK, _JOB_ID_RE

# A live log stream whose browser has not polled for this long is orphaned
# (page closed, tab crashed, network gone): the frontend stop call never
# arrives and the host-side "docker logs -f" would run until the worker is
# recycled. services_log_start reaps such streams. The browser polls every
# 300 ms while a page is open, so this is a very safe margin; a background
# tab throttled by the browser to once per minute still stays under it, and
# a stream reaped by mistake restarts via the re-attach path on the next
# poll. Only log-stream jobs are reaped: they carry a 'channel' key, while
# detached action jobs (playbook runs, disk migrations) never do.
_LOG_STREAM_POLL_TIMEOUT = 60


def _reap_orphan_log_streams():
    """Stop and forget log streams nobody polls anymore.

    Called from services_log_start before a new stream is created. Detached
    action jobs are skipped structurally (no 'channel' key), so a long
    migration or playbook run is never touched.
    """
    now = time.time()
    orphans = []
    with _JOBS_LOCK:
        for job_id, job in _JOBS.items():
            if 'channel' not in job:
                continue
            if now - job.get('last_poll', 0) < _LOG_STREAM_POLL_TIMEOUT:
                continue
            orphans.append((job_id, job))
    for job_id, job in orphans:
        stop_log(job)
        with _JOBS_LOCK:
            _JOBS.pop(job_id, None)


def _get_base_domain():
    """Read base_domain from inventory.yml."""
    config_path = os.environ.get('CONFIG_PATH', '/config/inventory.yml')
    try:
        with open(config_path) as fh:
            cfg = yaml.safe_load(fh) or {}
        return cfg.get('all', {}).get('vars', {}).get('base_domain', '')
    except Exception:
        return ''


def _network_access_context(item, playbook):
    """Build the per-service Traefik network access selector, if supported.

    Only user-service playbooks declaring one of the access vars in
    docs.uses_vars can deploy an override. Base services (Traefik, WebUI)
    are configured on Settings -> Access, not by a service-name override.
    """
    if not playbook.startswith('services/'):
        return None
    uses_vars = (item.get('docs') or {}).get('uses_vars') or []
    if not any(v in ('traefik_default_access', 'traefik_service_access')
               for v in uses_vars):
        return None
    config_path = os.environ.get('CONFIG_PATH', '/config/inventory.yml')
    try:
        with open(config_path) as fh:
            cfg = yaml.safe_load(fh) or {}
        vars_ = cfg.get('all', {}).get('vars', {}) or {}
    except Exception:
        vars_ = {}
    stored_default = vars_.get('traefik_default_access')
    default = stored_default if stored_default in ('internal', 'internet') else 'internet'
    overrides = vars_.get('traefik_service_access')
    service = get_service_name(playbook)
    override = overrides.get(service) if isinstance(overrides, dict) else None
    if override in ('internal', 'internet'):
        mode, source = override, 'override'
    else:
        mode, source = default, 'default'
    return {'service': service, 'mode': mode, 'source': source,
            'default': default}


def _get_inventory_vars():
    """Read scalar vars from inventory.yml (all.vars).

    Only plain scalars (str/int/float/bool) are returned, so structured
    values can never leak into rendered docs texts.
    """
    config_path = os.environ.get('CONFIG_PATH', '/config/inventory.yml')
    try:
        with open(config_path) as fh:
            cfg = yaml.safe_load(fh) or {}
        vars_ = cfg.get('all', {}).get('vars', {}) or {}
        return {k: v for k, v in vars_.items()
                if isinstance(v, (str, int, float, bool))}
    except Exception:
        return {}


def _render_placeholders(raw_text):
    """Resolve inventory placeholders in a docs text.

    Replaces Jinja-like ``{{ var }}`` (with or without inner spaces) as
    well as the legacy ``<var>`` and ``<your var>`` spellings with the
    matching scalar value from inventory.yml. Unknown placeholders are
    left untouched.
    """
    if not raw_text:
        return ''
    text = str(raw_text)
    for key, value in _get_inventory_vars().items():
        rendered = str(value)
        text = text.replace('{{ %s }}' % key, rendered)
        text = text.replace('{{%s}}' % key, rendered)
        text = text.replace('<%s>' % key, rendered)
        text = text.replace('<your %s>' % key, rendered)
    return text


def _render_service_url(raw_url):
    """Resolve Jinja-like variables in a service URL (e.g. {{ base_domain }})."""
    return _render_placeholders(raw_url)


# Built-in base-services can be managed but never uninstalled from the WebUI.
PROTECTED_GROUPS = {'base-services'}

# Sidebar group display order: user-playbooks on top, then services, then
# external-services; base-services collapsed at the very bottom.
_GROUP_ORDER = ('user-playbooks', 'services', 'external-services', 'base-services')


def _order_catalog(catalog):
    """Return catalog items sorted by _GROUP_ORDER for sidebar display."""
    order = {g: i for i, g in enumerate(_GROUP_ORDER)}
    return sorted(catalog, key=lambda x: order.get(x.get('group'), 99))


EXTERNAL_INSTALLED_FILE = '/config/external-systems/installed-playbooks.yml'


def _get_external_installed():
    """Return {playbook_path: [{target, ts}]} from the external state file.

    symbios-run-remote-playbook.sh records every successful remote run as
    "external-services/<pb> @ <target>: <timestamp>" in
    external-systems/installed-playbooks.yml. This keeps the target side of
    that key so pages can show where a playbook is installed.
    """
    result = {}
    try:
        with open(EXTERNAL_INSTALLED_FILE) as fh:
            data = yaml.safe_load(fh) or {}
    except (FileNotFoundError, PermissionError, yaml.YAMLError):
        return result
    if not isinstance(data, dict):
        return result
    for key, ts in data.items():
        path, sep, target = str(key).partition(' @ ')
        if not path or not sep or not target:
            continue
        result.setdefault(path, []).append(
            {'target': target, 'ts': str(ts or '')})
    for entries in result.values():
        entries.sort(key=lambda e: e['target'])
    return result


def _get_installed_playbooks():
    """Return installed playbook paths from local and remote state files.

    Local services register in installed-playbooks.yml. External playbooks are
    registered per target in external-systems/installed-playbooks.yml with a
    key like "external-services/openwrt_master.yml @ openwrt-vm"; the target
    suffix is stripped here so the sidebar can match the catalog entry.
    """
    installed = set()
    for state_file in ('/config/installed-playbooks.yml',
                       '/config/external-systems/installed-playbooks.yml'):
        try:
            with open(state_file) as fh:
                for line in fh:
                    line = line.strip()
                    if not line or line.startswith('#'):
                        continue
                    path = line.split(':', 1)[0].strip()
                    path = path.split(' @ ', 1)[0].strip()
                    if path:
                        installed.add(path)
        except (FileNotFoundError, PermissionError):
            pass
    return installed


def _get_healthcheck_status():
    """Read runchecks results JSON and return a dict of check_name -> status.

    Status values: 'ok', 'error', 'unknown' (if no data yet).
    """
    results_file = '/log/runchecks-results.json'
    status = {}
    try:
        import json
        with open(results_file) as fh:
            data = json.load(fh)
        for check in data.get('checks', []):
            status[check['name']] = check.get('status', 'unknown')
    except (FileNotFoundError, PermissionError, json.JSONDecodeError, KeyError):
        pass
    return status


def _sidebar_context(catalog):
    """Build context data for the sidebar: installed set and healthcheck status.

    A playbook is considered installed when it is registered either in the
    local installed-playbooks.yml state file or in the per-target external
    systems state file after a successful remote run.
    """
    installed = _get_installed_playbooks()
    ordered = _order_catalog(catalog)
    # The sidebar lists installed services only; everything else is reachable
    # via the collapsible "Add Service" section at the top. Base services are
    # shown as a collapsible group at the bottom but never in the Add list.
    sidebar_installed = [i for i in ordered
                         if i.get('playbook', '') in installed]
    sidebar_available = [i for i in ordered
                         if i.get('group') != 'base-services'
                         and i.get('playbook', '') not in installed]
    return {
        'installed_playbooks': installed,
        'healthcheck_status': _get_healthcheck_status(),
        'sidebar_installed': sidebar_installed,
        'sidebar_available': sidebar_available,
    }

# Visual class per action name when rendered as a button. Arbitrary action
# names (e.g. "pommes") fall back to a neutral outline style.
_ACTION_CLS = {
    'install': 'btn-outline-success',
    'reinstall': 'btn-outline-success',
    'start': 'btn-outline-success',
    'stop': 'btn-outline-danger',
    'restart': 'btn-outline-info',
    'reload': 'btn-outline-info',
    'uninstall-full': 'btn-outline-danger',
    'uninstall-program': 'btn-outline-dark',
    'uninstall-reset': 'btn-outline-danger',
}

# The three uninstall action names - used for protection checks and state cleanup.
_UNINSTALL_ACTIONS = {'uninstall-full', 'uninstall-program', 'uninstall-reset'}


def _action_button(name):
    label = name.replace('_', ' ')
    return {
        'name': name,
        'label': label[0].upper() + label[1:] if label else label,
        'cls': _ACTION_CLS.get(name, 'btn-outline-secondary'),
    }

# Visual metadata per normalized state, used to render clear status badges.
STATE_META = {
    'running': ('Running', 'bg-success'),
    'stopped': ('Stopped', 'bg-danger'),
    'not-installed': ('Not installed', 'bg-secondary'),
    'inactive': ('Inactive', 'bg-secondary'),
    'error': ('Error', 'bg-warning text-dark'),
}




def _state_badge(state):
    label, cls = STATE_META.get(state, STATE_META['stopped'])
    return {'state': state, 'label': label, 'cls': cls}


def _aggregate_state(states):
    """Overall playbook state from its per-service states."""
    if not states:
        return 'inactive'
    if all(s == 'not-installed' for s in states):
        return 'inactive'
    if any(s == 'running' for s in states):
        return 'running'
    return 'stopped'


def _build_access_context(item):
    """Build access group context from a playbook's docs.access config.

    Returns a dict with 'groups' (list of group dicts for the template) and
    'users' (all LDAP users for the add-user dropdown).  Each group dict has
    'name', 'role' ('admin' or 'user'), and 'members' (list of user dicts).
    """
    from .views import _get_ldap_users
    access = (item.get('docs') or {}).get('access') or {}
    if not access:
        return {'groups': [], 'users': []}
    all_users = _get_ldap_users()
    # Build a uid->user lookup for quick member resolution.
    user_by_uid = {u['uid']: u for u in all_users}
    groups = []
    for role, key in [('admin', 'admin_group'), ('user', 'user_group')]:
        group_name = access.get(key)
        if not group_name:
            continue
        members = [user_by_uid[uid] for uid in user_by_uid
                   if group_name in (user_by_uid[uid].get('groups') or [])]
        # Users not yet in this group (available for the add dropdown).
        available = [u for u in all_users if group_name not in (u.get('groups') or [])]
        groups.append({
            'name': group_name,
            'role': role,
            'role_label': 'Admin' if role == 'admin' else 'User',
            'members': sorted(members, key=lambda u: u['uid']),
            'available': sorted(available, key=lambda u: u['uid']),
        })
    return {'groups': groups, 'users': all_users}


REAPPLY_STATUS_FILE = '/log/reapply-status.json'


def _reapply_age(seconds):
    """Format an age in seconds for the reapply status banner."""
    if seconds < 60:
        return f'{seconds}s'
    if seconds < 3600:
        return f'{seconds // 60} min'
    return f'{seconds // 3600} h'


def _reapply_status():
    """Read the reapply status the host writes to the log dir.

    Returns None when there is nothing to show. The writer updates the file
    per playbook, so a running marker older than an hour means the process is
    gone. The marker lives on /run on the host and is simply absent after a
    reboot; a short-lived 'done' marker is shown as the last result.
    """
    try:
        with open(REAPPLY_STATUS_FILE) as fh:
            data = json.load(fh)
        updated = int(data.get('updated_at') or 0)
        age = max(0, int(time.time()) - updated)
    except (OSError, ValueError, TypeError):
        return None
    state = data.get('state') or ''
    if state == 'running':
        return {
            'state': 'running' if age <= 3600 else 'stalled',
            'progress': data.get('progress') or '',
            'playbook': data.get('playbook') or '',
            'age': _reapply_age(age),
        }
    if state == 'done' and age <= 900:
        return {
            'state': 'done',
            'rc': data.get('rc'),
            'age': _reapply_age(age),
        }
    return None


@login_required
def services(request):
    catalog = get_catalog()
    # Load the services documentation markdown
    docs_md = ''
    docs_path = os.path.join(os.path.dirname(__file__), 'docs', 'services.md')
    try:
        with open(docs_path) as fh:
            docs_md = fh.read()
    except FileNotFoundError:
        pass
    ordered = _order_catalog(catalog)
    return render(request, 'main/services.html', {
        'catalog': ordered,
        'docs_md': docs_md,
        'reapply_status': _reapply_status(),
        **_sidebar_context(catalog),
    })


@login_required
def services_manage(request):
    # Reuse the unified catalog view; the manage page lists deployable
    # service playbooks (those under services/), each linking to its detail.
    catalog = [i for i in get_catalog() if i['group'] == 'services']
    all_catalog = get_catalog()
    response = render(request, 'main/services.html', {
        'catalog': catalog,
        **_sidebar_context(all_catalog),
    })
    response['Cache-Control'] = 'no-store, no-cache, must-revalidate, max-age=0'
    return response


@login_required
def services_detail(request, playbook):
    item = get_playbook(playbook)
    if item is None:
        raise Http404("Service not found")
    # Build the action buttons dynamically from the playbook's docs.actions.
    # Base-services are protected: uninstall actions are never exposed.
    # Old-style docs.actions.uninstall is ignored (replaced by docs.uninstall).
    actions = item['docs'].get('actions') or {}
    action_list = []
    for name in actions:
        action_list.append(_action_button(name))
    # Build the 3 uninstall buttons from docs.uninstall (if present and not protected).
    uninstall_buttons = []
    has_uninstall_meta = bool((item.get('docs') or {}).get('uninstall'))
    if has_uninstall_meta and item.get('group') not in PROTECTED_GROUPS:
        uninstall_buttons = [
            {'name': 'uninstall-full', 'label': 'Uninstall',
             'cls': _ACTION_CLS['uninstall-full'],
             'confirm': 'WARNING: The service will be stopped, its container '
                        'images removed and the ENTIRE directory including '
                        'ALL data (program + user data) will be permanently '
                        'deleted! Are you REALLY sure?'},
            {'name': 'uninstall-program', 'label': 'Uninstall (keep data)',
             'cls': _ACTION_CLS['uninstall-program'],
             'confirm': 'The service will be stopped and its container '
                        'images plus routing/monitoring components removed. '
                        'The service directory with ALL data (including the '
                        'compose file) is kept for a later reinstall. '
                        'Continue?'},
            {'name': 'uninstall-reset', 'label': 'Delete Userdata',
             'cls': _ACTION_CLS['uninstall-reset'],
             'confirm': 'WARNING: The service will be stopped and the ENTIRE '
                        'service directory including ALL data will be '
                        'deleted! Afterwards the playbook re-provisions the '
                        'service from scratch (this can take several '
                        'minutes). Are you REALLY sure?'},
        ]
    logs = (item.get('docs') or {}).get('service_control', {}).get('logs', []) or []
    log_units = [{'name': l.get('name'), 'type': l.get('type', 'log')} for l in logs]
    service_url = _render_service_url((item.get('docs') or {}).get('url'))
    # Render inventory placeholders (e.g. {{ base_domain }}) in the docs
    # description. Computed here (not mutated into the cached catalog item).
    service_description = _render_placeholders(
        (item.get('docs') or {}).get('description'))
    all_catalog = get_catalog()
    # Build access groups context from the playbook's docs.access config.
    access_ctx = _build_access_context(item)
    network_access = _network_access_context(item, playbook)
    # External systems: show compatible systems for this playbook's type (remote if in external-services)
    is_external = playbook.startswith('external-services/')
    playbook_target_type = docs_target_type(item.get('docs'))
    if is_external and not playbook_target_type:
        # No explicit type in the docs block: derive a hint from the file name
        # prefix (e.g. openwrt_*.yml -> OpenWrt) so the block still renders.
        prefix = playbook.replace('external-services/', '').split('_')[0]
        playbook_target_type = 'OpenWrt' if prefix.lower() == 'openwrt' else prefix.capitalize()
    from .views_settings_external_systems import _load_systems, EXTERNAL_STATES_DIR
    all_systems = _load_systems()
    compatible_systems = [s for s in all_systems if s.get('type') == playbook_target_type] if playbook_target_type else []
    # Load states for dependency checks
    target_states = {}
    try:
        for s in compatible_systems:
            try:
                import json
                with open(os.path.join(EXTERNAL_STATES_DIR, f"{s['id']}.json")) as fh:
                    target_states[s['id']] = json.load(fh)
            except Exception:
                target_states[s['id']] = {'managed': []}
    except Exception:
        target_states = {}
    # "Installed on" list: which external systems ran this playbook and when
    # (target side of the keys in external-systems/installed-playbooks.yml).
    installed_on = []
    if is_external:
        _system_names = {s.get('id'): s.get('name') or s.get('id')
                         for s in all_systems}
        for _e in _get_external_installed().get(playbook, []):
            installed_on.append({
                'target': _e['target'],
                'name': _system_names.get(_e['target'], _e['target']),
                'ts': _e['ts'],
            })
    # Check if this service has a feature plugin (Features tab).
    svc_name = playbook.replace('.yml', '').split('/')[-1]
    has_feature_plugin = has_plugin(svc_name)
    # Generic per-service instances config (docs.config block in the playbook).
    config_meta = get_config_meta(item)
    config_rows = load_instances(config_meta) if config_meta else []
    # Generic remote inventory (docs.inventory block): command, columns and row
    # actions are declared by the playbook - the WebUI only renders them.
    inventory_meta = (item.get('docs') or {}).get('inventory') if is_external else None
    if not isinstance(inventory_meta, dict):
        inventory_meta = None
    feature_groups = []
    feature_manifest_name = svc_name
    if has_feature_plugin:
        from .plugin_catalog import get_plugin as _get_plugin, load_plugin_state
        _plugin = _get_plugin(svc_name)
        if _plugin:
            feature_manifest_name = _plugin["manifest"].get("name", svc_name)
            _features = _plugin["manifest"].get("features", [])
            _groups = _plugin["manifest"].get("groups", [])
            _state = load_plugin_state(svc_name)
            _grouped = {}
            for _g in _groups:
                _grouped[_g["id"]] = {"name": _g["name"], "icon": _g.get("icon", "puzzle"), "features": []}
            _grouped["_ungrouped"] = {"name": "Weitere", "icon": "puzzle", "features": []}
            for _f in _features:
                _fid = _f["id"]
                _fs = _state.get(_fid, {})
                _feat_data = {
                    "id": _fid,
                    "name": _f.get("name", _fid),
                    "icon": _f.get("icon", "puzzle"),
                    "description": _f.get("description", ""),
                    "enabled": _fs.get("enabled", False),
                    "status": _fs.get("status"),
                    "error": _fs.get("error"),
                    "last_applied": _fs.get("last_applied"),
                    "params": _f.get("params", []),
                    "values": _fs.get("params", {}),
                    "has_params": bool(_f.get("params")),
                    "playbook_source": "",
                }
                # Load playbook source for the modal.
                _pb = _f.get("playbook")
                if _pb:
                    try:
                        with open(os.path.join(_plugin["plugin_dir"], "features", _pb)) as _fh:
                            _feat_data["playbook_source"] = _fh.read()
                    except (OSError, IOError):
                        pass
                _gid = _f.get("group", "_ungrouped")
                if _gid not in _grouped:
                    _grouped[_gid] = {"name": _gid, "icon": "puzzle", "features": []}
                _grouped[_gid]["features"].append(_feat_data)
            feature_groups = [g for g in _grouped.values() if g["features"]]
    response = render(request, 'main/services_detail.html', {
        'item': item,
        'action_list': action_list,
        'uninstall_buttons': uninstall_buttons,
        'log_units': log_units,
        'service_url': service_url,
        'service_description': service_description,
        'access_groups': access_ctx['groups'],
        'all_ldap_users': access_ctx['users'],
        'network_access': network_access,
        'compatible_systems': compatible_systems,
        'playbook_target_type': playbook_target_type,
        'is_external': is_external,
        'has_feature_plugin': has_feature_plugin,
        'feature_service': svc_name,
        'feature_manifest_name': feature_manifest_name,
        'feature_groups': feature_groups,
        'has_config': bool(config_meta),
        'config_meta': config_meta,
        'config_rows': config_rows,
        'config_service': svc_name,
        'inventory_meta': inventory_meta,
        'target_states': target_states,
        'installed_on': installed_on,
        **_sidebar_context(all_catalog),
    })
    # Never cache: the inline JS/logic changes frequently during development
    # and a stale cached copy would hide UI fixes.
    response['Cache-Control'] = 'no-store, no-cache, must-revalidate, max-age=0'
    return response


@login_required
def services_action(request, playbook):
    """Start an action as a background job and return a job id.

    The special action ``__playbook__`` runs the service's Ansible playbook
    (idempotent install/reinstall). The three ``uninstall-*`` actions run
    ``symbios-uninstall.sh`` which reads the ``# docs:`` metadata via yq.
    Any other action name is resolved locally from the playbook's docs.actions
    into the concrete host command, which is then executed via the SSH gateway.
    The browser polls /output/?job=<id> to display progress.
    """
    if request.method != 'POST':
        return JsonResponse({'error': 'Invalid action'}, status=400)
    action = request.POST.get('action')
    system_id = (request.POST.get('system_id') or '').strip()
    item = get_playbook(playbook)
    if item is None:
        return JsonResponse({'error': 'Playbook not found'}, status=404)
    # External services must never execute on the local SymbiOS host.
    if item.get('group') == 'external-services' and action in ({'__playbook__'} | _UNINSTALL_ACTIONS):
        return JsonResponse(
            {'error': 'External services run on the selected target system, not on the local SymbiOS host. Use "Run on External System".'},
            status=400,
        )
    # (Re)Install always runs the Ansible playbook; it is allowed for every
    # service.
    if action != '__playbook__':
        # The three uninstall modes are always allowed if docs.uninstall exists
        # (except for protected base-services, checked below).
        if action not in _UNINSTALL_ACTIONS:
            actions = item['docs'].get('actions') or {}
            if action not in actions:
                return JsonResponse({'error': 'Unknown action: ' + str(action)}, status=400)
        # Built-in base-services are protected: uninstall is never allowed.
        if action in _UNINSTALL_ACTIONS and item.get('group') in PROTECTED_GROUPS:
            return JsonResponse(
                {'error': 'Uninstall is not allowed for built-in base-services.'},
                status=403,
            )
        # Ensure the playbook has docs.uninstall metadata for uninstall actions.
        if action in _UNINSTALL_ACTIONS and not (item.get('docs') or {}).get('uninstall'):
            return JsonResponse(
                {'error': 'No uninstall metadata defined for this service.'},
                status=400,
            )
    # For external services, run custom actions on the selected remote system
    # (the docs.actions command executes there, not on the local SymbiOS host).
    if (
        item.get('group') == 'external-services'
        and action != '__playbook__'
        and action not in _UNINSTALL_ACTIONS
    ):
        if not system_id:
            return JsonResponse({'error': 'Select a target system first (Run on External System).'}, status=400)
        cmd = 'symbios-run-remote-action.sh {} {} {}'.format(
            shlex.quote(system_id), shlex.quote(playbook), shlex.quote(action))
    else:
        cmd = build_action_command(playbook, action)
    display_cmd = cmd
    # Jobs run detached on the host (symbios-run-detached.sh): a WebUI restart
    # or SSH drop cannot abort a running playbook/action. The playbook run is
    # long-running, so the browser polls the job log via /output/?job=<id>.
    job_id = create_job(cmd, timeout=1800)
    threading.Thread(
        target=_run_service_job, args=(job_id, playbook, action), daemon=True
    ).start()
    return JsonResponse({'job': job_id, 'action': action, 'command': display_cmd})


@login_required
def services_action_remote(request, playbook):
    """Run an external-services playbook on a selected external system.

    Parameter values travel as JSON on stdin (see symbios-run-remote-playbook.sh)
    because they may contain secrets - the command line and the audit log only
    ever see the target and the playbook name.
    """
    if request.method != 'POST':
        return JsonResponse({'error': 'Invalid action'}, status=400)
    system_id = request.POST.get('system_id', '').strip()
    if not system_id:
        return JsonResponse({'error': 'No system selected'}, status=400)
    item = get_playbook(playbook)
    if item is None:
        return JsonResponse({'error': 'Playbook not found'}, status=404)
    playbook_name = playbook.split('/')[-1]
    params_json = request.POST.get('params') or '{}'
    try:
        params = json.loads(params_json)
    except ValueError:
        return JsonResponse({'error': 'Invalid parameters'}, status=400)
    if not isinstance(params, dict):
        return JsonResponse({'error': 'Invalid parameters'}, status=400)
    cmd = ('symbios-run-remote-playbook.sh %s %s --vars-stdin'
           % (shlex.quote(system_id), shlex.quote(playbook_name)))
    job_id = create_job(cmd, timeout=1800, stdin_data=json.dumps(params))
    threading.Thread(
        target=_run_service_job, args=(job_id, playbook, '__remote__'), daemon=True
    ).start()
    return JsonResponse({'job': job_id, 'action': '__remote__', 'command': cmd})


@login_required
def services_external_params(request, playbook):
    """Read or save stored variables for a (target, playbook) pair.

    GET returns the merged host_vars + playbook_vars for the selected target.
    POST saves the submitted values as playbook_vars (host vars are managed on
    the External Systems page). Password fields are not submitted, so secrets
    are never written to the config tree.
    """
    if not playbook.startswith('external-services/'):
        return JsonResponse({'error': 'Not an external playbook'}, status=400)
    item = get_playbook(playbook)
    if item is None:
        return JsonResponse({'error': 'Playbook not found'}, status=404)
    system_id = (request.POST.get('system_id') or request.GET.get('system_id') or '').strip()
    if not system_id:
        return JsonResponse({'error': 'No system selected'}, status=400)
    if not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_.-]*', system_id):
        return JsonResponse({'error': 'Invalid system id'}, status=400)
    playbook_name = playbook.split('/')[-1]
    if request.method == 'GET':
        ok, stdout, stderr = run_command(
            'symbios-external-params.sh get %s %s'
            % (shlex.quote(system_id), shlex.quote(playbook_name)), timeout=15)
        if not ok:
            return JsonResponse({'error': stderr or 'Read failed'}, status=500)
        values = json.loads(stdout)
        # Saved host vars may use namespaced keys (for example lan_ip) because
        # per-record playbooks also use generic names such as ip. Map them onto
        # the form field names declared in docs.params; an explicit stored
        # value always wins over its alias.
        for param in (item.get('docs') or {}).get('params') or []:
            f_alias = param.get('alias')
            f_name = param.get('name')
            if f_alias and f_name and f_name not in values and f_alias in values:
                values[f_name] = values[f_alias]
        # Convenience prefill for the master bundle: when SMTP is selected and
        # SymbiOS mail is configured, supply the local SMTP password so the form
        # is ready to run. The password is read on demand (never stored in
        # host_vars/playbook_vars) and only returned to the authenticated admin.
        if playbook_name == 'openwrt_master.yml':
            services_sel = str(values.get('services', ''))
            selected = [s.strip() for s in services_sel.split(',') if s.strip()]
            if 'smtp' in selected and not values.get('password'):
                ok_pw, out_pw, _err_pw = run_command(
                    'symbios-inventory.py get smtp_password --json 2>/dev/null || true',
                    timeout=10)
                if ok_pw:
                    try:
                        pw_val = json.loads(out_pw.strip() or '""')
                    except ValueError:
                        pw_val = ''
                    if isinstance(pw_val, str) and pw_val:
                        values['password'] = pw_val
        return JsonResponse({'vars': values})
    if request.method != 'POST':
        return JsonResponse({'error': 'POST required'}, status=400)
    try:
        values = json.loads(request.POST.get('params', '{}'))
    except ValueError:
        return JsonResponse({'error': 'Invalid parameters'}, status=400)
    if not isinstance(values, dict):
        return JsonResponse({'error': 'Invalid parameters'}, status=400)
    # Never persist secrets: drop password-typed fields before saving.
    secret_names = {p.get('name') for p in (item.get('docs') or {}).get('params') or []
                    if p.get('type') == 'password' and p.get('name')}
    save_values = {k: v for k, v in values.items() if k not in secret_names}
    ok, stdout, stderr = run_command(
        'symbios-external-params.sh set %s %s --json-stdin'
        % (shlex.quote(system_id), shlex.quote(playbook_name)),
        timeout=30, stdin_data=json.dumps(save_values))
    if not ok:
        return JsonResponse({'error': (stderr or stdout or 'Save failed').strip()}, status=400)
    return JsonResponse({'ok': True, 'message': 'Parameters saved for %s.' % system_id})


@login_required
def services_inventory_remote(request, playbook):
    """List the resources an external playbook manages on a target.

    The listing command, the columns and the row actions all come from the
    playbook's docs.inventory block. This view only runs the generic helper
    script and hands its JSON back to the page, so it holds no knowledge
    about the target's operating system.
    """
    if not playbook.startswith('external-services/'):
        return JsonResponse({'ok': False, 'error': 'Not an external playbook'}, status=400)
    item = get_playbook(playbook)
    if item is None:
        return JsonResponse({'ok': False, 'error': 'Playbook not found'}, status=404)
    inventory = (item.get('docs') or {}).get('inventory') or {}
    if not inventory:
        return JsonResponse({'ok': False, 'error': 'No inventory declared'}, status=400)
    system_id = (request.POST.get('system_id') or request.GET.get('system_id') or '').strip()
    if not system_id:
        return JsonResponse({'ok': False, 'error': 'No system selected'}, status=400)
    cmd = 'symbios-remote-inventory.sh list %s %s' % (
        shlex.quote(system_id), shlex.quote(playbook.split('/')[-1]))
    ok, stdout, stderr = run_command(cmd, timeout=120)
    try:
        data = json.loads(stdout)
    except ValueError:
        data = {'ok': False, 'error': (stderr or stdout or 'Invalid answer').strip()[:500]}
    if ok and not isinstance(data, dict):
        data = {'ok': False, 'error': 'Invalid answer'}
    if not ok and data.get('ok'):
        data = {'ok': False, 'error': (stderr or 'Listing failed').strip()[:500]}
    return JsonResponse(data)


@login_required
def services_inventory_action(request, playbook):
    """Run one row action of docs.inventory as a background job.

    The row (column key -> value) travels as JSON on stdin: an action can map
    a password column onto a playbook variable, so values must not show up in
    the process list or in the exec audit log.
    """
    if request.method != 'POST':
        return JsonResponse({'error': 'Invalid action'}, status=400)
    if not playbook.startswith('external-services/'):
        return JsonResponse({'error': 'Not an external playbook'}, status=400)
    item = get_playbook(playbook)
    if item is None:
        return JsonResponse({'error': 'Playbook not found'}, status=404)
    actions = ((item.get('docs') or {}).get('inventory') or {}).get('actions') or []
    action = (request.POST.get('action') or '').strip()
    if not any(a.get('name') == action for a in actions):
        return JsonResponse({'error': 'Unknown action: ' + action}, status=400)
    system_id = (request.POST.get('system_id') or '').strip()
    if not system_id:
        return JsonResponse({'error': 'No system selected'}, status=400)
    try:
        row = json.loads(request.POST.get('row') or '{}')
    except ValueError:
        return JsonResponse({'error': 'Invalid row data'}, status=400)
    if not isinstance(row, dict):
        return JsonResponse({'error': 'Invalid row data'}, status=400)
    cmd = 'symbios-remote-inventory.sh action %s %s %s' % (
        shlex.quote(system_id), shlex.quote(playbook.split('/')[-1]),
        shlex.quote(action))
    job_id = create_job(cmd, timeout=1800, stdin_data=json.dumps(row))
    threading.Thread(
        target=_run_service_job, args=(job_id, playbook, '__inventory__'), daemon=True
    ).start()
    return JsonResponse({'job': job_id, 'action': action, 'command': cmd})


def _inventory_action_values(action, row):
    """Map one row onto the action's declared values (vars + extra)."""
    values = {}
    for var, column in (action.get('vars') or {}).items():
        values[str(var)] = str(row.get(str(column), ''))
    for var, value in (action.get('extra') or {}).items():
        values[str(var)] = value
    return values


def _inventory_download_filename(download, values, fallback):
    """Resolve docs download.filename for one row, kept header safe.

    Only the file name survives: a row value must never reach a path or a
    header unfiltered, so everything outside ``[A-Za-z0-9._-]`` is replaced.
    """
    name = str(download.get('filename') or fallback or 'download')
    for var, value in values.items():
        name = name.replace('{{ %s }}' % var, value).replace('{{%s}}' % var, value)
    name = os.path.basename(name.replace('\\', '/').strip())
    name = re.sub(r'[^A-Za-z0-9._-]+', '_', name).lstrip('.')
    return name or 'download'


@login_required
def services_inventory_download(request, playbook):
    """Fetch the file a docs.inventory row action declares (download block).

    Like the action view the row travels in the POST body - values may be
    secrets - and the command itself comes from the playbook, so this view
    holds no knowledge about the target or the resource.
    """
    if request.method != 'POST':
        return JsonResponse({'error': 'Invalid action'}, status=400)
    if not playbook.startswith('external-services/'):
        return JsonResponse({'error': 'Not an external playbook'}, status=400)
    item = get_playbook(playbook)
    if item is None:
        return JsonResponse({'error': 'Playbook not found'}, status=404)
    actions = ((item.get('docs') or {}).get('inventory') or {}).get('actions') or []
    action_name = (request.POST.get('action') or '').strip()
    action = next((a for a in actions if a.get('name') == action_name), None)
    if action is None:
        return JsonResponse({'error': 'Unknown action: ' + action_name}, status=400)
    download = action.get('download')
    if not isinstance(download, dict):
        return JsonResponse({'error': 'Action declares no download'}, status=400)
    system_id = (request.POST.get('system_id') or '').strip()
    if not system_id:
        return JsonResponse({'error': 'No system selected'}, status=400)
    try:
        row = json.loads(request.POST.get('row') or '{}')
    except ValueError:
        return JsonResponse({'error': 'Invalid row data'}, status=400)
    if not isinstance(row, dict):
        return JsonResponse({'error': 'Invalid row data'}, status=400)
    cmd = 'symbios-remote-inventory.sh download %s %s %s' % (
        shlex.quote(system_id), shlex.quote(playbook.split('/')[-1]),
        shlex.quote(action_name))
    ok, stdout, stderr = run_command(cmd, timeout=120, stdin_data=json.dumps(row))
    if not ok:
        return HttpResponse((stderr or stdout or 'Download failed').strip()[:2000],
                            status=502, content_type='text/plain')
    if download.get('qr'):
        # The target only sends the config. Rendering happens on the SymbiOS
        # host so routers need no extra package and keep their flash usage.
        ok, qr_stdout, qr_stderr = run_command(
            'symbios-text-qr.sh', timeout=30, stdin_data=stdout)
        if not ok:
            return HttpResponse(
                (qr_stderr or qr_stdout or 'QR generation failed').strip()[:2000],
                status=502, content_type='text/plain')
        stdout = qr_stdout
    values = _inventory_action_values(action, row)
    response = HttpResponse(
        stdout, content_type=download.get('mime') or 'text/plain; charset=utf-8')
    # Inline output is opened in a browser tab, so a QR code can be scanned.
    disposition = 'inline' if download.get('display') == 'inline' else 'attachment'
    response['Content-Disposition'] = '%s; filename="%s"' % (
        disposition, _inventory_download_filename(download, values, action_name))
    response['Cache-Control'] = 'no-store'
    return response


def _run_service_job(job_id, playbook=None, action=None):
    """Wait for a detached service job and update state when it finished."""
    from .utils.jobs import get_job_output
    while True:
        result = get_job_output(job_id)
        if result is None:
            return
        _output, done, _ok, _cmd = result
        if done:
            break
        threading.Event().wait(2)
    # Update the installed-playbooks state file after a successful (Re)Install
    # or Uninstall so symbios-reapply.sh knows which playbooks to re-run.
    # The symbios-uninstall.sh script already handles state cleanup, but we
    # keep this as a safety net in case the script fails mid-way.
    result = get_job_output(job_id)
    overall_ok = bool(result and result[2])
    if playbook and action in ('__playbook__',) and overall_ok:
        state_cmd = 'symbios-state.sh set {}'.format(playbook)
        try:
            from .utils.ssh_exec import run_command as _run_command
            _run_command(state_cmd, timeout=10)
        except Exception:
            pass  # non-critical; log failure silently


@login_required
def services_log_tail(request, playbook):
    """Return only the bytes appended to a live log job since ``offset``.

    Non-blocking: the client polls at a short fixed interval (see the frontend)
    and receives just the new tail, so this view returns immediately and never
    holds a worker. The follow command is wrapped with ``stdbuf`` so it flushes
    line-by-line and new entries appear within the poll interval. ``offset`` is
    an absolute character position into the stream; it is mapped into the
    rolling output window below (see stream_log).

    If the job is not in the in-memory registry (e.g. after gunicorn worker
    recycle), re-attach the follow stream when the browser sends its ``unit``
    name: the stream restarts on a dedicated SSH connection (stream_log) and
    further polls are served from memory. Only without a known unit does the
    view fall back to polling the detached job on the host via
    ``symbios-run-detached.sh poll`` (shared gateway, one command per poll).
    """
    import json
    job_id = request.GET.get('job')
    try:
        offset = int(request.GET.get('offset', '0'))
    except ValueError:
        offset = 0
    # Job ids arrive from the browser and are interpolated into a host shell
    # command below when the in-memory registry was recycled. Only the uuid
    # hex format produced by create_job may pass (same guard as _reattach_job).
    if not job_id or not _JOB_ID_RE.match(job_id):
        return JsonResponse({'error': 'Invalid job id'}, status=400)
    if job_id in _JOBS:
        job = _JOBS[job_id]
        # Every poll proves the browser is still there: the reaper in
        # services_log_start only stops streams that went silent.
        job['last_poll'] = time.time()
        with job['lock']:
            out = job['output']
            total = job['total']
            done = job['done']
            success = job['success']
        # Map the browser's absolute offset into the rolling window. The window holds
        # absolute positions [total - len(out), total). If the browser fell behind
        # past the window (its offset was trimmed away), resync to the whole window
        # -- tail -f style, the browser simply jumps to the most recent lines.
        win_start = total - len(out)
        if offset <= win_start:
            delta = out
            new_offset = total
        else:
            delta = out[offset - win_start:]
            new_offset = total
        return JsonResponse({
            'delta': delta,
            'offset': new_offset,
            'done': done,
            'success': success,
        })
    # Job not in memory (worker recycled). Re-attach the live log stream when
    # the log unit is known: the browser sends its unit name with every poll,
    # so a recycled worker restarts the follow stream on a DEDICATED SSH
    # connection (stream_log, never the shared client under _client_lock) and
    # serves all further polls from memory. Without this, every browser poll
    # (300 ms interval per unit) would go through the shared SSH gateway and
    # saturate it - the jarvis log-tail overload that froze the whole WebUI.
    unit = request.GET.get('unit')
    if unit:
        cmd = build_log_command(playbook, unit)
        if cmd:
            start_stream = False
            with _JOBS_LOCK:
                # Double-check: a concurrent poll may have re-attached first.
                job = _JOBS.get(job_id)
                if job is None:
                    job = {'output': '', 'done': False, 'success': True,
                           'channel': None, 'lock': threading.Lock(),
                           'total': 0, 'dropped': 0,
                           'last_poll': time.time()}
                    _JOBS[job_id] = job
                # Claim the stream slot under the lock (False sentinel: not
                # None, so concurrent polls skip the start; stream_log
                # replaces it with the real channel, stop_log tolerates it).
                if job.get('channel') is None and not job['done']:
                    job['channel'] = False
                    start_stream = True
                job['last_poll'] = time.time()
            if start_stream:
                threading.Thread(
                    target=stream_log,
                    args=(cmd, job),
                    daemon=True,
                ).start()
            with job['lock']:
                out = job['output']
                total = job['total']
                done = job['done']
                success = job['success']
            win_start = total - len(out)
            if offset <= win_start:
                delta = out
                new_offset = total
            else:
                delta = out[offset - win_start:]
                new_offset = total
            return JsonResponse({
                'delta': delta,
                'offset': new_offset,
                'done': done,
                'success': success,
            })
    # No unit known (or no log command for it): poll the detached host job
    # directly through the shared gateway.
    from .utils.ssh_exec import run_command
    try:
        ok, stdout, _stderr = run_command(
            f'symbios-run-detached.sh poll {job_id} {offset}', timeout=30)
        if not ok or not stdout:
            return JsonResponse({'error': 'Job not found'}, status=404)
        data = json.loads(stdout)
        return JsonResponse({
            'delta': data.get('output', ''),
            'offset': int(data.get('size', offset)),
            'done': data.get('status') == 'done',
            'success': data.get('rc') == '0',
        })
    except Exception:
        return JsonResponse({'error': 'Job not found'}, status=404)


@login_required
def services_log_start(request, playbook):
    """Start a live (follow) log stream for one unit and return its job id.

    The follow command runs ONCE on the host and streams into an in-memory job
    buffer; the browser polls that buffer (cheap) instead of re-executing the
    command every few seconds. Stop it with services_log_stop.
    """
    if request.method != 'POST':
        return JsonResponse({'error': 'Invalid request'}, status=400)
    unit = request.POST.get('unit')
    item = get_playbook(playbook)
    if item is None:
        return JsonResponse({'error': 'Playbook not found'}, status=404)
    logs = (item.get('docs') or {}).get('service_control', {}).get('logs', []) or []
    names = {l.get('name') for l in logs}
    if unit not in names:
        return JsonResponse({'error': 'Unknown log unit: ' + str(unit)}, status=400)
    cmd = build_log_command(playbook, unit)
    if not cmd:
        return JsonResponse({'error': 'No log command for unit: ' + str(unit)}, status=400)
    # Reap streams orphaned by earlier page visits whose stop call never
    # arrived (outside the lock: the reaper takes it itself).
    _reap_orphan_log_streams()
    # Drop finished jobs so stopped follow streams don't pile up in memory.
    with _JOBS_LOCK:
        for old in [k for k, v in _JOBS.items() if v['done']]:
            _JOBS.pop(old, None)
        job_id = uuid.uuid4().hex
        job = {'output': '', 'done': False, 'success': True,
               'channel': None, 'lock': threading.Lock(),
               'total': 0, 'dropped': 0,
               'last_poll': time.time()}
        _JOBS[job_id] = job
    threading.Thread(
        target=stream_log,
        args=(cmd, job),
        daemon=True,
    ).start()
    return JsonResponse({'job': job_id, 'unit': unit})


@login_required
def services_log_stop(request, playbook):
    """Stop a live log stream started by services_log_start."""
    if request.method != 'POST':
        return JsonResponse({'error': 'Invalid request'}, status=400)
    job_id = request.POST.get('job')
    if not job_id or job_id not in _JOBS:
        return JsonResponse({'error': 'Unknown job'}, status=404)
    stop_log(_JOBS[job_id])
    return JsonResponse({'ok': True})


@login_required
def services_source(request, playbook):
    """Return the raw playbook source (read-only) for display in the WebUI.

    Built-in playbooks are under /repo; user-uploaded playbooks are under
    /config/user-playbooks/. The source is always read locally from disk.
    """
    item = get_playbook(playbook)
    if item is None:
        return JsonResponse({'error': 'Playbook not found'}, status=404)
    if item.get('group') == 'user-playbooks':
        path = '/config/user-playbooks/' + playbook.split('/', 1)[-1]
    else:
        path = '/repo/' + playbook
    try:
        with open(path) as fh:
            out = fh.read()
    except Exception as e:
        return JsonResponse({'error': 'source read failed: ' + str(e)}, status=502)
    return JsonResponse({'source': out})


def _state_from_rc(rc):
    """Map a status command's exit code to a normalized service state.

    Playbook-declared `status:` commands follow this convention:
      0   -> running
      2   -> not-installed (author signal, e.g. `test -d dir || exit 2`)
      4   -> not-installed (systemd `is-active` for a missing unit)
      else-> stopped
    """
    if rc == 0:
        return 'running'
    if rc in (2, 4):
        return 'not-installed'
    return 'stopped'


@login_required
def services_status(request, playbook):
    item = get_playbook(playbook)
    if item is None:
        return JsonResponse({'error': 'Playbook not found'}, status=404)
    # External services run on remote targets; local status would probe the
    # SymbiOS host and is meaningless/wrong. Their install state comes from
    # the same source as the sidebar: a successful remote run registers the
    # playbook per target in external-systems/installed-playbooks.yml.
    if item.get('group') == 'external-services':
        installed = playbook in _get_installed_playbooks()
        if installed:
            return JsonResponse({
                'services': [],
                'overall': 'installed',
                'overall_badge': {'state': 'installed', 'label': 'Installed',
                                  'cls': 'bg-success'},
                'installed': True,
                'external': True,
            })
        return JsonResponse({
            'services': [],
            'overall': 'not-installed',
            'overall_badge': _state_badge('not-installed'),
            'installed': False,
            'external': True,
        })
    services = item['docs'].get('service_control', {}).get('services', [])
    out = []
    for s in services:
        name = s.get('name')
        rc, stdout, stderr = run_service_status(playbook, name)
        state = _state_from_rc(rc)
        out.append({
            'name': name,
            'type': s.get('type'),
            'status': (stdout or stderr or '').strip(),
            'state': state,
            'badge': _state_badge(state),
        })
    states = [s['state'] for s in out]
    overall = _aggregate_state(states)

    # Use the same state source as the sidebar so a successfully installed
    # external playbook is not shown as "not installed" on its detail page.
    installed = playbook in _get_installed_playbooks()

    return JsonResponse({
        'services': out,
        'overall': overall,
        'overall_badge': _state_badge(overall),
        'installed': installed,
    })


@login_required
def services_access(request, playbook):
    """Add or remove a user from a service's LDAP access group.

    POST parameters: action (add|remove), uid, group.
    Validates that the group is defined in the playbook's docs.access config
    before executing the LDAP change.  Supports both AJAX (exec modal) and
    regular POST (flash + redirect) fallback.
    """
    if request.method != 'POST':
        return JsonResponse({'error': 'Invalid request'}, status=400)
    action = request.POST.get('action', '').strip()
    uid = request.POST.get('uid', '').strip()
    group = request.POST.get('group', '').strip()
    if action not in ('add', 'remove') or not uid or not group:
        return JsonResponse({'error': 'Missing parameters'}, status=400)
    item = get_playbook(playbook)
    if item is None:
        return JsonResponse({'error': 'Playbook not found'}, status=404)
    # Validate that the group is in the playbook's access config.
    access = (item.get('docs') or {}).get('access') or {}
    allowed_groups = set()
    for key in ('admin_group', 'user_group'):
        g = access.get(key)
        if g:
            allowed_groups.add(g)
    if group not in allowed_groups:
        return JsonResponse({'error': 'Group not in service access config'}, status=403)
    # Build the LDAP command.
    sub = '--add-user' if action == 'add' else '--remove-user'
    cmd = f'symbios-ldap-groups.sh {sub} --name {shlex.quote(group)} --uid {shlex.quote(uid)}'
    # Dual-mode: AJAX -> exec modal job; regular POST -> sync + redirect.
    from .utils.http import is_ajax_request
    if is_ajax_request(request):
        job_id = create_job(cmd, timeout=300)
        title = f'{"Adding" if action == "add" else "Removing"} "{uid}" {"to" if action == "add" else "from"} "{group}"...'
        return JsonResponse({'ok': True, 'job': job_id, 'title': title,
                             'command': cmd})
    ok, stdout, stderr = run_command(cmd, timeout=30)
    output = (stdout + '\n' + stderr).strip()
    if ok:
        flash_messages.success(request, f'"{uid}" {"added to" if action == "add" else "removed from"} "{group}".')
    else:
        flash_messages.error(request, f'Error: {output}')
    return redirect(f'/services/{playbook}/')


@login_required
def services_network_access(request, playbook):
    """Set a service's Traefik network access override via the settings CLI.

    POST parameter: mode (default|internal|internet). The CLI owns validation
    and inventory writes; this view only checks that the playbook supports the
    override and starts one job (AJAX) or runs it synchronously (fallback).
    """
    if request.method != 'POST':
        return JsonResponse({'error': 'Invalid request'}, status=400)
    item = get_playbook(playbook)
    if item is None:
        return JsonResponse({'error': 'Playbook not found'}, status=404)
    if _network_access_context(item, playbook) is None:
        return JsonResponse({'error': 'Playbook has no Traefik access support'}, status=400)
    mode = request.POST.get('mode', '').strip()
    if mode not in ('default', 'internal', 'internet'):
        return JsonResponse({'error': 'Invalid access mode'}, status=400)
    service = get_service_name(playbook)
    cmd = 'symbios-settings-access.sh set --service {} --mode {}'.format(
        shlex.quote(service), shlex.quote(mode))
    from .utils.http import is_ajax_request
    if is_ajax_request(request):
        job_id = create_job(cmd, timeout=300)
        return JsonResponse({'ok': True, 'job': job_id,
                             'title': f'Saving network access for {service}...',
                             'command': cmd})
    ok, stdout, stderr = run_command(cmd, timeout=30)
    if ok:
        flash_messages.success(request, f'Network access for {service} saved.')
    else:
        flash_messages.error(request, f'Error: {(stderr or stdout).strip()}')
    return redirect(f'/services/{playbook}/')


@login_required
def services_instances_save(request, playbook):
    """Save the instance list of a service (docs.config block).

    POST with JSON body or form-encoded rows. Validates every row against the
    playbook's field schema, writes the YAML into the config dir and (when
    requested) starts the playbook reapply as a tracked job. Dual-mode like the
    other change views: AJAX -> job, regular POST -> flash + redirect.
    """
    if request.method != 'POST':
        return JsonResponse({'error': 'Invalid request'}, status=400)
    item = get_playbook(playbook)
    if item is None:
        return JsonResponse({'error': 'Playbook not found'}, status=404)
    meta = get_config_meta(item)
    if not meta:
        return JsonResponse({'error': 'No instance config defined in docs.config'}, status=400)
    try:
        import json as _json
        if request.content_type and 'json' in request.content_type:
            payload = _json.loads(request.body or '{}')
        else:
            payload = _json.loads(request.POST.get('rows', '[]') or '[]')
    except (ValueError, TypeError):
        return JsonResponse({'error': 'Invalid payload'}, status=400)
    # Coercion (schema rules from docs.config) and the atomic write live
    # in symbios-instances.py; the rows travel as stdin JSON.
    ok, stdout, stderr = run_command(
        'symbios-instances.py --playbook {} save'.format(shlex.quote(playbook)),
        timeout=60, stdin_data=_json.dumps(payload))
    if not ok:
        return JsonResponse({'error': (stderr or stdout or 'Could not save config.')},
                            status=400)
    from .utils.http import is_ajax_request
    if is_ajax_request(request):
        apply_now = bool(payload.get('apply')) if isinstance(payload, dict) else False
        resp = {'ok': True, 'message': 'Instance config saved.'}
        if apply_now:
            cmd = f'symbios-reapply.sh --only services/{get_service_name(playbook)}.yml'
            job_id = create_job(cmd, timeout=1800)
            resp.update({'job': job_id, 'title': 'Deploying %s instances...' % meta['title'],
                         'command': cmd})
        return JsonResponse(resp)
    flash_messages.success(request, 'Instance config saved.')
    return redirect(f'/services/{playbook}/')
