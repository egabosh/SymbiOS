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

"""Generically rendered settings pages (schema + get --json driven).

One view serves every slug in settings_registry.SETTINGS: GET fetches the
script's `schema` and `get --json` and renders settings_generic.html;
POST sends the full field object via `set --json-stdin` and chains the
registry reapply (if any). Secrets submitted empty are omitted (keep
stored); secrets never travel as argv. Follows the exec-modal dual-mode
pattern (AJAX job/redirect JSON, fallback messages + redirect).
"""

import json
import shlex

from django.contrib import messages
from django.http import JsonResponse
from django.shortcuts import redirect, render

from .decorators import login_required
from .settings_registry import SETTINGS
from .setup_status import PAGE_EXPLAIN, get_page_badge
from .utils.http import is_ajax_request
from .utils.jobs import create_job
from .utils.ssh_exec import run_command
from .views import _get_inventory_config


def _script(cmd, timeout=30, stdin_data=None):
    """Run a settings script command, return (ok, stdout, stderr)."""
    return run_command(cmd, timeout=timeout, stdin_data=stdin_data)


# Process-local caches: schemas and detect option lists never change at
# runtime (scripts change only via deploy, which restarts the container),
# so one SSH round-trip per worker process suffices. Values (get --json)
# are deliberately NOT cached - they must reflect the live state.
_SCHEMA_CACHE = {}
_DETECT_CACHE = {}


def _load_schema(entry):
    """Fetch and normalize the script schema (list of field dicts)."""
    cached = _SCHEMA_CACHE.get(entry['script'])
    if cached is not None:
        return [dict(f) for f in cached], None
    ok, stdout, stderr = _script('{} schema'.format(entry['script']),
                                 timeout=15)
    if not ok:
        return None, (stderr or stdout or 'Could not load schema.')
    try:
        schema = json.loads(stdout)
    except (ValueError, TypeError):
        return None, 'Invalid schema JSON from script.'
    if isinstance(schema, dict):
        schema = schema.get('fields', [])
    if not isinstance(schema, list):
        return None, 'Invalid schema shape from script.'
    fields = []
    for raw in schema:
        if not isinstance(raw, dict) or not raw.get('name'):
            continue
        fields.append({
            'name': raw['name'],
            'type': str(raw.get('type') or 'text').lower(),
            'label': raw.get('label') or raw['name'],
            'required': bool(raw.get('required')),
            'placeholder': raw.get('placeholder') or '',
            'pattern': raw.get('pattern') or '',
            'secret': bool(raw.get('secret')),
            'default': raw.get('default'),
            'options': _normalize_options(raw.get('options') or []),
            'detect': raw.get('detect') or '',
            'note': raw.get('note') or '',
            'group': str(raw.get('group') or ''),
            'help': str(raw.get('help') or ''),
        })
    _SCHEMA_CACHE[entry['script']] = [dict(f) for f in fields]
    return fields, None


def _normalize_options(options):
    """Schema options: strings or {value, label} dicts -> uniform list."""
    out = []
    for opt in options:
        if isinstance(opt, dict):
            out.append({'value': str(opt.get('value', '')),
                        'label': str(opt.get('label', opt.get('value', '')))})
        else:
            out.append({'value': str(opt), 'label': str(opt)})
    return out


def _build_groups(fields):
    """Group schema fields in declaration order, keeping required ones open."""
    groups = {}
    for field in fields:
        name = field['group'] or 'General'
        group = groups.setdefault(name, {
            'name': name, 'fields': [], 'open': False,
        })
        group['fields'].append(field)
        if field['required']:
            group['open'] = True
    return list(groups.values())


def _load_values(entry):
    """Fetch current values via get --json ({} when unavailable)."""
    ok, stdout, _stderr = _script('{} get --json'.format(entry['script']),
                                  timeout=15)
    if not ok or not stdout:
        return {}
    try:
        values = json.loads(stdout)
    except (ValueError, TypeError):
        return {}
    return values if isinstance(values, dict) else {}


def _resolve_detect(entry, field):
    """Resolve a select's detect subcommand to an option list (cached)."""
    if not field['detect']:
        return field['options']
    key = (entry['script'], field['detect'])
    if key in _DETECT_CACHE:
        return _DETECT_CACHE[key]
    ok, stdout, _stderr = _script('{} {}'.format(entry['script'],
                                                shlex.quote(field['detect'])),
                                  timeout=15)
    if not ok or not stdout:
        return field['options']
    options = [{'value': line, 'label': line}
               for line in (l.strip() for l in stdout.splitlines())
               if line]
    if not options:
        return field['options']
    _DETECT_CACHE[key] = options
    return options


@login_required
def settings_generic(request, slug):
    """Render and save one registry settings page."""
    entry = SETTINGS.get(slug)
    if entry is None:
        from django.shortcuts import Http404
        raise Http404('Unknown settings page: ' + slug)
    script = entry['script']

    if request.method == 'POST':
        return _save_generic(request, slug, entry, script)
    return _render_generic(request, slug, entry, script)


def _render_generic(request, slug, entry, script):
    config = _get_inventory_config()
    vars_ = config.get('all', {}).get('vars', {})
    fields, err = _load_schema(entry)
    if fields is None:
        fields = []
    values = _load_values(entry) if fields else {}
    for field in fields:
        name = field['name']
        if field['type'] == 'select' and field['detect']:
            field['options'] = _resolve_detect(entry, field)
        if field['secret']:
            # Secrets never come back; show only whether one is stored.
            field['value'] = ''
            field['secret_set'] = bool(values.get(name + '_set'))
        else:
            value = values.get(name, '')
            if value is None:
                value = ''
            elif not isinstance(value, (str, bool)):
                value = json.dumps(value)
            field['value'] = value
    # Auto-discover (registry 'discover' entry): ask the server which model
    # it serves. An empty field gets pre-filled with the discovered name
    # (saved on the next Save); a filled field keeps the admin's value and
    # only gets the hint. Failures stay silent - the test button reports.
    discover = entry.get('discover')
    if not isinstance(discover, dict):
        discover = None
    discover_model = ''
    if discover:
        ok, stdout, _stderr = _script('{} discover'.format(entry['script']),
                                      timeout=30)
        if ok:
            discover_model = stdout.strip()
        if discover_model:
            target = discover.get('field', '')
            for field in fields:
                if field['name'] == target and not field['value']:
                    field['value'] = discover_model
                if field['name'] == target:
                    field['discover_hint'] = discover_model
    grouped = any(field['group'] for field in fields)
    groups = _build_groups(fields) if grouped else []
    badge = get_page_badge(entry.get('explain') or slug, vars_)
    tests = entry.get('tests') or []
    if isinstance(entry.get('test'), dict):
        # Backwards compatibility for single-test entries.
        tests = tests + [entry['test']]
    return render(request, 'main/settings_generic.html', {
        'slug': slug,
        'fields': fields,
        'grouped': grouped,
        'groups': groups,
        'tests': [{'endpoint': t.get('endpoint', ''),
                   'label': t.get('label') or 'Test connection'}
                  for t in tests if isinstance(t, dict)],
        'load_error': err,
        'vars': vars_,
        'page_key': slug,
        'page_icon': entry.get('icon', 'bi-gear'),
        'page_title': entry.get('title', slug),
        'page_explain': PAGE_EXPLAIN.get(entry.get('explain') or slug, ''),
        'page_status': badge[0],
        'page_status_label': badge[1],
        'page_status_text': badge[2],
    })


def _is_unchanged(field, posted, old_values):
    """True when a posted value already matches the stored state.

    Missing keys count as their schema default, so first saves of
    default-valued fields are no-ops instead of key-adding writes.
    Anything doubtful returns False (write + reapply, the safe side).
    """
    name = field['name']
    if name in old_values:
        old = old_values[name]
        if old is None:
            # A stored null reads as the empty value of the posted type.
            old = '' if isinstance(posted, str) else False
        return posted == old
    default = field.get('default')
    if isinstance(default, bool):
        return bool(posted) is bool(default)
    return posted == default


def _save_generic(request, slug, entry, script):
    is_ajax = is_ajax_request(request)
    # Setup-assistant flow (?setup=1): saves return to /setup/ instead
    # of the settings page (same convention as the dedicated DNS view).
    in_setup = 'setup' in request.GET
    fields, err = _load_schema(entry)
    if fields is None:
        if is_ajax:
            return JsonResponse({'ok': False, 'error': err}, status=500)
        messages.error(request, f'Error: {err}')
        return redirect(request.path)
    # Full field object via stdin (secrets never as argv). Empty secrets
    # are omitted so untouched secrets stay stored (clearing stays on the
    # dedicated page, if any).
    payload = {}
    for field in fields:
        name = field['name']
        if field['type'] == 'bool':
            payload[name] = request.POST.get(name) in ('true', '1', 'on', 'yes')
        elif field['type'] == 'number':
            # HTML posts numbers as strings; cast them so the comparison with
            # typed `get --json` values stays idempotent. Invalid input is
            # kept as-is and left to the settings CLI validation.
            f_raw = request.POST.get(name, '')
            payload[name] = int(f_raw) if f_raw.lstrip('-').isdigit() else f_raw
        else:
            payload[name] = request.POST.get(name, '')
        if field['secret'] and not payload[name]:
            del payload[name]
    # Skip values identical to the stored ones (missing keys count as
    # their schema default), so an idempotent save writes nothing and
    # triggers no reapply. Fail-safe direction: anything doubtful stays
    # in the payload and is written + reapplied.
    old_values = _load_values(entry)
    by_name = {f['name']: f for f in fields}
    changed = {}
    for name, posted in payload.items():
        if _is_unchanged(by_name[name], posted, old_values):
            continue
        changed[name] = posted
    if not changed:
        if is_ajax:
            # Stored as a Django message so it survives the JS navigation
            # and is shown on the reloaded page (the modal itself closes).
            messages.info(request, 'Already up to date - nothing changed.')
            return JsonResponse({'ok': True, 'message': 'Already up to date.',
                                 'redirect': '/setup/' if in_setup else request.path})
        messages.info(request, 'Already up to date - nothing changed.')
        return redirect('setup' if in_setup else request.path)
    # set validates, writes and applies in one call; the whole chain runs in
    # the job so a slow playbook never hits the sync SSH timeout and a
    # validation error shows up in the exec modal.
    cmd = '{} set --json-stdin'.format(script)
    stdin_data = json.dumps(changed)
    message = entry.get('message') or 'Settings saved.'
    title = 'Saving and applying {}...'.format(entry.get('title') or slug)
    if is_ajax:
        job_id = create_job(cmd, timeout=3600, stdin_data=stdin_data)
        resp = {'ok': True, 'job': job_id, 'title': title,
                'message': message, 'command': cmd}
        if in_setup:
            resp['redirect'] = '/setup/'
        return JsonResponse(resp)
    messages.success(request, message)
    messages.info(request, 'Saving and applying in the background...')
    create_job(cmd, timeout=3600, stdin_data=stdin_data)
    return redirect('setup' if in_setup else request.path)
