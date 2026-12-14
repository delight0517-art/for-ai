'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const {
  ALLOWED_TOOLS,
  parseArguments,
  responseForId,
  readReceiptDetails,
  summarizeForAiQueue,
  parseQueueOptions,
  parseTodoQueryOptions,
  parseTodoDoneOptions,
  queueReceiptRequests,
} = require('./call-mcp.cjs');

test('For AI queue accepts a bounded project-specific view', () => {
  assert.deepEqual(parseQueueOptions(['--project', 'risesync', '--limit', '7']), {
    project: 'risesync', limit: 7,
  });
  assert.throws(() => parseQueueOptions(['--limit', '11']), /limit 1\.\.10/);
  assert.throws(() => parseQueueOptions(['--project', '../detox']), /project_id/);

  const status = { requests: [
    { id: '11111111-2222-4333-8444-555555555555', project: 'risesync', status: 'blocked', triaged: false },
    { id: '22222222-3333-4444-8555-666666666666', project: 'detox', status: 'review_ready', triaged: false },
    { id: '33333333-4444-4555-8666-777777777777', project: 'risesync', receiptStatus: 'completed', triaged: false },
    { id: '44444444-5555-4666-8777-888888888888', project: 'risesync', status: 'blocked', triaged: true },
  ] };
  const options = { project: 'risesync', limit: 2 };
  assert.deepEqual(queueReceiptRequests(status, options), [status.requests[0], status.requests[2]]);
  const summary = summarizeForAiQueue(status, { tasks: [
    { project: 'risesync', taskId: 'rise-task' }, { project: 'detox', taskId: 'detox-task' },
  ] }, [], options);
  assert.deepEqual(summary.requests.map((row) => row.project), ['risesync', 'risesync']);
  assert.deepEqual(summary.activeTasks.map((row) => row.taskId), ['rise-task']);
});

test('receipt lookup failure keeps the originating app scope', async () => {
  const { readReceiptDetails } = require('./call-mcp.cjs');
  const feedbackId = '11111111-2222-4333-8444-555555555555';
  const result = await readReceiptDetails([{ id: feedbackId, project: 'risesync' }], async () => {
    throw new Error('Only Chat HTTP 503');
  });
  assert.deepEqual(result, [{
    feedbackId,
    project: 'risesync',
    receiptStatus: 'unavailable',
    errorCode: 'http_503',
  }]);
});

test('For AI queue keeps other receipt results when one status lookup fails', async () => {
  const rows = await readReceiptDetails([
    { id: '11111111-2222-4333-8444-555555555555', project: 'for_ai' },
    { id: '22222222-3333-4444-8555-666666666666', project: 'for_ai' },
    { id: '33333333-4444-4555-8666-777777777777', project: 'for_ai' },
  ], async (feedbackId) => {
    if (feedbackId.startsWith('1111')) {
      return JSON.stringify({
        feedbackId,
        taskId: 'forai-task',
        project: 'for_ai',
        receiptStatus: 'completed',
      });
    }
    if (feedbackId.startsWith('2222')) throw new Error('Only Chat HTTP 404');
    throw new Error('private response body');
  });

  const summary = summarizeForAiQueue({}, {}, rows);
  assert.deepEqual(summary.receiptDetails, [
    {
      feedbackId: '11111111-2222-4333-8444-555555555555',
      taskId: 'forai-task',
      receiptStatus: 'completed',
      project: 'for_ai',
      errorCode: null,
    },
    {
      feedbackId: '22222222-3333-4444-8555-666666666666',
      taskId: null,
      receiptStatus: 'unavailable',
      project: 'for_ai',
      errorCode: 'http_404',
    },
    {
      feedbackId: '33333333-4444-4555-8666-777777777777',
      taskId: null,
      receiptStatus: 'unavailable',
      project: 'for_ai',
      errorCode: 'status_unavailable',
    },
  ]);
  assert.equal(JSON.stringify(summary).includes('private response body'), false);
});

test('For AI queue reads safe owner-review outcome for an untriaged blocked receipt', async () => {
  const id = 'f478d3f6-e955-4830-8bf0-f88eeebe2c77';
  const selected = queueReceiptRequests({ requests: [
    { id, project: 'risesync', status: 'blocked', triaged: false, retryable: false },
  ] }, { project: 'risesync', limit: 10 });
  const calls = [];
  const details = await readReceiptDetails(selected, async (feedbackId) => {
    calls.push(feedbackId);
    return {
      feedbackId,
      taskId: 'forai_cc0ac4d5a3bc6eff5fda9624265d1b22',
      receiptStatus: 'blocked',
      project: 'risesync',
      outcomeCode: 'blocked_requires_owner_review',
      analysisOnly: false,
      implementationCompleted: false,
      updatedAt: '2026-11-25T00:00:00Z',
      feedbackText: 'must not escape the safe summary',
    };
  });
  const summary = summarizeForAiQueue({}, {}, details, { project: 'risesync' });

  assert.deepEqual(calls, [id]);
  assert.equal(summary.receiptDetails[0].outcomeCode, 'blocked_requires_owner_review');
  assert.equal(summary.receiptDetails[0].implementationCompleted, false);
  assert.equal(JSON.stringify(summary).includes('must not escape'), false);
});

test('For AI queue includes failed receipts and labels missing safe diagnostics without retrying', async () => {
  const id = '98d3a93b-3216-4070-8a19-f170403f9209';
  const status = { requests: [
    { id, project: 'for_ai', status: 'failed', triaged: false, retryable: false },
    { id: '11111111-2222-4333-8444-555555555555', project: 'for_ai', status: 'interrupted', triaged: false },
    { id: '22222222-3333-4444-8555-666666666666', project: 'for_ai', status: 'failed', triaged: true },
  ] };
  const selected = queueReceiptRequests(status, { project: 'for_ai', limit: 10 });
  assert.deepEqual(selected, [status.requests[0], status.requests[1]]);

  const details = await readReceiptDetails(selected.slice(0, 1), async (feedbackId) => {
    assert.equal(feedbackId, id);
    return JSON.stringify({
      feedbackId,
      taskId: 'forai_safe_reference',
      project: 'for_ai',
      receiptStatus: 'failed',
      feedbackText: 'private receipt body',
    });
  });
  const summary = summarizeForAiQueue({}, {}, details, { project: 'for_ai' });
  assert.equal(summary.receiptDetails[0].feedbackId, id);
  assert.equal(summary.receiptDetails[0].errorCode, null);
  assert.deepEqual(summary.receiptDetails[0].failureDiagnostic, {
    automaticRetry: false,
    manualReviewRequired: true,
    diagnosticUnavailable: true,
    attempts: [],
  });
  assert.equal(JSON.stringify(summary).includes('private receipt body'), false);
});

test('MCP CLI accepts JSON objects only and treats empty stdin as no arguments', () => {
  assert.deepEqual(parseArguments(''), {});
  assert.deepEqual(parseArguments('{"query":"For AI"}'), { query: 'For AI' });
  assert.throws(() => parseArguments('[]'), /JSON object/);
  assert.throws(() => parseArguments('nope/'), SyntaxError);
});

test('MCP CLI allows read/write data tools but blocks connector control and pairing', () => {
  assert.equal(ALLOWED_TOOLS.has('note_read_changes'), true);
  assert.equal(ALLOWED_TOOLS.has('note_attachment_read'), true);
  assert.equal(ALLOWED_TOOLS.has('draft_write'), true);
  assert.equal(ALLOWED_TOOLS.has('feedback_list'), true);
  assert.equal(ALLOWED_TOOLS.has('feedback_read'), true);
  assert.equal(ALLOWED_TOOLS.has('feedback_triage'), true);
  assert.equal(ALLOWED_TOOLS.has('feedback_queue'), true);
  assert.equal(ALLOWED_TOOLS.has('todos_query'), true);
  assert.equal(ALLOWED_TOOLS.has('todo_toggle'), true);
  assert.equal(ALLOWED_TOOLS.has('connect'), false);
  assert.equal(ALLOWED_TOOLS.has('pause'), false);
  assert.equal(ALLOWED_TOOLS.has('resume'), true);
});

test('MCP CLI selects only its request response and surfaces server tool errors', () => {
  const stdout = [
    JSON.stringify({ jsonrpc: '2.0', id: 1, result: { ok: true } }),
    JSON.stringify({ jsonrpc: '2.0', id: 2, result: { content: [{ type: 'text', text: '{"paired":true}' }] } }),
  ].join('\n');
  assert.equal(responseForId(stdout, 2).content[0].text, '{"paired":true}');
  assert.throws(() => responseForId(JSON.stringify({ id: 2, result: { isError: true, content: [{ text: 'revision conflict' }] } }), 2), /revision conflict/);
});

test('For AI queue includes connected projects but excludes feedback text', () => {
  const result = summarizeForAiQueue({
    paired: true,
    enabled: true,
    feedbackMode: 'auto',
    requests: [
      {
        id: 'for-ai-request', project: 'for_ai', status: 'review_ready',
        receiptStatus: 'completed', triaged: false, attempts: 1,
        message: 'private feedback body must not be copied',
      },
      { id: 'other-project', project: 'detox', status: 'running' },
    ],
  }, { tasks: [
    {
      feedbackId: 'for-ai-feedback', taskId: 'active-for-ai-task',
      project: 'for_ai', status: 'running', updatedAt: '2026-12-01T10:00:00Z',
      message: 'private task body must not be copied',
    },
    { feedbackId: 'other-feedback', taskId: 'detox-task', project: 'detox', status: 'running' },
  ] }, [
    {
      feedbackId: '11111111-2222-4333-8444-555555555555',
      taskId: 'forai-safe-task', project: 'for_ai', receiptStatus: 'completed',
      outcomeCode: 'result_available_in_only_chat_session', analysisOnly: true,
      implementationCompleted: false, updatedAt: '2026-12-01T10:00:00Z',
      message: 'private body', sessionId: 'private-session',
    },
    { feedbackId: '22222222-3333-4444-8555-666666666666', taskId: 'other', project: 'detox', status: 'completed' },
  ]);

  assert.deepEqual(result, {
    paired: true,
    enabled: true,
    feedbackMode: 'auto',
    requests: [{
      id: 'for-ai-request',
      project: 'for_ai',
      taskId: null,
      status: 'review_ready',
      receiptStatus: 'completed',
      triaged: false,
      retryable: false,
      attempts: 1,
      errorCode: null,
    }, {
      id: 'other-project', project: 'detox', taskId: null, status: 'running',
      receiptStatus: null, triaged: false, retryable: false, attempts: null, errorCode: null,
    }],
    activeTasks: [{
      feedbackId: 'for-ai-feedback',
      taskId: 'active-for-ai-task',
      project: 'for_ai',
      status: 'running',
      updatedAt: '2026-12-01T10:00:00Z',
    }, {
      feedbackId: 'other-feedback', taskId: 'detox-task', project: 'detox',
      status: 'running', updatedAt: null,
    }],
    receiptDetails: [{
      feedbackId: '11111111-2222-4333-8444-555555555555',
      taskId: 'forai-safe-task',
      receiptStatus: 'completed',
      project: 'for_ai',
      errorCode: null,
      outcomeCode: 'result_available_in_only_chat_session',
      analysisOnly: true,
      implementationCompleted: false,
      updatedAt: '2026-12-01T10:00:00Z',
    }, {
      feedbackId: '22222222-3333-4444-8555-666666666666', taskId: 'other',
      receiptStatus: null, project: 'detox', errorCode: null,
    }],
  });
  assert.equal(JSON.stringify(result).includes('private task body'), false);
  assert.equal(JSON.stringify(result).includes('detox-task'), true);
  assert.equal(JSON.stringify(result).includes('private body'), false);
  assert.equal(JSON.stringify(result).includes('private-session'), false);
  assert.equal(JSON.stringify(result).includes('private feedback body'), false);
});

test('parseTodoQueryOptions and parseTodoDoneOptions validate flags cleanly', () => {
  assert.deepEqual(parseTodoQueryOptions([
    '--project', 'detox',
    '--note', 'note_123',
    '--query', 'wildcard',
    '--limit', '25',
    '--offset', '5',
    '--all',
    '--no-dedupe',
    '--include-boilerplate',
    '--source', 'local',
  ]), {
    project: 'detox',
    noteId: 'note_123',
    query: 'wildcard',
    limit: 25,
    offset: 5,
    onlyUnchecked: false,
    dedupe: false,
    includeBoilerplate: true,
    source: 'local',
  });
  assert.throws(() => parseTodoQueryOptions(['--limit', '101']), /1\.\.100/);
  assert.throws(() => parseTodoQueryOptions(['--source', 'remote']), /auto\|local\|cloud/);
  assert.throws(() => parseTodoQueryOptions(['--unknown']), /Unknown option/);

  assert.deepEqual(parseTodoDoneOptions([
    '--note', 'note_123',
    '--match', 'fix bug',
    '--all-duplicates',
    '--note-text', 'done',
    '--expected-revision', '7',
  ]), {
    checked: true,
    noteId: 'note_123',
    matchText: 'fix bug',
    dedupeAllMatches: true,
    completionNote: 'done',
    expectedRevision: 7,
  });
  assert.deepEqual(parseTodoDoneOptions(['--note', 'note_123', '--line', '12', '--uncheck']), {
    checked: false,
    noteId: 'note_123',
    lineNumber: 12,
  });
  assert.throws(() => parseTodoDoneOptions(['--match', 'x']), /requires --note/);
  assert.throws(() => parseTodoDoneOptions(['--note', 'note_123']), /requires --match/);

  const { parseTodoTriageOptions } = require('./call-mcp.cjs');
  assert.deepEqual(parseTodoTriageOptions([
    '--hash', 'a1b2c3d4e5f6,112233445566',
    '--status', 'blocked_external',
    '--reason', 'needs_windows',
    '--note-text', 'checked mac side',
  ]), {
    items: [
      { itemHash: 'a1b2c3d4e5f6', status: 'blocked_external', reason: 'needs_windows', note: 'checked mac side' },
      { itemHash: '112233445566', status: 'blocked_external', reason: 'needs_windows', note: 'checked mac side' },
    ],
  });
  assert.throws(() => parseTodoTriageOptions(['--hash', 'bad']), /Invalid itemHash/);
});
