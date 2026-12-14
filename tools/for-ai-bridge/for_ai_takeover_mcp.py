#!/usr/bin/env python3
"""For AI Takeover MCP: inspect For AI notes/logs and take over work WITHOUT OnlyChat.

Reads BlueCloud notes directly (same token/API the bridge uses), shows pending
checklist items per project, tails the relevant logs, and marks items done.
It never resumes Auto For AI (respects the user's pause) and never edits note
bodies except through the existing audited mark_note_item_remote.
"""
from __future__ import annotations

import json
import re
import sys
from pathlib import Path

BRIDGE = Path(__file__).resolve().parent
sys.path.insert(0, str(BRIDGE))
import for_ai_auto_doctor as doctor  # noqa: E402
import for_ai_onlychat_sync as sync  # noqa: E402
import auto_for_ai_state as state  # noqa: E402

SUPPORT = Path.home() / 'Library/Application Support/For_AI'
LOG_SOURCES = {
    'watcher': Path.home() / 'Library/Logs/for-ai-auto-watcher.out.log',
    'watcher_err': Path.home() / 'Library/Logs/for-ai-auto-watcher.err.log',
    'handoff': Path.home() / 'Library/Logs/for-ai-handoff-watcher.out.log',
    'handoff_err': Path.home() / 'Library/Logs/for-ai-handoff-watcher.err.log',
    'mutations': SUPPORT / 'note_mutation_audit.jsonl',
    'onlychat_sync': SUPPORT / 'onlychat_sync_state.json',
    'ledger': SUPPORT / 'task_ledger.json',
    'feedback_inbox': Path.home() / '.my-codex/for-ai-feedback-inbox.json',
}
ITEM_RE = re.compile(r'^\s*(?:[-*]|\d+[.)])\s+\[( |x|X)\]\s+(.+?)\s*$')
FAIL_RE = re.compile(r'\[실패')


def _notes():
    token = sync.discover_bluecloud_token()
    if not token:
        raise RuntimeError('BlueCloud token not found')
    return sync.api_request('GET', '/api/user/notes-sync', token).get('notes') or []


def _pending(body):
    out = []
    for i, line in enumerate(str(body).splitlines(), 1):
        m = ITEM_RE.match(line)
        if m and m.group(1) == ' ':
            out.append({'line': i, 'text': m.group(2)[:300], 'failedBefore': bool(FAIL_RE.search(line))})
    return out


def _match(note, q):
    q = q.lower()
    return not q or q in str(note.get('title', '')).lower() or q in str(note.get('body', '')).lower()


def t_overview(a):
    paused = state.read_auto_for_ai_state()
    notes = _notes()
    q = str(a.get('query') or '')
    rows = []
    for n in notes:
        if not _match(n, q):
            continue
        p = _pending(n.get('body'))
        if p or a.get('includeEmpty'):
            rows.append({'id': n.get('id'), 'title': str(n.get('title'))[:80], 'pending': len(p),
                         'updatedAt': n.get('updatedAt')})
    rows.sort(key=lambda r: -r['pending'])
    return {'autoForAiPaused': bool(paused.get('paused')), 'pauseReason': paused.get('pauseReason'),
            'note': 'OnlyChat is NOT required to read/handle these.', 'notes': rows[:int(a.get('limit') or 30)],
            'totalNotes': len(notes)}


def t_takeover(a):
    """Brief for one note: pending items (checklist) + recent mutation audit lines."""
    nid, q = str(a.get('noteId') or ''), str(a.get('query') or '')
    cands = [n for n in _notes() if (nid and n.get('id') == nid) or (not nid and _match(n, q))]
    if not cands:
        raise KeyError('note not found')
    n = cands[0]
    items = _pending(n.get('body'))
    limit = int(a.get('limit') or 25)
    return {'id': n.get('id'), 'title': n.get('title'), 'updatedAt': n.get('updatedAt'),
            'pendingCount': len(items), 'pending': items[:limit],
            'howToFinish': 'Do the work, verify it, then call foraitake_mark_item(noteId, matchText, status=completed|failed, detail).',
            'otherMatches': [{'id': c.get('id'), 'title': c.get('title')} for c in cands[1:6]]}


def t_note(a):
    nid = str(a['noteId'])
    n = next((x for x in _notes() if x.get('id') == nid), None)
    if not n:
        raise KeyError('note not found')
    body = str(n.get('body') or '')
    off, lim = int(a.get('offset') or 0), min(int(a.get('chars') or 6000), 20000)
    return {'id': nid, 'title': n.get('title'), 'length': len(body), 'offset': off, 'text': body[off:off + lim]}


def t_logs(a):
    src = str(a.get('source') or 'watcher')
    if src not in LOG_SOURCES:
        return {'sources': {k: str(v) for k, v in LOG_SOURCES.items()}}
    p = LOG_SOURCES[src]
    if not p.exists():
        return {'source': src, 'path': str(p), 'exists': False}
    lines = p.read_text(errors='replace').splitlines()
    n = min(int(a.get('lines') or 60), 400)
    flt = str(a.get('grep') or '').lower()
    if flt:
        lines = [l for l in lines if flt in l.lower()]
    return {'source': src, 'path': str(p), 'tail': '\n'.join(l[:400] for l in lines[-n:])}


def t_mark(a):
    r = doctor.mark_note_item_remote(str(a['noteId']), str(a['matchText']),
                                     status=str(a['status']), detail=str(a.get('detail') or ''))
    return r


def _obj(props, req=()):
    return {'type': 'object', 'properties': props, 'required': list(req), 'additionalProperties': False}


S, I = {'type': 'string'}, {'type': 'integer'}
TOOLS = [
    ('foraitake_overview', 'List For AI notes with pending checklist items (filter by query, e.g. "detox"). Works without OnlyChat; shows whether Auto For AI is paused.',
     _obj({'query': S, 'limit': I, 'includeEmpty': {'type': 'boolean'}}), t_overview),
    ('foraitake_takeover', 'Take over a note: pending items + how to finish. Pass noteId or a query.', _obj({'noteId': S, 'query': S, 'limit': I}), t_takeover),
    ('foraitake_note', 'Read a note body in chunks.', _obj({'noteId': S, 'offset': I, 'chars': I}, ['noteId']), t_note),
    ('foraitake_logs', 'Tail For AI logs without OnlyChat: watcher, watcher_err, handoff, handoff_err, mutations, onlychat_sync, ledger, feedback_inbox (omit source to list).',
     _obj({'source': S, 'lines': I, 'grep': S}), t_logs),
    ('foraitake_mark_item', 'Mark a checklist item completed/failed/pending (audited bridge path).',
     _obj({'noteId': S, 'matchText': S, 'status': {'enum': ['completed', 'failed', 'pending']}, 'detail': S}, ['noteId', 'matchText', 'status']), t_mark),
]
HANDLERS = {n: h for n, _, _, h in TOOLS}


def reply(i, result=None, error=None):
    m = {'jsonrpc': '2.0', 'id': i}
    m['error' if error else 'result'] = error or result
    sys.stdout.write(json.dumps(m, ensure_ascii=False) + '\n')
    sys.stdout.flush()


for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    try:
        r = json.loads(line)
    except json.JSONDecodeError:
        continue
    i, m, p = r.get('id'), r.get('method'), r.get('params') or {}
    if m == 'initialize':
        reply(i, {'protocolVersion': '2024-11-05', 'capabilities': {'tools': {}},
                  'serverInfo': {'name': 'for-ai-takeover', 'version': '1.0.0'}})
    elif m == 'tools/list':
        reply(i, {'tools': [{'name': n, 'description': d, 'inputSchema': s} for n, d, s, _ in TOOLS]})
    elif m == 'tools/call':
        try:
            out = HANDLERS[p.get('name')](p.get('arguments') or {})
            reply(i, {'content': [{'type': 'text', 'text': json.dumps(out, ensure_ascii=False, indent=2)}], 'isError': False})
        except Exception as e:
            reply(i, {'content': [{'type': 'text', 'text': f'Error: {e}'}], 'isError': True})
    elif i is not None:
        reply(i, error={'code': -32601, 'message': f'Method not found: {m}'})
