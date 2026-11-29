# SymbiOS - Debian-based server management platform
# Copyright (c) 2026, Oliver Bohlen
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.

"""Dedicated settings page for arbitrary named Perl rename rule lists.

The generic schema form cannot express a variable number of rows, so this
view renders a small dynamic form and submits the whole rule object through
symbios-settings-rename.sh set --json-stdin. It follows the standard
exec-modal dual-mode pattern (AJAX job / fallback messages + redirect).
"""

import json

from django.contrib import messages
from django.http import JsonResponse
from django.shortcuts import redirect, render

from .decorators import login_required
from .setup_status import PAGE_EXPLAIN, get_page_badge
from .utils.http import is_ajax_request
from .utils.jobs import create_job
from .utils.ssh_exec import run_command
from .views import _get_inventory_config


KINDS = [
    {'value': 'audio', 'label': 'Audio import'},
    {'value': 'video', 'label': 'Video import'},
    {'value': 'articles', 'label': 'Movie article pass'},
    {'value': 'custom', 'label': 'Custom (unused for now)'},
]


def _load_rules():
    """Return (rows, error) from the settings CLI."""
    ok, stdout, stderr = run_command(
        'symbios-settings-rename.sh get --json', timeout=15)
    if not ok or not stdout.strip():
        return [], (stderr or stdout or 'Could not load rename rules.').strip()
    try:
        data = json.loads(stdout)
    except (ValueError, TypeError):
        return [], 'Invalid JSON from symbios-settings-rename.sh.'
    rows = data.get('rules', []) if isinstance(data, dict) else []
    if not isinstance(rows, list):
        return [], 'Invalid rename-rule structure.'
    cleaned = []
    for row in rows:
        if not isinstance(row, dict):
            continue
        cleaned.append({
            'name': str(row.get('name') or ''),
            'kind': str(row.get('kind') or 'custom'),
            'code': str(row.get('code') or ''),
        })
    return cleaned, None


def _page_context(request, rules, error):
    del request
    config = _get_inventory_config()
    vars_ = config.get('all', {}).get('vars', {})
    badge = get_page_badge('rename', vars_)
    return {
        'rules': rules,
        'kinds': KINDS,
        'load_error': error,
        'page_key': 'rename',
        'page_icon': 'bi-input-cursor-text',
        'page_title': 'Rename Rules',
        'page_explain': PAGE_EXPLAIN.get('rename', ''),
        'page_status': badge[0],
        'page_status_label': badge[1],
        'page_status_text': badge[2],
    }


@login_required
def settings_rename(request):
    """Render and save the named Perl rename rule lists."""
    if request.method == 'POST':
        count_raw = request.POST.get('rule_count', '0')
        try:
            count = max(0, min(int(count_raw), 500))
        except (TypeError, ValueError):
            count = 0
        rows = []
        for index in range(count):
            name = request.POST.get(f'name_{index}', '').strip()
            kind = request.POST.get(f'kind_{index}', '').strip()
            code = request.POST.get(f'code_{index}', '')
            if not name and not kind and not code.strip():
                continue
            rows.append({'name': name, 'kind': kind, 'code': code})
        payload = json.dumps({'rules': rows})
        cmd = 'symbios-settings-rename.sh set --json-stdin'
        if is_ajax_request(request):
            job_id = create_job(cmd, timeout=3600, stdin_data=payload)
            return JsonResponse({
                'ok': True,
                'job': job_id,
                'title': 'Saving rename rules...',
                'message': 'Rename rules saved.',
                'command': cmd,
            })
        ok, stdout, stderr = run_command(cmd, timeout=30, stdin_data=payload)
        if ok:
            messages.success(request, 'Rename rules saved.')
        else:
            messages.error(request,
                           (stderr or stdout or 'Save failed.')[:500])
        return redirect(request.path)

    rules, error = _load_rules()
    return render(request, 'main/settings_rename.html',
                  _page_context(request, rules, error))
