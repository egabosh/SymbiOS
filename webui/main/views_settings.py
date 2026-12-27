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

from django.shortcuts import render, redirect
from .decorators import login_required
from django.contrib import messages
from django.http import JsonResponse
from .views import _get_inventory_config
from .constants import CONFIG_PATH
from .utils.ssh_exec import run_command
from .utils.http import is_ajax_request
from .utils.secret_file import f_write_secret
from .setup_status import get_page_badge, PAGE_EXPLAIN
from django.views.decorators.csrf import csrf_exempt

import json
import yaml
import os
import re
import shlex


def _start_reapply(playbooks=None, force=False, prefix='', stdin_data=None):
    """Start symbios-reapply.sh as a tracked job and return the job id.

    The job streams live output to the browser via /exec/output/.
    With force=True, playbooks that are not yet marked as installed are
    run anyway (--force).
    An optional prefix (a script name) is chained in front of the reapply with
    '&&', so it runs first and its output shows up in the same exec modal.
    An optional stdin_data payload is attached to the job (consumed by the
    prefix command, e.g. settings scripts reading --json-stdin; commands
    chained behind it see EOF, which Ansible ignores).
    Returns a (job_id, title, cmd) tuple.
    """
    from .utils.jobs import create_job
    if playbooks:
        args = ' '.join(playbooks)
        if force:
            flag = f'--only --force {args}'
        else:
            flag = f'--only {args}'
        title = 'Reapplying: ' + ', '.join(playbooks)
    else:
        flag = ''
        title = 'Reapplying all playbooks...'
    cmd = f'symbios-reapply.sh {flag}'
    if prefix:
        cmd = f'{prefix} && {cmd}'
    job_id = create_job(cmd, timeout=3600, stdin_data=stdin_data)
    return job_id, title, cmd


# DNS views live in views_settings_dns.py, AI probe endpoints in
# views_settings_ai.py (split per domain; shared helpers stay here).


@login_required
def settings_local_ip(request):
    try:
        ok, stdout, _ = run_command('symbios-get-local-ip.sh', timeout=10)
        local_ipv4 = stdout.strip() if ok and stdout else ""
        return JsonResponse({"local_ipv4": local_ipv4})
    except Exception as e:
        return JsonResponse({"local_ipv4": "", "error": str(e)})


def _is_valid_ssh_pubkey(key):
    parts = key.strip().split(None, 2)
    if len(parts) < 2:
        return False
    valid_types = {"ssh-rsa", "ssh-ed25519", "ssh-dss",
                   "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521"}
    if parts[0] not in valid_types:
        return False
    try:
        import base64
        base64.b64decode(parts[1])
        return True
    except Exception:
        return False


def _read_host_authorized_keys():
    # Fetch live host keys via the settings CLI (JSON), not a volume mount
    # and not a raw cat: the script splits user keys from the preserved
    # symbios-base-webui system key. Returns (user_keys, system_keys).
    try:
        ok, stdout, _ = run_command('symbios-settings-ssh-keys.sh list --json',
                                    timeout=10)
        if ok and stdout:
            data = json.loads(stdout.strip())
            return data.get('user_keys', []), data.get('system_keys', [])
    except Exception:
        pass
    return [], []


@login_required
def settings_ssh_keys(request):
    # Fetch host authorized_keys via the settings CLI.
    user_keys, system_keys = _read_host_authorized_keys()

    if request.method == "POST":
        action = request.POST.get("action", "save")
        is_ajax = is_ajax_request(request)
        try:
            if action == "add":
                new_key = request.POST.get("new_key", "").strip()
                if not new_key:
                    raise ValueError("No key provided")
                cmd = ('symbios-settings-ssh-keys.sh add'
                       f' --key {shlex.quote(new_key)}')
                stdin_data = None
            elif action == "remove":
                remove_idx = request.POST.get("index", "")
                if not remove_idx.isdigit():
                    raise ValueError("Invalid key index")
                cmd = ('symbios-settings-ssh-keys.sh remove'
                       f' --index {shlex.quote(remove_idx)}')
                stdin_data = None
            elif action == "save":
                # Raw textarea lines go via stdin; the script validates
                # (comments/empty lines allowed) and preserves system keys.
                keys_text = request.POST.get("keys", "")
                cmd = 'symbios-settings-ssh-keys.sh set --stdin'
                stdin_data = keys_text
            else:
                raise ValueError(f"Unknown action: {action}")

            # Validation lives in the script; failures show up in the
            # exec modal (AJAX) or as an error message (fallback).
            if is_ajax:
                from .utils.jobs import create_job
                job_id = create_job(cmd, timeout=60, stdin_data=stdin_data)
                return JsonResponse({'ok': True, 'job': job_id,
                                     'title': 'Saving SSH keys...',
                                     'message': 'SSH keys saved.',
                                     'command': cmd})

            ok, stdout, stderr = run_command(
                cmd, timeout=15, stdin_data=stdin_data)
            if not ok:
                raise RuntimeError(f"Failed to write authorized_keys: {stderr or stdout}")

            messages.success(request, "SSH keys saved.")
        except Exception as e:
            if is_ajax:
                return JsonResponse({'ok': False, 'error': str(e)}, status=400)
            messages.error(request, f"Error: {e}")
        return redirect("settings_ssh_keys")

    # Enrich user keys with parsed type+comment
    key_info = []
    for k in user_keys:
        parts = k.split(None, 2)
        key_info.append({
            "line": k,
            "type": parts[0] if len(parts) > 0 else "",
            "data": parts[1] if len(parts) > 1 else "",
            "comment": parts[2] if len(parts) > 2 else "",
        })
    system_info = []
    for k in system_keys:
        parts = k.split(None, 2)
        system_info.append({
            "line": k,
            "type": parts[0] if len(parts) > 0 else "",
            "data": parts[1] if len(parts) > 1 else "",
            "comment": parts[2] if len(parts) > 2 else "",
        })
    return render(request, "main/settings_ssh_keys.html", {
        "keys": user_keys,
        "key_info": key_info,
        "system_keys": system_info,
    })


@login_required
def settings_config(request):
    raw_yaml = ''
    try:
        with open(CONFIG_PATH, 'r') as f:
            raw_yaml = f.read()
    except FileNotFoundError:
        raw_yaml = '# inventory.yml not found\n'
    except Exception as e:
        raw_yaml = f'# Error reading config: {e}\n'

    if request.method == 'POST':
        is_ajax = is_ajax_request(request)
        content = request.POST.get('config_content', '')
        # Validate YAML before sending (fast local feedback; the CLI
        # re-validates authoritatively before writing).
        try:
            parsed = yaml.safe_load(content)
            if not isinstance(parsed, dict):
                if is_ajax:
                    return JsonResponse({'ok': False,
                                         'error': 'Config must be a YAML mapping (dictionary).'}, status=400)
                messages.error(request, 'Config must be a YAML mapping (dictionary).')
                return redirect('settings_config')
        except yaml.YAMLError as e:
            if is_ajax:
                return JsonResponse({'ok': False,
                                     'error': f'YAML syntax error: {e}'}, status=400)
            messages.error(request, f'YAML syntax error: {e}')
            return redirect('settings_config')
        # The write itself lives in the inventory CLI (single writer).
        try:
            ok, stdout, stderr = run_command(
                'symbios-inventory.py write', timeout=30,
                stdin_data=content)
            if not ok:
                err = (stderr or stdout or 'Failed to save config.')
                if is_ajax:
                    return JsonResponse({'ok': False, 'error': err}, status=400)
                messages.error(request, f'Error: {err}')
                return redirect('settings_config')
            if is_ajax:
                job_id, title, cmd = _start_reapply()
                return JsonResponse({'ok': True, 'job': job_id, 'title': title,
                                     'message': 'Config saved.',
                                     'command': cmd})
            messages.success(request, 'Config saved.')
            messages.info(request, 'Reapplying all playbooks in the background...')
            _start_reapply()
        except Exception as e:
            if is_ajax:
                return JsonResponse({'ok': False,
                                     'error': f'Error saving config: {e}'}, status=500)
            messages.error(request, f'Error saving config: {e}')
        return redirect('settings_config')

    return render(request, 'main/settings_config.html', {
        'config_content': raw_yaml,
    })


def _backup_status():
    """Read the effective backup status from the host's backup engine."""
    ok, stdout, stderr = run_command('symbios-backup.sh status', timeout=30)
    if not ok or not stdout.strip():
        return None
    try:
        return json.loads(stdout)
    except (json.JSONDecodeError, ValueError):
        return None


@login_required
def settings_backup(request):
    config = _get_inventory_config()
    if 'all' not in config:
        config['all'] = {}
    if 'vars' not in config['all']:
        config['all']['vars'] = {}
    vars_ = config['all']['vars']

    if request.method == 'POST':
        is_ajax = is_ajax_request(request)
        # Validation and the inventory write live in the settings CLI
        # (single source of truth). The exclude textarea goes via stdin;
        # no secrets are involved in this domain.
        enabled = ('true' if request.POST.get('backup_enabled') == 'on'
                   else 'false')
        # Collect all backup servers from the unified rows (the primary row
        # posts bk_srv_primary_*, the additional ones bk_srv_<n>_*). Rows are
        # processed with the primary first; a row without host and path is
        # ignored (e.g. "only on this server" leaves them empty).
        servers = []
        found_indices = set()
        for key in request.POST.keys():
            m = re.match(r'^bk_srv_(.+?)_', key)
            if m:
                found_indices.add(m.group(1))
        order = []
        if 'primary' in found_indices:
            order.append('primary')
        for i in range(1000):
            if str(i) in found_indices and str(i) not in order:
                order.append(str(i))
        for sidx in order:
            srv = {}
            for field in ('name', 'host', 'port', 'user', 'path',
                          'keep_daily', 'keep_weekly', 'keep_monthly'):
                value = (request.POST.get(f'bk_srv_{sidx}_{field}') or '').strip()
                if value != '':
                    srv[field] = value
            if not (srv.get('host') and srv.get('path')):
                continue
            # Fill in the restic defaults for empty optional fields.
            srv.setdefault('port', '22')
            srv.setdefault('user', 'root')
            srv.setdefault('keep_daily', '7')
            srv.setdefault('keep_weekly', '4')
            srv.setdefault('keep_monthly', '9999')
            servers.append(srv)
        set_cmd = ('symbios-settings-backup.sh set'
                   f" --servers {shlex.quote(json.dumps(servers))}"
                   f' --enabled {enabled}'
                   ' --exclude-stdin')
        # Time budget of the nightly backup phase; empty keeps the stored value.
        max_runtime = (request.POST.get('backup_max_runtime') or '').strip()
        if max_runtime != '':
            set_cmd += f' --max-runtime {shlex.quote(max_runtime)}'
        stdin_data = request.POST.get('backup_exclude', '')
        try:
            if is_ajax:
                from .utils.jobs import create_job
                job_id = create_job(set_cmd, timeout=3600, stdin_data=stdin_data)
                return JsonResponse({'ok': True, 'job': job_id,
                                     'title': 'Applying backup...',
                                     'message': 'Backup settings saved.',
                                     'command': set_cmd})
            ok, stdout, stderr = run_command(set_cmd, timeout=3600,
                                            stdin_data=stdin_data)
            if not ok:
                messages.error(request, f'Error: {stderr or stdout}')
                return redirect('settings_backup')
            messages.success(request, 'Backup settings saved and applied.')
        except Exception as e:
            if is_ajax:
                return JsonResponse({'ok': False, 'error': str(e)}, status=500)
            messages.error(request, f'Error: {e}')
        return redirect('settings_backup')

    # GET: collect snapshot list, service scopes, the always applied exclude
    # patterns and the SSH public key
    data = {'snapshots': [], 'services': [], 'auto_exclude': [],
            'mode': '', 'warning': '', 'pubkey': ''}
    try:
        ok, stdout, stderr = run_command('symbios-backup-list.sh', timeout=90)
        if ok and stdout:
            parsed = json.loads(stdout)
            if isinstance(parsed, dict):
                data.update(parsed)
        else:
            # Never present a failed listing as "no backups": an empty list
            # without an explanation looks like a lost backup.
            data['warning'] = ('Could not read the snapshot list: '
                               + (stderr or 'listing failed').strip()[:300])
    except Exception as e:
        data['warning'] = f'Could not read the snapshot list: {e}'
    # Effective server list for rendering: the unified backup_servers array.
    # In pre-unification inventories the primary target still lives only in
    # the legacy backup_server_* keys - synthesize it as the first row so the
    # form shows every configured server exactly once (and a save does not
    # silently demote an additional server to the primary slot).
    servers_view = [s for s in (vars_.get('backup_servers') or [])
                    if isinstance(s, dict)]
    legacy_host = str(vars_.get('backup_server_host') or '').strip()
    legacy_path = str(vars_.get('backup_server_path') or '').strip()
    if legacy_host and legacy_path:
        if not any(s.get('host') == legacy_host and s.get('path') == legacy_path
                   for s in servers_view):
            servers_view.insert(0, {
                'name': (str(vars_.get('backup_server_name') or '').strip()
                         or legacy_host),
                'host': legacy_host,
                'port': str(vars_.get('backup_server_port') or '').strip() or '22',
                'user': str(vars_.get('backup_server_user') or '').strip() or 'root',
                'path': legacy_path,
                'keep_daily': vars_.get('backup_keep_daily', 7),
                'keep_weekly': vars_.get('backup_keep_weekly', 4),
                'keep_monthly': vars_.get('backup_keep_monthly', 9999),
            })
    return render(request, 'main/settings_backup.html', {
        'vars': vars_,
        'backup_servers_view': servers_view,
        'status': _backup_status(),
        'data': data,
    })


@login_required
def settings_backup_test(request):
    """AJAX POST - test SSH connectivity to ALL configured backup servers.

    Expects `servers` as a JSON array of {name, host, port, user, path}.
    Returns one result per server so the UI can show which target is broken.
    """
    if request.method != 'POST':
        return JsonResponse({'ok': False, 'error': 'POST required'})

    try:
        servers = json.loads(request.POST.get('servers') or '[]')
    except (json.JSONDecodeError, ValueError):
        return JsonResponse({'ok': False, 'error': 'Invalid server list'})
    if not isinstance(servers, list) or not servers:
        return JsonResponse({'ok': False, 'error': 'No servers to test'})

    results = []
    for srv in servers[:10]:  # sanity cap, the form never sends more
        if not isinstance(srv, dict):
            continue
        host = str(srv.get('host') or '').strip()
        if not host:
            continue
        port = str(srv.get('port') or '').strip() or '22'
        user = str(srv.get('user') or '').strip() or 'root'
        path = str(srv.get('path') or '').strip()
        name = str(srv.get('name') or '').strip() or host
        try:
            port_int = int(port)
            if not 1 <= port_int <= 65535:
                raise ValueError
        except ValueError:
            results.append({'name': name, 'ok': False,
                            'error': 'Invalid port number'})
            continue

        # Delegate to symbios-test-ssh.sh via the exec gateway (it uses the
        # same key as the backup run itself).
        cmd = f'symbios-test-ssh.sh {shlex.quote(host)} {shlex.quote(port)} {shlex.quote(user)}'
        if path:
            cmd += f' {shlex.quote(path)}'
        try:
            # The script answers with JSON on stdout in both cases (ok and
            # failure) and only exits non-zero on failure, so the payload is
            # parsed regardless of the exit code - otherwise the specific
            # reason ("directory does not exist", "Permission denied", ...)
            # would be replaced by the generic fallback text.
            _, stdout, stderr = run_command(cmd, timeout=45)
            payload = None
            if stdout.strip():
                try:
                    payload = json.loads(stdout)
                except (json.JSONDecodeError, ValueError):
                    payload = None
            if isinstance(payload, dict):
                results.append({'name': name, 'ok': bool(payload.get('ok')),
                                'message': payload.get('message', ''),
                                'error': payload.get('error', '')})
            else:
                results.append({'name': name, 'ok': False,
                                'error': (stderr or 'SSH test failed').strip()[:300]})
        except Exception as e:
            results.append({'name': name, 'ok': False, 'error': str(e)})

    return JsonResponse({'ok': all(r['ok'] for r in results), 'results': results})


def _validate_backup_date_scope(date_str, scope):
    """Validate a snapshot date and restore scope. Returns an error or None."""
    if not re.match(r'^\d{4}-\d{2}-\d{2}$', date_str or ''):
        return 'Invalid date format (expected YYYY-MM-DD)'
    if scope != '--full' and not re.match(r'^[\w.-]+$', scope or ''):
        return 'Invalid service name'
    return None


@login_required
def settings_backup_snapshots(request):
    """AJAX GET - refresh the list of available snapshots."""
    try:
        ok, stdout, stderr = run_command('symbios-backup-list.sh', timeout=90)
        if ok and stdout:
            return JsonResponse(json.loads(stdout))
        return JsonResponse({'ok': False, 'error': stderr or 'Listing failed'})
    except Exception as e:
        return JsonResponse({'ok': False, 'error': str(e)})


@login_required
def settings_backup_password(request):
    """AJAX POST - show or generate the restic repository password.

    The password is generated on the host and stored in the config dir;
    it never appears in a shell command line or audit log. Every restic
    repository (local or remote) is encrypted with it.
    """
    if request.method != 'POST':
        return JsonResponse({'ok': False, 'error': 'POST required'}, status=400)
    action = request.POST.get('action', 'show')
    cmd = ('symbios-backup.sh gen-restic-password' if action == 'generate'
           else 'symbios-backup.sh get-restic-password')
    try:
        ok, stdout, stderr = run_command(cmd, timeout=20)
        if ok and stdout:
            return JsonResponse(json.loads(stdout))
        return JsonResponse({'ok': False, 'error': stderr or 'Command failed'})
    except Exception as e:
        return JsonResponse({'ok': False, 'error': str(e)})


@login_required
def settings_backup_restore_plan(request):
    """AJAX POST - show what a restore of <date>/<scope> would do."""
    if request.method != 'POST':
        return JsonResponse({'ok': False, 'error': 'POST required'}, status=400)
    date_str = request.POST.get('date', '').strip()
    scope = request.POST.get('scope', '--full').strip() or '--full'
    err = _validate_backup_date_scope(date_str, scope)
    if err:
        return JsonResponse({'ok': False, 'error': err}, status=400)
    cmd = f'symbios-restore.sh plan {shlex.quote(date_str)} {shlex.quote(scope)}'
    try:
        ok, stdout, stderr = run_command(cmd, timeout=120)
        if ok and stdout:
            return JsonResponse(json.loads(stdout))
        return JsonResponse({'ok': False, 'error': stderr or 'Plan failed'})
    except Exception as e:
        return JsonResponse({'ok': False, 'error': str(e)})


@login_required
def settings_backup_restore(request):
    """AJAX POST - start a restore as a detached background job."""
    if request.method != 'POST':
        return JsonResponse({'ok': False, 'error': 'POST required'}, status=400)
    date_str = request.POST.get('date', '').strip()
    scope = request.POST.get('scope', '--full').strip() or '--full'
    err = _validate_backup_date_scope(date_str, scope)
    if err:
        return JsonResponse({'ok': False, 'error': err}, status=400)
    from .utils.jobs import create_job
    cmd = (f'symbios-restore.sh restore {shlex.quote(date_str)} '
           f'{shlex.quote(scope)} --yes')
    job_id = create_job(cmd, timeout=3600)
    target = 'the whole system' if scope == '--full' else f'"{scope}"'
    return JsonResponse({
        'ok': True,
        'job': job_id,
        'title': f'Restoring {target} from {date_str}...',
        'message': 'Restore started.',
        'command': cmd,
    })


@login_required
def settings_backup_runnow(request):
    """AJAX POST - start a backup run right now (as a background job)."""
    if request.method != 'POST':
        return JsonResponse({'ok': False, 'error': 'POST required'}, status=400)
    from .utils.jobs import create_job
    cmd = 'backup.sh'
    job_id = create_job(cmd, timeout=3600)
    return JsonResponse({
        'ok': True,
        'job': job_id,
        'title': 'Running backup...',
        'message': 'Backup started.',
        'command': cmd,
    })


@login_required
def settings_backup_delete(request):
    """AJAX POST - delete snapshots on the host as a background job.

    A date removes every snapshot of that day from the local and all remote
    repositories; mode=all removes every snapshot everywhere. "all" needs a
    typed DELETE confirmation, also checked here so a forged POST cannot skip
    the browser-side guard.
    """
    if request.method != 'POST':
        return JsonResponse({'ok': False, 'error': 'POST required'}, status=400)
    mode = (request.POST.get('mode') or '').strip()
    if mode == 'date':
        date_str = (request.POST.get('date') or '').strip()
        if not re.match(r'^\d{4}-\d{2}-\d{2}$', date_str):
            return JsonResponse({'ok': False,
                                 'error': 'Invalid date format (expected YYYY-MM-DD)'},
                                status=400)
        cmd = f'symbios-backup-delete.sh delete {shlex.quote(date_str)} --yes'
        target = date_str
    elif mode == 'all':
        if (request.POST.get('confirm') or '').strip() != 'DELETE':
            return JsonResponse({'ok': False, 'error': 'Type DELETE to confirm'},
                                status=400)
        cmd = 'symbios-backup-delete.sh all --yes'
        target = 'all snapshots'
    else:
        return JsonResponse({'ok': False, 'error': 'Invalid delete mode'}, status=400)

    from .utils.jobs import create_job
    job_id = create_job(cmd, timeout=3600)
    return JsonResponse({
        'ok': True,
        'job': job_id,
        'title': f'Deleting {target}...',
        'message': 'Snapshot deletion started.',
        'command': cmd,
    })


@login_required
def settings_backup_find_files(request):
    """AJAX POST - search a restic snapshot for files matching a pattern."""
    if request.method != 'POST':
        return JsonResponse({'ok': False, 'error': 'POST required'}, status=400)
    date_str = (request.POST.get('date') or '').strip()
    pattern = (request.POST.get('pattern') or '').strip()
    if not re.match(r'^\d{4}-\d{2}-\d{2}$', date_str):
        return JsonResponse({'ok': False, 'error': 'Invalid date format'}, status=400)
    if not pattern:
        return JsonResponse({'ok': False, 'error': 'Pattern is required'}, status=400)
    ok, stdout, stderr = run_command(
        f'symbios-restore.sh find {shlex.quote(date_str)} {shlex.quote(pattern)}',
        timeout=300)
    if not ok:
        return JsonResponse({'ok': False, 'error': (stderr or stdout).strip()[:500]})
    # The script emits a JSON object on success; fall back to plain lines.
    try:
        parsed = json.loads(stdout)
        if isinstance(parsed, dict):
            return JsonResponse(parsed)
    except (json.JSONDecodeError, ValueError):
        pass
    matches = [line for line in stdout.splitlines() if line.strip()]
    return JsonResponse({'ok': True, 'matches': matches})


@login_required
def settings_backup_list_snapshot(request):
    """AJAX POST - list a directory inside a restic snapshot."""
    if request.method != 'POST':
        return JsonResponse({'ok': False, 'error': 'POST required'}, status=400)
    date_str = (request.POST.get('date') or '').strip()
    path = (request.POST.get('path') or '/').strip() or '/'
    if not re.match(r'^\d{4}-\d{2}-\d{2}$', date_str):
        return JsonResponse({'ok': False, 'error': 'Invalid date format'}, status=400)
    ok, stdout, stderr = run_command(
        f'symbios-restore.sh ls {shlex.quote(date_str)} {shlex.quote(path)}',
        timeout=300)
    return JsonResponse({'ok': ok, 'output': stdout, 'error': stderr})


@login_required
def settings_backup_restore_file(request):
    """AJAX POST - restore a single file/directory from a restic snapshot."""
    if request.method != 'POST':
        return JsonResponse({'ok': False, 'error': 'POST required'}, status=400)
    date_str = (request.POST.get('date') or '').strip()
    file_path = (request.POST.get('file') or '').strip()
    target = (request.POST.get('target') or '').strip()
    to_original = request.POST.get('to_original') == '1'
    if not re.match(r'^\d{4}-\d{2}-\d{2}$', date_str):
        return JsonResponse({'ok': False, 'error': 'Invalid date format'}, status=400)
    if not file_path:
        return JsonResponse({'ok': False, 'error': 'File path is required'}, status=400)
    cmd = (f'symbios-restore.sh restore {shlex.quote(date_str)} --file '
           f'{shlex.quote(file_path)}')
    if target:
        cmd += f' --target {shlex.quote(target)}'
    elif to_original:
        cmd += ' --to-original'
    cmd += ' --yes'
    from .utils.jobs import create_job
    job_id = create_job(cmd, timeout=3600)
    return JsonResponse({
        'ok': True,
        'job': job_id,
        'title': 'Restoring file...',
        'message': f'Restoring {file_path} from {date_str}.',
        'command': cmd,
    })


# ---------------------------------------------------------------------------
# Data Disk - move /symbios data root to a separate disk
# ---------------------------------------------------------------------------

# Host scripts are called by bare name: symbios-exec.sh puts git_root/scripts
# on PATH, and these only ever run post-boot with /symbios mounted - so
# unlike boot helpers they need no copy below /usr/local/sbin.
_DATA_PART_SCRIPT = 'symbios-data-partition.sh'
_MEDIA_PART_SCRIPT = 'symbios-media-partition.sh'


def _volume_script(request):
    """Partition script for the requested volume (data/media).

    Device-level pages (list/raid/luks/locate/wipe) always use the data
    script; volume actions (status/setup/adopt/unlock/lock/...) route by
    the `volume` parameter (GET or POST, default data)."""
    volume = (request.POST.get('volume') or request.GET.get('volume') or 'data').strip()
    if volume == 'media':
        return _MEDIA_PART_SCRIPT
    return _DATA_PART_SCRIPT


@login_required
def settings_disk(request):
    config = _get_inventory_config()
    vars_ = config.get('all', {}).get('vars', {})
    badge = get_page_badge('disk', vars_)
    return render(request, 'main/settings_disk.html', {
        'vars': vars_,
        'page_key': 'disk',
        'page_icon': 'bi-device-hdd',
        'page_title': 'Data Disk',
        'page_explain': PAGE_EXPLAIN['disk'],
        'page_status': badge[0],
        'page_status_label': badge[1],
        'page_status_text': badge[2],
    })


@login_required
def settings_disk_list(request):
    """AJAX GET - list block devices via shell script.

    Merges /dev/disk/by-id names (unique even for identical models)
    into every node by device path, and the healthcheck verdict (failing or
    warning disk) into the physical disk nodes. The RAID pages index the
    same answer, so a flagged disk marks every member that lives on it."""
    ok, stdout, stderr = run_command(
        f'{_DATA_PART_SCRIPT} list', timeout=10)
    if not ok:
        return JsonResponse({'ok': False, 'error': stderr or 'lsblk failed'})
    byid = {}
    ok_b, stdout_b, _ = run_command(
        f'{_DATA_PART_SCRIPT} byid', timeout=10)
    if ok_b:
        try:
            byid = json.loads(stdout_b).get('byid', {})
        except (json.JSONDecodeError, AttributeError):
            byid = {}
    try:
        data = json.loads(stdout)
        devices = data.get('blockdevices', [])
        filtered = [_describe_block(dev, byid) for dev in devices]
        _attach_disk_health(filtered, _disk_health())
        return JsonResponse({'ok': True, 'devices': filtered})
    except json.JSONDecodeError as e:
        return JsonResponse({'ok': False, 'error': f'Failed to parse lsblk: {e}'})


def _disk_health():
    """Read the healthcheck verdict per disk (runchecks/disk-health.json).

    Returns (by_serial, by_path). The disk check writes one entry per disk
    with at least one alert, keyed by serial and by device path. An absent or
    unreadable file means "no flagged disks" - the healthcheck has simply not
    run yet."""
    path = os.path.join(os.path.dirname(CONFIG_PATH), 'runchecks',
                        'disk-health.json')
    try:
        with open(path) as f:
            data = json.load(f)
    except (OSError, ValueError):
        return {}, {}
    by_serial = {}
    by_path = {}
    for dev in data.get('devices') or []:
        if not isinstance(dev, dict):
            continue
        entry = {
            'severity': dev.get('severity') or 'warn',
            'alerts': dev.get('alerts') or [],
            'snoozed': bool(dev.get('snoozed')),
        }
        if dev.get('serial'):
            by_serial[str(dev['serial'])] = entry
        if dev.get('device'):
            by_path[str(dev['device'])] = entry
    return by_serial, by_path


def _attach_disk_health(items, health):
    """Attach the health entry to every disk node it belongs to (recursive).

    A node with a serial is matched by serial only: the verdict belongs to
    that physical disk, and the kernel name is reused after a swap, so a path
    match would put the old disk's alerts on its replacement. The path is the
    fallback for nodes whose serial is unreadable (some USB bridges)."""
    by_serial, by_path = health
    if not by_serial and not by_path:
        return
    for item in items:
        serial = str(item.get('serial') or '')
        entry = by_serial.get(serial) if serial else \
            by_path.get(item.get('path') or '')
        if entry:
            item['health'] = entry
        _attach_disk_health(item.get('children') or [], health)


@login_required
def settings_disk_raid(request):
    """AJAX GET - list RAID arrays (btrfs + mdadm) and active swaps."""
    ok, stdout, stderr = run_command(
        f'{_DATA_PART_SCRIPT} raid', timeout=30)
    if not ok:
        return JsonResponse({'ok': False, 'error': stderr or 'raid scan failed'})
    try:
        return JsonResponse(json.loads(stdout))
    except json.JSONDecodeError as e:
        return JsonResponse({'ok': False, 'error': f'Failed to parse raid info: {e}'})


def _describe_block(dev, byid=None):
    """Build a flat description dict for a block device (recursive for children)."""
    byid = byid or {}
    name = dev.get('name', '')
    dtype = dev.get('type', '')
    # Device-mapper nodes are reported by their mapper name (symbios-media-1),
    # not by a kernel name - the real path is /dev/mapper/<name> and a /dev
    # symlink does not exist. RAID member paths, lock targets and the adopt
    # list match on this exact path.
    path = '/dev/mapper/' + name if dtype in ('crypt', 'dm') else '/dev/' + name
    item = {
        'name': name,
        'path': path,
        'size': dev.get('size', ''),
        'type': dtype,
        'fstype': dev.get('fstype') or '',
        'mountpoint': dev.get('mountpoint') or '',
        'model': (dev.get('model') or '').strip(),
        'uuid': dev.get('uuid') or '',
        'label': (dev.get('label') or '').strip(),
        'tran': dev.get('tran') or '',
        'rm': dev.get('rm', False),
        'serial': (dev.get('serial') or '').strip(),
        'byid': byid.get(path) or byid.get('/dev/' + name, ''),
        'children': [],
    }
    for child in dev.get('children', []) or []:
        item['children'].append(_describe_block(child, byid))
    return item


@login_required
def settings_disk_status(request):
    """AJAX GET - check /symbios (or /symbios/media with ?volume=media) mount and LUKS status."""
    script = _volume_script(request)
    ok, stdout, stderr = run_command(
        f'{script} status', timeout=15)
    if not ok:
        return JsonResponse({
            'ok': False, 'error': stderr or 'status check failed',
            'data_device': '', 'data_fstype': '', 'data_size': '',
            'data_used': '', 'data_avail': '',
            'luks_name': '', 'luks_device': '',
            'luks_open': False, 'needs_unlock': False,
        })
    try:
        data = json.loads(stdout)
        return JsonResponse(data)
    except json.JSONDecodeError:
        return JsonResponse({
            'ok': False, 'error': f'Invalid JSON from script: {stdout[:500]}',
            'data_device': '', 'data_fstype': '', 'data_size': '',
            'data_used': '', 'data_avail': '',
            'luks_name': '', 'luks_device': '',
            'luks_open': False, 'needs_unlock': False,
        })


@login_required
def settings_disk_setup(request):
    """AJAX POST - format, optionally encrypt, and migrate a volume.
    `volume` selects data (/symbios, reboot) or media (/symbios/media, no reboot)."""
    if request.method != 'POST':
        return JsonResponse({'ok': False, 'error': 'POST required'})

    script = _volume_script(request)
    is_media = script == _MEDIA_PART_SCRIPT
    target = '/symbios/media' if is_media else '/symbios'
    device = request.POST.get('device', '').strip()
    encrypt = 'yes' if request.POST.get('encrypt', 'no') == 'yes' else 'no'
    password = request.POST.get('password', '').strip()

    if not device:
        return JsonResponse({'ok': False, 'error': 'No device selected'})
    # Device names reach a root host command: allow block device paths only.
    if not re.match(r'^/dev/[A-Za-z0-9/_.-]+$', device):
        return JsonResponse({'ok': False, 'error': 'Invalid device path'})
    if encrypt == 'yes' and not password:
        return JsonResponse({'ok': False, 'error': 'Password required for LUKS encryption'})

    f_pw_file = None
    if encrypt == 'yes':
        f_pw_file = f_write_secret('luks-passphrase', password)
        cmd_parts = [f'{script} setup', shlex.quote(device), encrypt,
                     shlex.quote(f_pw_file)]
    else:
        cmd_parts = [f'{script} setup', shlex.quote(device), encrypt]
    cmd = ' '.join(cmd_parts)

    is_ajax = is_ajax_request(request)
    if is_ajax:
        from .utils.jobs import create_job
        job_id = create_job(cmd, timeout=600)
        return JsonResponse({'ok': True, 'job': job_id,
                             'title': f'Migrating {target} to new disk...',
                             'message': f'Setting up {device} as {target}.',
                             'command': cmd,
                             'reboot_expected': not is_media})

    # Fallback: synchronous execution
    ok, stdout, stderr = run_command(cmd, timeout=600)
    output = stdout
    if stderr:
        output = output + '\n' + stderr

    try:
        data = json.loads(output)
        return JsonResponse(data)
    except json.JSONDecodeError:
        if ok:
            return JsonResponse({'ok': True, 'message': 'Disk setup complete.'})
        return JsonResponse({'ok': False, 'error': f'Setup failed:\n{output[-2000:]}'})


@login_required
def settings_disk_rollback(request):
    """AJAX POST - rollback last volume migration via exec modal."""
    if request.method != 'POST':
        return JsonResponse({'ok': False, 'error': 'POST required'})

    script = _volume_script(request)
    cmd = f'{script} rollback'

    is_ajax = is_ajax_request(request)
    if is_ajax:
        from .utils.jobs import create_job
        job_id = create_job(cmd, timeout=300)
        return JsonResponse({'ok': True, 'job': job_id,
                             'title': 'Rolling back /symbios migration...',
                             'message': 'Restoring original /symbios location.',
                             'command': cmd})

    ok, stdout, stderr = run_command(cmd, timeout=300)
    output = stdout
    if stderr:
        output = output + '\n' + stderr
    try:
        data = json.loads(output)
        return JsonResponse(data)
    except json.JSONDecodeError:
        if ok:
            return JsonResponse({'ok': True, 'message': 'Rollback complete.'})
        return JsonResponse({'ok': False, 'error': f'Rollback failed:\n{output[-2000:]}'})


@login_required
def settings_disk_umount(request):
    """AJAX POST - unmount and close a LUKS volume."""
    if request.method != 'POST':
        return JsonResponse({'ok': False, 'error': 'POST required'})

    script = _volume_script(request)
    cmd = f'{script} umount'
    is_ajax = is_ajax_request(request)
    if is_ajax:
        from .utils.jobs import create_job
        job_id = create_job(cmd, timeout=300)
        return JsonResponse({'ok': True, 'job': job_id,
                             'title': 'Unmounting /symbios...',
                             'message': '/symbios unmounted and LUKS volume closed.',
                             'command': cmd})

    ok, stdout, stderr = run_command(cmd, timeout=30)
    try:
        data = json.loads(stdout)
        return JsonResponse(data)
    except json.JSONDecodeError:
        return JsonResponse({'ok': True, 'message': '/symbios unmounted and LUKS volume closed.'})


@login_required
def settings_disk_change_password(request):
    """AJAX POST - change LUKS passphrase for an encrypted device."""
    if request.method != 'POST':
        return JsonResponse({'ok': False, 'error': 'POST required'})

    script = _volume_script(request)
    current_password = request.POST.get('current_password', '').strip()
    new_password = request.POST.get('new_password', '').strip()

    if not current_password:
        return JsonResponse({'ok': False, 'error': 'Current password is required'})
    if not new_password:
        return JsonResponse({'ok': False, 'error': 'New password is required'})
    if current_password == new_password:
        return JsonResponse({'ok': False, 'error': 'New password must differ from current password'})

    f_old_pw = f_write_secret('luks-current-password', current_password)
    f_new_pw = f_write_secret('luks-new-password', new_password)
    cmd_parts = [
        f'{script} change-password',
        f_old_pw,
        f_new_pw,
    ]
    cmd = ' '.join(cmd_parts)

    is_ajax = is_ajax_request(request)
    if is_ajax:
        from .utils.jobs import create_job
        job_id = create_job(cmd, timeout=60)
        return JsonResponse({'ok': True, 'job': job_id,
                             'title': 'Changing LUKS passphrase...',
                             'message': 'Updating encryption key.',
                             'command': cmd})

    ok, stdout, stderr = run_command(cmd, timeout=60)
    output = stdout
    if stderr:
        output = output + '\n' + stderr
    try:
        data = json.loads(output)
        return JsonResponse(data)
    except json.JSONDecodeError:
        if ok:
            return JsonResponse({'ok': True, 'message': 'LUKS passphrase changed.'})
        return JsonResponse({'ok': False, 'error': f'Password change failed:\n{output[-2000:]}'})


@login_required
def settings_disk_luks(request):
    """AJAX GET - list LUKS devices with open state (for explicit unlock choice)."""
    script = _volume_script(request)
    ok, stdout, stderr = run_command(f'{script} luks', timeout=30)
    if not ok:
        return JsonResponse({'ok': False, 'error': stderr or 'luks scan failed'})
    try:
        return JsonResponse(json.loads(stdout))
    except json.JSONDecodeError as e:
        return JsonResponse({'ok': False, 'error': f'Failed to parse luks info: {e}'})


@login_required
def settings_disk_unlock(request):
    """AJAX POST - open a LUKS device for inspection (no mount, no format)."""
    if request.method != 'POST':
        return JsonResponse({'ok': False, 'error': 'POST required'})

    device = request.POST.get('device', '').strip()
    password = request.POST.get('password', '').strip()
    if not device or not device.startswith('/dev/'):
        return JsonResponse({'ok': False, 'error': 'Select a LUKS device first'})
    if not password:
        return JsonResponse({'ok': False, 'error': 'Passphrase is required'})

    f_pw_file = f_write_secret('luks-unlock', password)
    script = _volume_script(request)
    cmd = f'{script} unlock {shlex.quote(device)} {f_pw_file}'

    is_ajax = is_ajax_request(request)
    if is_ajax:
        from .utils.jobs import create_job
        job_id = create_job(cmd, timeout=120)
        return JsonResponse({'ok': True, 'job': job_id,
                             'title': f'Unlocking {device}...',
                             'message': f'Opening {device} for inspection (nothing is mounted).',
                             'command': cmd})

    ok, stdout, stderr = run_command(cmd, timeout=120)
    output = stdout
    if stderr:
        output = output + '\n' + stderr
    try:
        return JsonResponse(json.loads(output))
    except json.JSONDecodeError:
        if ok:
            return JsonResponse({'ok': True, 'message': 'LUKS volume opened.'})
        return JsonResponse({'ok': False, 'error': f'Unlock failed:\n{output[-2000:]}'})


@login_required
def settings_disk_lock(request):
    """AJAX POST - close an opened LUKS mapper again."""
    if request.method != 'POST':
        return JsonResponse({'ok': False, 'error': 'POST required'})

    target = request.POST.get('target', '').strip()
    if not target or not target.startswith('/dev/'):
        return JsonResponse({'ok': False, 'error': 'Invalid mapper or device'})

    cmd = f'{_volume_script(request)} lock {shlex.quote(target)}'
    is_ajax = is_ajax_request(request)
    if is_ajax:
        from .utils.jobs import create_job
        job_id = create_job(cmd, timeout=60)
        return JsonResponse({'ok': True, 'job': job_id,
                             'title': f'Locking {target}...',
                             'message': f'Closing {target}.',
                             'command': cmd})

    ok, stdout, stderr = run_command(cmd, timeout=60)
    output = stdout + ('\n' + stderr if stderr else '')
    try:
        return JsonResponse(json.loads(output))
    except json.JSONDecodeError:
        if ok:
            return JsonResponse({'ok': True, 'message': 'LUKS volume closed.'})
        return JsonResponse({'ok': False, 'error': f'Lock failed:\n{output[-2000:]}'})


@login_required
def settings_disk_locate(request):
    """AJAX POST - identify a disk by sustained reads (LED / sound)."""
    if request.method != 'POST':
        return JsonResponse({'ok': False, 'error': 'POST required'})

    device = request.POST.get('device', '').strip()
    seconds = request.POST.get('seconds', '30').strip()
    if not device or not device.startswith('/dev/'):
        return JsonResponse({'ok': False, 'error': 'Select a disk first'})
    if not seconds.isdigit():
        seconds = '30'

    cmd = f'{_DATA_PART_SCRIPT} locate {shlex.quote(device)} {shlex.quote(seconds)}'
    is_ajax = is_ajax_request(request)
    if is_ajax:
        from .utils.jobs import create_job
        job_id = create_job(cmd, timeout=300)
        return JsonResponse({'ok': True, 'job': job_id,
                             'title': f'Locating {device}...',
                             'message': f'Reading {device} - watch the LED or listen.',
                             'command': cmd})

    ok, stdout, stderr = run_command(cmd, timeout=300)
    output = stdout + ('\n' + stderr if stderr else '')
    try:
        return JsonResponse(json.loads(output))
    except json.JSONDecodeError:
        if ok:
            return JsonResponse({'ok': True, 'message': 'Locate read finished.'})
        return JsonResponse({'ok': False, 'error': f'Locate failed:\n{output[-2000:]}'})


@login_required
def settings_disk_wipe(request):
    """AJAX POST - erase a disk/partition for reuse (exec modal job).

    RAID members and LUKS holders are allowed on purpose; the running
    system, mounted filesystems and active swap are refused server-side.
    A mounted disk (leftovers of an earlier life, often auto-mounted by
    udisks) only passes with the explicit `unmount` consent, which makes
    the script release its mounts first. Full modes take hours on TB disks
    (timeout 24h, dd status=progress streams live output)."""
    if request.method != 'POST':
        return JsonResponse({'ok': False, 'error': 'POST required'})

    device = request.POST.get('device', '').strip()
    mode = request.POST.get('mode', '').strip()
    unmount = request.POST.get('unmount', 'no') == 'yes'

    if not device or not device.startswith('/dev/'):
        return JsonResponse({'ok': False, 'error': 'Select a disk first'})
    if mode not in ('quick', 'zero', 'random'):
        return JsonResponse({'ok': False, 'error': 'Invalid wipe mode'})

    cmd = f'{_DATA_PART_SCRIPT} wipe {shlex.quote(device)} {shlex.quote(mode)}'
    if unmount:
        cmd += ' --unmount'
    is_ajax = is_ajax_request(request)
    if is_ajax:
        from .utils.jobs import create_job
        job_id = create_job(cmd, timeout=86400)
        return JsonResponse({'ok': True, 'job': job_id,
                             'title': f'Wiping {device} ({mode})...',
                             'message': f'Erasing {device} - all data on it is destroyed.',
                             'command': cmd})

    ok, stdout, stderr = run_command(cmd, timeout=86400)
    output = stdout + ('\n' + stderr if stderr else '')
    try:
        return JsonResponse(json.loads(output))
    except json.JSONDecodeError:
        if ok:
            return JsonResponse({'ok': True, 'message': f'{device} wiped.'})
        return JsonResponse({'ok': False, 'error': f'Wipe failed:\n{output[-2000:]}'})


@login_required
def settings_disk_adopt(request):
    """AJAX POST - adopt an existing partition/mapper as /symbios (no format)."""
    if request.method != 'POST':
        return JsonResponse({'ok': False, 'error': 'POST required'})

    device = request.POST.get('device', '').strip()
    copy = 'yes' if request.POST.get('copy', 'no') == 'yes' else 'no'
    check_only = request.POST.get('check_only', '') == '1'

    if not device:
        return JsonResponse({'ok': False, 'error': 'No device selected'})
    # Device names reach a root host command: allow block device paths only.
    if not re.match(r'^/dev/[A-Za-z0-9/_.-]+$', device):
        return JsonResponse({'ok': False, 'error': 'Invalid device path'})

    script = _volume_script(request)
    is_media = script == _MEDIA_PART_SCRIPT
    target = '/symbios/media' if is_media else '/symbios'
    cmd_parts = [f'{script} adopt', shlex.quote(device)]
    if copy == 'yes':
        cmd_parts.append('--copy')
    if check_only:
        cmd_parts.append('--check')
    cmd = ' '.join(cmd_parts)

    if check_only:
        ok, stdout, stderr = run_command(cmd, timeout=60)
        output = stdout + ('\n' + stderr if stderr else '')
        try:
            return JsonResponse(json.loads(output))
        except json.JSONDecodeError:
            if ok:
                return JsonResponse({'ok': True, 'message': 'Adopt check passed.'})
            return JsonResponse({'ok': False, 'error': f'Adopt check failed:\n{output[-2000:]}'})

    is_ajax = is_ajax_request(request)
    if is_ajax:
        from .utils.jobs import create_job
        job_id = create_job(cmd, timeout=900)
        return JsonResponse({'ok': True, 'job': job_id,
                             'title': f'Adopting existing disk as {target}...',
                             'message': f'Switching {target} to {device} without formatting.',
                             'command': cmd,
                             # --copy migrates the data and reboots to
                             # finalize (same as setup); a plain adopt
                             # only switches the mount.
                             'reboot_expected': copy == 'yes' and not is_media})

    ok, stdout, stderr = run_command(cmd, timeout=900)
    output = stdout
    if stderr:
        output = output + '\n' + stderr
    try:
        return JsonResponse(json.loads(output))
    except json.JSONDecodeError:
        if ok:
            return JsonResponse({'ok': True, 'message': 'Adopt complete.'})
        return JsonResponse({'ok': False, 'error': f'Adopt failed:\n{output[-2000:]}'})


@login_required
def settings_disk_prepare_member(request):
    """AJAX POST - prepare a whole disk as an encrypted media member.

    The members of a multi-device media volume are one LUKS container each,
    so a replacement disk needs the header and the boot keyfile before
    btrfs can take it over. The new mapper holds no filesystem and appears
    as a replace target on the btrfs page."""
    if request.method != 'POST':
        return JsonResponse({'ok': False, 'error': 'POST required'})

    device = request.POST.get('device', '').strip()
    force = request.POST.get('force', 'no') == 'yes'

    if not device:
        return JsonResponse({'ok': False, 'error': 'No device selected'})
    # Device names reach a root host command: allow block device paths only.
    if not re.match(r'^/dev/[A-Za-z0-9/_.-]+$', device):
        return JsonResponse({'ok': False, 'error': 'Invalid device path'})

    volume = request.POST.get('volume', 'media').strip().lower()
    if volume not in ('media', 'data'):
        volume = 'media'
    cmd = f'{_MEDIA_PART_SCRIPT} prepare-member {shlex.quote(device)}'
    if force:
        cmd += ' --force'
    cmd += f' --volume={shlex.quote(volume)}'

    is_ajax = is_ajax_request(request)
    if is_ajax:
        from .utils.jobs import create_job
        job_id = create_job(cmd, timeout=900)
        return JsonResponse({'ok': True, 'job': job_id,
                             'title': f'Preparing {device} as media member...',
                             'message': f'Formatting {device} as LUKS and opening it '
                                        f'as a new media member.',
                             'command': cmd})

    ok, stdout, stderr = run_command(cmd, timeout=900)
    output = stdout + ('\n' + stderr if stderr else '')
    try:
        return JsonResponse(json.loads(output))
    except json.JSONDecodeError:
        if ok:
            return JsonResponse({'ok': True, 'message': 'Member prepared.'})
        return JsonResponse({'ok': False, 'error': f'Prepare failed:\n{output[-2000:]}'})


_RAID_MD_SCRIPT = 'symbios-raid-md.sh'
_RAID_BTRFS_SCRIPT = 'symbios-raid-btrfs.sh'


def _raid_page(request, page_key, script):
    config = _get_inventory_config()
    vars_ = config.get('all', {}).get('vars', {})
    badge = get_page_badge(page_key, vars_)
    template = f'main/settings_{page_key.replace("-", "_")}.html'
    titles = {'raid-md': ('RAID (mdadm)', 'bi-hdd-stack'),
              'raid-btrfs': ('RAID (btrfs)', 'bi-hdd-stack-fill')}
    title, icon = titles.get(page_key, ('RAID', 'bi-hdd-stack'))
    return render(request, template, {
        'vars': vars_,
        'page_key': page_key,
        'page_icon': icon,
        'page_title': title,
        'page_explain': PAGE_EXPLAIN.get(page_key, ''),
        'page_status': badge[0],
        'page_status_label': badge[1],
        'page_status_text': badge[2],
        'raid_script': script,
    })


@login_required
def settings_raid_md(request):
    """RAID page for mdadm arrays (incl. RAID5)."""
    return _raid_page(request, 'raid-md', _RAID_MD_SCRIPT)


@login_required
def settings_raid_btrfs(request):
    """RAID page for btrfs multi-device filesystems."""
    return _raid_page(request, 'raid-btrfs', _RAID_BTRFS_SCRIPT)


@login_required
def settings_disk_tools(request):
    """Disk tools page: wipe, locate, LUKS unlock/lock for inspection."""
    config = _get_inventory_config()
    vars_ = config.get('all', {}).get('vars', {})
    badge = get_page_badge('disk-tools', vars_)
    return render(request, 'main/settings_disk_tools.html', {
        'vars': vars_,
        'page_key': 'disk-tools',
        'page_icon': 'bi-tools',
        'page_title': 'Disk Tools',
        'page_explain': PAGE_EXPLAIN.get('disk-tools', ''),
        'page_status': badge[0],
        'page_status_label': badge[1],
        'page_status_text': badge[2],
    })


@login_required
def settings_raid_md_status(request):
    """AJAX GET - mdadm arrays as JSON."""
    ok, stdout, stderr = run_command(f'{_RAID_MD_SCRIPT} status', timeout=30)
    if not ok:
        return JsonResponse({'ok': False, 'error': stderr or 'mdadm status failed'})
    try:
        return JsonResponse(json.loads(stdout))
    except json.JSONDecodeError as e:
        return JsonResponse({'ok': False, 'error': f'Failed to parse mdadm status: {e}'})


@login_required
def settings_raid_btrfs_status(request):
    """AJAX GET - btrfs filesystems as JSON."""
    ok, stdout, stderr = run_command(f'{_RAID_BTRFS_SCRIPT} status', timeout=30)
    if not ok:
        return JsonResponse({'ok': False, 'error': stderr or 'btrfs status failed'})
    try:
        return JsonResponse(json.loads(stdout))
    except json.JSONDecodeError as e:
        return JsonResponse({'ok': False, 'error': f'Failed to parse btrfs status: {e}'})


@login_required
def settings_raid_action(request, kind):
    """AJAX POST - run a RAID op as an exec-modal job (mdadm or btrfs)."""
    if request.method != 'POST':
        return JsonResponse({'ok': False, 'error': 'POST required'})
    script = _RAID_MD_SCRIPT if kind == 'md' else _RAID_BTRFS_SCRIPT
    action = request.POST.get('action', '').strip()
    allowed = {'replace', 'add', 'remove', 'grow', 'create',
               'scrub', 'balance'}
    if action not in allowed:
        return JsonResponse({'ok': False, 'error': 'Invalid action'})
    # btrfs create: target level dev1 dev2 [--encrypt --password-file=...]
    if action == 'create' and kind == 'btrfs':
        target = request.POST.get('target', '').strip()
        level = request.POST.get('level', 'raid1').strip()
        devs = []
        for val in request.POST.getlist('devices'):
            for part in re.split(r'[,\s]+', val.strip()):
                if part.startswith('/dev/'):
                    devs.append(part)
        if target not in ('data', 'media'):
            return JsonResponse({'ok': False, 'error': 'Invalid target'})
        if level != 'raid1' or len(devs) != 2:
            return JsonResponse({'ok': False, 'error': 'Select exactly 2 disks for RAID1'})
        if devs[0] == devs[1]:
            return JsonResponse({'ok': False, 'error': 'Two different disks are required'})
        encrypt = request.POST.get('encrypt') == 'yes'
        args = [shlex.quote(target), shlex.quote(level), shlex.quote(devs[0]), shlex.quote(devs[1])]
        pw_file = ''
        if encrypt:
            pw = request.POST.get('password', '')
            if not pw:
                return JsonResponse({'ok': False, 'error': 'Passphrase required for encrypted create'})
            pw_file = f_write_secret(pw)
            args += ['--encrypt', f'--password-file={shlex.quote(pw_file)}']
        cmd = ' '.join([script, action] + args)
    else:
        # Order matters: scripts take positional args
        # (e.g. md create <level> <dev...>, replace <array> <old> <new>).
        args = []
        # Multi-select posts several `devices` values - collect them all, last.
        extra_devices = []
        for val in request.POST.getlist('devices'):
            for part in re.split(r'[,\s]+', val.strip()):
                if part.startswith('/dev/'):
                    extra_devices.append(shlex.quote(part))
        for key in ('array', 'mountpoint', 'level', 'op',
                    'old', 'new', 'device', 'seconds', 'target'):
            val = request.POST.get(key, '').strip()
            if not val:
                continue
            if key in ('array', 'mountpoint', 'old', 'new', 'device'):
                # `old` additionally accepts a bare devid: the source of a
                # replace whose disk is already gone has no path left.
                if not val.startswith('/') and not (key == 'old' and val.isdigit()):
                    return JsonResponse({'ok': False, 'error': f'Invalid path: {val}'})
                args.append(shlex.quote(val))
            else:
                args.append(shlex.quote(val))
        args.extend(extra_devices)
        cmd = ' '.join([script, action] + args)
    is_ajax = is_ajax_request(request)
    if is_ajax:
        from .utils.jobs import create_job
        job_id = create_job(cmd, timeout=86400)
        return JsonResponse({'ok': True, 'job': job_id,
                             'title': f'RAID {action} running...',
                             'message': f'Running: {action}',
                             'command': cmd})
    ok, stdout, stderr = run_command(cmd, timeout=86400)
    output = stdout + ('\n' + stderr if stderr else '')
    try:
        return JsonResponse(json.loads(output))
    except json.JSONDecodeError:
        if ok:
            return JsonResponse({'ok': True, 'message': f'RAID {action} complete.'})
        return JsonResponse({'ok': False, 'error': f'RAID {action} failed:\n{output[-2000:]}'})


# ---------------------------------------------------------------------------
# Playbooks management
# ---------------------------------------------------------------------------

USER_PLAYBOOKS_DIR = "/config/user-playbooks"


def _ensure_user_playbooks_dir():
    os.makedirs(USER_PLAYBOOKS_DIR, exist_ok=True)


def _safe_playbook_name(name):
    """Sanitize a playbook filename: only allow [a-z0-9_-] and require .yml."""
    name = os.path.basename(name)
    name = re.sub(r'[^a-z0-9_\-\.]', '-', name.lower())
    if not name.endswith('.yml'):
        name = name.rsplit('.', 1)[0] + '.yml'
    return name


@login_required
def settings_playbooks(request):
    """Show list of user-uploaded playbooks with upload form."""
    from .playbook_catalog import parse_docs, get_catalog
    from .views_services import _sidebar_context
    _ensure_user_playbooks_dir()
    files = sorted(f for f in os.listdir(USER_PLAYBOOKS_DIR)
                   if f.endswith('.yml') and f != 'inventory.yml')
    playbooks = []
    for fn in files:
        path = os.path.join(USER_PLAYBOOKS_DIR, fn)
        docs = parse_docs(path)
        playbooks.append({
            'filename': fn,
            'title': (docs or {}).get('short_description', fn[:-4]) if docs else fn[:-4],
            'has_docs': docs is not None,
        })
    playbooks_md = ''
    docs_path = os.path.join(os.path.dirname(__file__), 'docs', 'playbooks.md')
    try:
        with open(docs_path) as fh:
            playbooks_md = fh.read()
    except FileNotFoundError:
        pass
    all_catalog = get_catalog()
    return render(request, 'main/settings_playbooks.html', {
        'playbooks': playbooks,
        'playbooks_md': playbooks_md,
        **_sidebar_context(all_catalog),
    })


@login_required
def settings_playbooks_upload(request):
    """AJAX POST - upload one or more .yml playbook files."""
    if request.method != 'POST':
        return JsonResponse({'ok': False, 'error': 'POST required'})
    _ensure_user_playbooks_dir()
    uploaded = request.FILES.getlist('playbooks')
    if not uploaded:
        return JsonResponse({'ok': False, 'error': 'No files provided'})
    saved = []
    errors = []
    for f in uploaded:
        fn = _safe_playbook_name(f.name)
        if fn in ('inventory.yml', 'traefik-static.yml'):
            errors.append(f'{fn}: reserved filename')
            continue
        dest = os.path.join(USER_PLAYBOOKS_DIR, fn)
        try:
            with open(dest, 'wb') as out:
                for chunk in f.chunks():
                    out.write(chunk)
            saved.append(fn)
        except Exception as e:
            errors.append(f'{fn}: {e}')
    # Invalidate catalog cache so new playbooks appear immediately
    from .playbook_catalog import get_catalog
    get_catalog(force=True)
    return JsonResponse({'ok': True, 'saved': saved, 'errors': errors})


@login_required
def settings_playbooks_delete(request):
    """AJAX POST - delete a user-uploaded playbook."""
    if request.method != 'POST':
        return JsonResponse({'ok': False, 'error': 'POST required'})
    fn = _safe_playbook_name(request.POST.get('filename', ''))
    path = os.path.join(USER_PLAYBOOKS_DIR, fn)
    if not os.path.isfile(path):
        return JsonResponse({'ok': False, 'error': 'File not found'})
    os.remove(path)
    from .playbook_catalog import get_catalog
    get_catalog(force=True)
    return JsonResponse({'ok': True, 'message': f'Deleted {fn}'})


# ---------------------------------------------------------------------------
# Updates - manual update triggers and automatic-update status
# ---------------------------------------------------------------------------

# Manual actions offered on the Updates page: action name -> (host command,
# exec-modal title, success message). All commands are idempotent SymbiOS
# scripts that live in scripts/ (deployed to PATH on the host).
UPDATE_ACTIONS = {
    'update_all': ('autoupdate.sh',
                   'Running all updates...',
                   'Full update started.'),
    'update_debian': ('autoupdate.sh debian',
                      'Updating the operating system...',
                      'Operating system update started.'),
    'update_docker': ('autoupdate.sh docker',
                      'Updating apps (Docker)...',
                      'App update started.'),
    'update_symbios': ('symbios-update.sh',
                       'Updating the SymbiOS platform...',
                       'SymbiOS platform update started.'),
    'check_symbios': ('symbios-update.sh --dry-run',
                      'Checking for SymbiOS updates...',
                      'Update check started (nothing is changed).'),
}


def _maintenance_schedule():
    """Read the daily maintenance cron time from the host, or None."""
    try:
        ok, stdout, _ = run_command('cat /etc/cron.d/maintenance_local',
                                    timeout=10)
        if not ok:
            return None
        for line in stdout.splitlines():
            line = line.strip()
            if not line or line.startswith('#'):
                continue
            parts = line.split()
            # A daily "M H * * *" entry means the maintenance job is active
            if len(parts) >= 5 and parts[2:5] == ['*', '*', '*']:
                try:
                    minute, hour = int(parts[0]), int(parts[1])
                except ValueError:
                    break
                return f'{hour:02d}:{minute:02d}'
    except Exception:
        pass
    return None


def _updates_last_run():
    """Load the last autoupdate result written by autoupdate.sh (/log mount)."""
    try:
        with open('/log/autoupdate-last.json') as fh:
            data = json.load(fh)
    except Exception:
        return None
    # Turn the ISO timestamp into a human-readable string for the template
    raw = data.get('last_run') if isinstance(data, dict) else None
    if raw:
        try:
            from datetime import datetime
            dt = datetime.fromisoformat(raw)
            data['last_run_display'] = dt.strftime('%b %d, %Y %H:%M')
        except ValueError:
            data['last_run_display'] = raw
    return data


@login_required
def settings_updates(request):
    """Updates page - start updates via the exec overlay and show status."""
    if request.method == 'POST':
        is_ajax = is_ajax_request(request)
        action = request.POST.get('action', '')
        entry = UPDATE_ACTIONS.get(action)
        if not entry:
            msg = 'Unknown action.'
            if is_ajax:
                return JsonResponse({'ok': False, 'error': msg}, status=400)
            messages.error(request, msg)
            return redirect('settings_updates')
        cmd, title, message = entry

        # Updates run far longer than a web request: always start them as a
        # detached job whose live output streams into the exec modal.
        from .utils.jobs import create_job
        job_id = create_job(cmd, timeout=7200)
        if is_ajax:
            return JsonResponse({'ok': True, 'job': job_id,
                                 'title': title,
                                 'message': message,
                                 'command': cmd})
        messages.success(request, message)
        messages.info(request, title)
        return redirect('settings_updates')

    schedule = _maintenance_schedule()
    last_run = _updates_last_run()
    if schedule:
        badge = ('ok', 'Automatic daily',
                 f'Updates run automatically every day at {schedule}, after '
                 'the backup. Configure the window under Settings -> Maintenance.')
    else:
        badge = ('missing', 'Not configured',
                 'The maintenance playbook is not installed - please start '
                 'updates manually here or reinstall it.')
    return render(request, 'main/settings_updates.html', {
        'schedule': schedule,
        'last_run': last_run,
        'page_key': 'updates',
        'page_icon': 'bi-arrow-repeat',
        'page_title': 'Updates',
        'page_explain': PAGE_EXPLAIN.get('updates', ''),
        'page_status': badge[0],
        'page_status_label': badge[1],
        'page_status_text': badge[2],
    })


# ---------------------------------------------------------------------------
# Maintenance - one daily window for backup (first) and updates (second)
# ---------------------------------------------------------------------------

@login_required
def settings_maintenance(request):
    """Configure the maintenance time and start the whole sequence on demand."""
    from .utils.jobs import create_job

    config = _get_inventory_config()
    vars_ = (config.get('all') or {}).get('vars') or {}

    if request.method == 'POST':
        is_ajax = is_ajax_request(request)
        if request.POST.get('action') == 'run_now':
            cmd = 'symbios-maintenance.sh'
            job_id = create_job(cmd, timeout=7200)
            if is_ajax:
                return JsonResponse({'ok': True, 'job': job_id,
                                     'title': 'Running maintenance...',
                                     'message': 'Maintenance run started.',
                                     'command': cmd})
            messages.success(request, 'Maintenance run started.')
            return redirect('settings_maintenance')

        # The CLI owns validation and the inventory write; the view only
        # forwards the value and applies the resulting schedule in a job.
        new_time = (request.POST.get('maintenance_time') or '').strip()
        if not new_time:
            if is_ajax:
                return JsonResponse({'ok': False,
                                     'error': 'Please enter a time (HH:MM).'},
                                    status=400)
            messages.error(request, 'Please enter a time (HH:MM).')
            return redirect('settings_maintenance')
        # set validates, writes and applies in one job.
        cmd = ('symbios-settings-maintenance.sh set --time '
               + shlex.quote(new_time))
        message = 'Maintenance time saved.'
        if is_ajax:
            job_id = create_job(cmd, timeout=3600)
            return JsonResponse({'ok': True, 'job': job_id,
                                 'title': 'Applying maintenance settings...',
                                 'message': message, 'command': cmd})
        ok, stdout, stderr = run_command(cmd, timeout=3600)
        if not ok:
            messages.error(request, f'Error: {stderr or stdout}')
            return redirect('settings_maintenance')
        messages.success(request, 'Maintenance time saved and applied.')
        return redirect('settings_maintenance')

    schedule = _maintenance_schedule()
    if schedule:
        badge = ('ok', 'Automatic daily',
                 f'Backup (when enabled) and updates run every day at '
                 f'{schedule}, in that order. They can never overlap.')
    else:
        badge = ('missing', 'Not configured',
                 'The maintenance cron job is missing - reinstall '
                 'base-services/maintenance.yml.')
    return render(request, 'main/settings_maintenance.html', {
        'maintenance_time': str(vars_.get('maintenance_time') or '00:05'),
        'schedule': schedule,
        'backup_status': _backup_status(),
        'update_status': _updates_last_run(),
        'page_key': 'maintenance',
        'page_icon': 'bi-clock',
        'page_title': 'Maintenance',
        'page_explain': PAGE_EXPLAIN.get('maintenance', ''),
        'page_status': badge[0],
        'page_status_label': badge[1],
        'page_status_text': badge[2],
    })


# Editable standard media locations (see mediapaths.md). Missing
# directories are created by base-services/media.yml on apply; the shared
# media GID is fixed infrastructure and intentionally not editable here.
# CLI flags per media key for symbios-settings-media.sh (mirrors the
# script's field list; the view only forwards values, validation lives
# in the script).

