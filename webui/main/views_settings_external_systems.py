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

"""External systems management under Settings."""
import os
import yaml
import shlex

from django.shortcuts import render, redirect
from django.contrib import messages as flash_messages
from django.http import JsonResponse

from .decorators import login_required
from .playbook_catalog import get_catalog, docs_target_type


EXTERNAL_SYSTEMS_CONFIG = os.environ.get(
    'EXTERNAL_SYSTEMS_CONFIG',
    os.path.join(os.path.dirname(os.environ.get('CONFIG_PATH', '/config/inventory.yml')),
                 'external-systems.yml'),
)
EXTERNAL_STATES_DIR = os.environ.get(
    'EXTERNAL_STATES_DIR',
    os.path.join(os.path.dirname(os.environ.get('CONFIG_PATH', '/config/inventory.yml')),
                 'external-systems', 'states'),
)
EXTERNAL_VARS_DIR = os.environ.get(
    'EXTERNAL_VARS_DIR',
    os.path.join(os.path.dirname(os.environ.get('CONFIG_PATH', '/config/inventory.yml')),
                 'external-systems'),
)


def _load_systems():
    try:
        with open(EXTERNAL_SYSTEMS_CONFIG) as fh:
            data = yaml.safe_load(fh) or {}
        return data.get('external_systems', [])
    except (FileNotFoundError, yaml.YAMLError):
        return []


def _save_systems(systems):
    from .utils.ssh_exec import run_command
    import json as _json
    ok, _out, err = run_command(
        'symbios-config.py --file external-systems.yml write',
        timeout=30, stdin_data=_json.dumps({'external_systems': systems}))
    if not ok:
        raise RuntimeError(err or 'write failed')


EXTERNAL_INSTALLED_FILE = os.path.join(
    os.path.dirname(os.environ.get('CONFIG_PATH', '/config/inventory.yml')),
    'external-systems', 'installed-playbooks.yml',
)


def _load_installed_by_target():
    """Return {target_id: [{playbook, name, ts}]} from the external state file.

    symbios-run-remote-playbook.sh records every successful remote run as
    "external-services/<pb> @ <target>: <timestamp>" in
    external-systems/installed-playbooks.yml; this groups those keys by
    target so the External Systems page can list them per system.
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
        result.setdefault(target, []).append({
            'playbook': path,
            'name': path.replace('external-services/', '', 1),
            'ts': str(ts or ''),
        })
    for entries in result.values():
        entries.sort(key=lambda e: e['playbook'])
    return result


def _get_system(system_id):
    for s in _load_systems():
        if s.get('id') == system_id:
            return s
    return None


def _get_public_key():
    from .utils.ssh_exec import run_command
    ok, stdout, stderr = run_command('cat /root/.ssh/id_ed25519.pub', timeout=5)
    if ok and stdout.strip():
        return stdout.strip()
    return ''


def _get_target_types():
    """All distinct target types declared by any playbook (docs.type).

    This is the dynamic source for the "System Type" dropdown: every type found
    in a playbook's docs block is offered, so adding a new external-services
    playbook with a new type makes it available automatically.
    """
    types = set()
    for item in get_catalog():
        t = docs_target_type(item.get('docs'))
        if t:
            types.add(t)
    return sorted(types)


@login_required
def settings_external_systems(request):
    systems = _load_systems()
    # Installed playbooks per target (external-systems/installed-playbooks.yml).
    installed_by_target = _load_installed_by_target()
    for s in systems:
        s['installed'] = installed_by_target.get(s.get('id'), [])
    public_key = _get_public_key()
    target_types = _get_target_types()
    return render(request, 'main/settings/external_systems.html', {
        'systems': systems,
        'public_key': public_key,
        'target_types': target_types,
    })


@login_required
def settings_external_system_create(request):
    if request.method == 'POST':
        systems = _load_systems()
        system_id = request.POST.get('name', '').strip().lower().replace(' ', '-')
        name = request.POST.get('name', '').strip()
        host = request.POST.get('host', '').strip()
        port = request.POST.get('port', '22').strip()
        user = request.POST.get('user', 'root').strip()
        system_type = request.POST.get('type', '').strip()
        description = request.POST.get('description', '').strip()

        if not name or not host or not system_type:
            flash_messages.error(request, 'Name, Host, and Type are required.')
            return render(request, 'main/settings/external_systems_form.html', {
                'system': request.POST,
                'target_types': _get_target_types(),
                'editing': False,
            })

        for s in systems:
            if s.get('id') == system_id:
                flash_messages.error(request, 'A system with this name already exists.')
                return render(request, 'main/settings/external_systems_form.html', {
                    'system': request.POST,
                    'target_types': _get_target_types(),
                    'editing': False,
                })

        systems.append({
            'id': system_id,
            'name': name,
            'host': host,
            'port': int(port) if port else 22,
            'user': user,
            'type': system_type,
            'description': description,
        })
        _save_systems(systems)
        flash_messages.success(request, 'External system "%s" created.' % name)
        return redirect('settings_external_systems')

    return render(request, 'main/settings/external_systems_form.html', {
        'system': {},
        'target_types': _get_target_types(),
        'editing': False,
    })


@login_required
def settings_external_system_edit(request, system_id):
    system = _get_system(system_id)
    if system is None:
        return redirect('settings_external_systems')

    if request.method == 'POST':
        systems = _load_systems()
        for s in systems:
            if s.get('id') == system_id:
                s['name'] = request.POST.get('name', s['name']).strip()
                s['host'] = request.POST.get('host', s['host']).strip()
                s['port'] = int(request.POST.get('port', s.get('port', 22)))
                s['user'] = request.POST.get('user', s.get('user', 'root')).strip()
                s['type'] = request.POST.get('type', s['type']).strip()
                s['description'] = request.POST.get('description', '').strip()
                break
        _save_systems(systems)
        flash_messages.success(request, 'External system updated.')
        return redirect('settings_external_systems')

    return render(request, 'main/settings/external_systems_form.html', {
        'system': system,
        'target_types': _get_target_types(),
        'editing': True,
    })


@login_required
def settings_external_system_delete(request, system_id):
    if request.method != 'POST':
        return redirect('settings_external_systems')
    from .utils.ssh_exec import run_command
    cmd = 'symbios-external-system-cleanup.sh %s' % shlex.quote(system_id)
    if request.headers.get('X-Requested-With') == 'XMLHttpRequest':
        from .utils.jobs import create_job
        job_id = create_job(cmd, timeout=30)
        return JsonResponse({
            'ok': True,
            'job': job_id,
            'title': 'Deleting external system...',
            'message': 'Removing the target and its saved state.',
            'redirect': '/settings/external-systems/',
        })
    ok, stdout, stderr = run_command(cmd, timeout=30)
    if ok:
        flash_messages.success(request, 'External system deleted.')
    else:
        flash_messages.error(
            request,
            'External system deletion failed: %s' % (stderr or stdout or 'unknown error'))
    return redirect('settings_external_systems')


@login_required
def settings_external_system_test(request, system_id):
    if request.method != 'POST':
        return JsonResponse({'error': 'POST required'}, status=400)
    system = _get_system(system_id)
    if system is None:
        return JsonResponse({'error': 'System not found'}, status=404)
    from .utils.ssh_exec import run_command
    host = system.get('host', '')
    port = system.get('port', 22)
    user = system.get('user', 'root')
    ok, stdout, stderr = run_command(
        'ssh -o StrictHostKeyChecking=no -o ConnectTimeout=5 -p %d %s@%s echo ok' % (port, shlex.quote(user), shlex.quote(host)),
        timeout=10,
    )
    if ok and 'ok' in stdout:
        return JsonResponse({'ok': True, 'message': 'SSH connection successful.'})
    return JsonResponse({'ok': False, 'error': stderr or 'Connection failed.'})


@login_required
def settings_external_system_install_key(request, system_id):
    """Install the host's public key on the target so later logins are key-based.

    The one-time password travels on stdin (never argv / audit log) and is only
    used to open this first connection; afterwards the ed25519 key authenticates.
    With use_sudo=1 the remote install runs via sudo -S so the key lands in
    root's authorized_keys when logging in as a non-root user.
    """
    if request.method != 'POST':
        return JsonResponse({'error': 'POST required'}, status=400)
    system = _get_system(system_id)
    if system is None:
        return JsonResponse({'error': 'System not found'}, status=404)
    password = request.POST.get('password', '')
    if not password:
        return JsonResponse({'error': 'Password required'}, status=400)
    use_sudo = request.POST.get('use_sudo') == '1'
    login_user = (request.POST.get('login_user') or '').strip()
    if login_user and not all(c.isalnum() or c in '._-' for c in login_user):
        return JsonResponse({'error': 'Invalid login user name'}, status=400)
    from .utils.ssh_exec import run_command
    cmd = 'symbios-remote-install-key.sh %s%s%s' % (
        '--sudo ' if use_sudo else '',
        ('--user %s ' % shlex.quote(login_user)) if login_user else '',
        shlex.quote(system_id),
    )
    ok, stdout, stderr = run_command(cmd, timeout=30, stdin_data=password)
    if ok:
        return JsonResponse({'ok': True,
                             'message': 'SSH key installed on %s.' % system.get('name', system_id)})
    return JsonResponse({'ok': False, 'error': (stderr or stdout or 'Install failed.').strip()})


@login_required
def settings_external_system_sync(request, system_id):
    if request.method != 'POST':
        return JsonResponse({'error': 'POST required'}, status=400)
    from .utils.ssh_exec import run_command
    ok, stdout, stderr = run_command(f'symbios-remote-sync.sh {shlex.quote(system_id)}', timeout=60)
    if ok:
        return JsonResponse({'ok': True, 'message': stdout or 'Synced'})
    return JsonResponse({'ok': False, 'error': stderr or stdout or 'Sync failed.'})


@login_required
def settings_external_system_inventory(request, system_id):
    import json
    data = {'managed': []}
    try:
        path = os.path.join(EXTERNAL_STATES_DIR, f'{system_id}.json')
        with open(path) as fh:
            data = json.load(fh)
    except Exception:
        pass
    return JsonResponse(data)


@login_required
def settings_external_system_vars(request, system_id):
    """Read or save host variables for one external system.

    Host vars are available as Ansible extra vars to every external playbook
    running on that target. Writes go through the host-side CLI so the WebUI
    never mutates host files directly; passwords are never saved here.
    """
    system = _get_system(system_id)
    if system is None:
        return JsonResponse({'error': 'System not found'}, status=404)
    from .utils.ssh_exec import run_command
    import json as _json
    if request.method == 'GET':
        ok, stdout, stderr = run_command(
            'symbios-external-params.sh get %s' % shlex.quote(system_id), timeout=15)
        if not ok:
            return JsonResponse({'error': stderr or 'Read failed'}, status=500)
        return JsonResponse({'vars': _json.loads(stdout)})
    if request.method != 'POST':
        return JsonResponse({'error': 'POST required'}, status=400)
    try:
        values = _json.loads(request.POST.get('vars', '{}'))
    except ValueError:
        return JsonResponse({'error': 'Invalid JSON'}, status=400)
    if not isinstance(values, dict):
        return JsonResponse({'error': 'Expected a JSON object'}, status=400)
    ok, stdout, stderr = run_command(
        'symbios-external-params.sh %s set --json-stdin' % shlex.quote(system_id),
        timeout=30, stdin_data=_json.dumps(values))
    if not ok:
        return JsonResponse({'error': (stderr or stdout or 'Save failed').strip()}, status=400)
    return JsonResponse({'ok': True, 'message': 'Variables saved.'})


@login_required
def settings_external_system_public_key(request):
    key = _get_public_key()
    return JsonResponse({'public_key': key})


@login_required
def settings_external_types_api(request):
    return JsonResponse({'types': _get_target_types()})
