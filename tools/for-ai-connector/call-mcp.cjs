#!/usr/bin/env node
'use strict';

const { spawn } = require('node:child_process');
const path = require('node:path');

const ALLOWED_TOOLS = new Set([
  'status',
  'feedback_queue',
  'notes_list',
  'note_read',
  'note_read_changes',
  'note_attachment_read',
  'note_create',
  'todos_query',
  'todo_toggle',
  'todo_triage',
  'draft_read',
  'draft_write',
  'request_status',
  'feedback_tasks',
  'feedback_list',
  'feedback_read',
  'feedback_triage',
  'resume',
]);
const MAX_INPUT_BYTES = 2 * 1024 * 1024;
const MAX_OUTPUT_BYTES = 4 * 1024 * 1024;

function parseArguments(text) {
  if (!text.trim()) return {};
  const value = JSON.parse(text);
  if (!value || typeof value !== 'object' || Array.isArray(value)) {
    throw new TypeError('MCP arguments must be a JSON object.');
  }
  return value;
}

function responseForId(stdout, id) {
  const line = stdout.split(/\r?\n/).find((entry) => {
    if (!entry.trim()) return false;
    try { return JSON.parse(entry).id === id; } catch { return false; }
  });
  if (!line) throw new Error('For AI MCP bridge returned no response.');
  const response = JSON.parse(line);
  if (response.error) throw new Error(response.error.message || 'For AI MCP request failed.');
  if (response.result?.isError) {
    throw new Error(response.result.content?.[0]?.text || 'For AI MCP tool failed.');
  }
  return response.result;
}

function parseQueueOptions(argv) {
  const options = { project: null, limit: 10 };
  for (let i = 0; i < argv.length; i += 1) {
    if (argv[i] === '--project' && /^[a-z][a-z0-9_]{0,63}$/.test(argv[i + 1] || '')) {
      options.project = argv[++i];
    } else if (argv[i] === '--limit' && /^([1-9]|10)$/.test(argv[i + 1] || '')) {
      options.limit = Number(argv[++i]);
    } else {
      throw new Error('Use --project <project_id> and --limit 1..10.');
    }
  }
  return options;
}

function parseTodoQueryOptions(argv) {
  const options = {};
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === '--project') {
      const value = argv[++i] || '';
      if (!/^[a-z][a-z0-9_]{0,63}$/.test(value)) throw new Error('Use --project <project_id>.');
      options.project = value;
    } else if (arg === '--note') {
      const value = argv[++i] || '';
      if (!/^[A-Za-z0-9_-]{3,96}$/.test(value)) throw new Error('Use --note <noteId>.');
      options.noteId = value;
    } else if (arg === '--query') {
      const value = argv[++i];
      if (value === undefined) throw new Error('Use --query <text>.');
      options.query = value;
    } else if (arg === '--limit') {
      const value = Number(argv[++i]);
      if (!Number.isInteger(value) || value < 1 || value > 100) throw new Error('Use --limit 1..100.');
      options.limit = value;
    } else if (arg === '--offset') {
      const value = Number(argv[++i]);
      if (!Number.isInteger(value) || value < 0) throw new Error('Use --offset 0..N.');
      options.offset = value;
    } else if (arg === '--all') {
      options.onlyUnchecked = false;
    } else if (arg === '--no-dedupe') {
      options.dedupe = false;
    } else if (arg === '--include-boilerplate') {
      options.includeBoilerplate = true;
    } else if (arg === '--include-triaged') {
      options.includeTriaged = true;
    } else if (arg === '--source') {
      const value = argv[++i] || '';
      if (!['auto', 'local', 'cloud'].includes(value)) throw new Error('Use --source <auto|local|cloud>.');
      options.source = value;
    } else {
      throw new Error(`Unknown option for for-ai-todos: ${arg}`);
    }
  }
  return options;
}

function parseTodoDoneOptions(argv) {
  const options = { checked: true };
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === '--note') {
      const value = argv[++i] || '';
      if (!/^[A-Za-z0-9_-]{3,96}$/.test(value)) throw new Error('Use --note <noteId>.');
      options.noteId = value;
    } else if (arg === '--match') {
      const value = argv[++i];
      if (!value || !value.trim()) throw new Error('Use --match <text>.');
      options.matchText = value;
    } else if (arg === '--line') {
      const value = Number(argv[++i]);
      if (!Number.isInteger(value) || value < 1) throw new Error('Use --line <1..N>.');
      options.lineNumber = value;
    } else if (arg === '--uncheck') {
      options.checked = false;
    } else if (arg === '--all-duplicates') {
      options.dedupeAllMatches = true;
    } else if (arg === '--note-text') {
      const value = argv[++i];
      if (value === undefined) throw new Error('Use --note-text <text>.');
      options.completionNote = value;
    } else if (arg === '--expected-revision') {
      const value = Number(argv[++i]);
      if (!Number.isInteger(value) || value < 0) throw new Error('Use --expected-revision <0..N>.');
      options.expectedRevision = value;
    } else {
      throw new Error(`Unknown option for todo-done: ${arg}`);
    }
  }
  if (!options.noteId) throw new Error('todo-done requires --note <noteId>.');
  if (options.matchText === undefined && options.lineNumber === undefined) {
    throw new Error('todo-done requires --match <text> or --line <N>.');
  }
  return options;
}

function parseTodoTriageOptions(argv) {
  let hashes = [];
  let noteId = null;
  let matchText = null;
  let status = 'done';
  let reason = null;
  let note = null;
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === '--hash' || arg === '--hashes') {
      const value = argv[++i] || '';
      const parts = value.split(',').map((s) => s.trim()).filter(Boolean);
      for (const h of parts) {
        if (!/^[a-f0-9]{12}$/.test(h)) throw new Error(`Invalid itemHash: ${h}`);
        hashes.push(h);
      }
    } else if (arg === '--note') {
      noteId = argv[++i] || '';
      if (!/^[A-Za-z0-9_-]{3,96}$/.test(noteId)) throw new Error('Use --note <noteId>.');
    } else if (arg === '--match') {
      matchText = argv[++i];
      if (!matchText || !matchText.trim()) throw new Error('Use --match <text>.');
    } else if (arg === '--status') {
      status = argv[++i] || '';
      if (!['done', 'blocked_external', 'skipped', 'open'].includes(status)) {
        throw new Error('Use --status <done|blocked_external|skipped|open>.');
      }
    } else if (arg === '--reason') {
      reason = argv[++i] || '';
    } else if (arg === '--note-text') {
      note = argv[++i] || '';
    } else {
      throw new Error(`Unknown option for todo-triage: ${arg}`);
    }
  }
  if (hashes.length === 0 && !(noteId && matchText)) {
    throw new Error('todo-triage requires --hash <h1,h2,...> or (--note <id> --match <text>).');
  }
  const items = hashes.length > 0
    ? hashes.map((itemHash) => ({ itemHash, status, ...(reason ? { reason } : {}), ...(note ? { note } : {}) }))
    : [{ noteId, matchText, status, ...(reason ? { reason } : {}), ...(note ? { note } : {}) }];
  return { items };
}

function queueReceiptRequests(statusResult, options = {}) {
  const status = typeof statusResult === 'string' ? JSON.parse(statusResult) : statusResult;
  return (Array.isArray(status?.requests) ? status.requests : [])
    .filter((request) => typeof request?.project === 'string'
      && (!options.project || request.project === options.project)
      && request.triaged === false
      && (request.status === 'review_ready'
        || request.receiptStatus === 'completed'
        || request.status === 'blocked'
        || request.receiptStatus === 'blocked'
        || request.status === 'failed'
        || request.receiptStatus === 'failed'
        || request.status === 'interrupted'
        || request.receiptStatus === 'interrupted')
      && /^[0-9a-f-]{36}$/i.test(request.id || ''))
    .slice(0, options.limit ?? 10);
}

function summarizeForAiQueue(statusResult, tasksResult, receiptDetailsResult = [], options = {}) {
  const status = typeof statusResult === 'string'
    ? JSON.parse(statusResult)
    : statusResult;
  const tasks = typeof tasksResult === 'string'
    ? JSON.parse(tasksResult)
    : tasksResult;
  const receiptDetails = typeof receiptDetailsResult === 'string'
    ? JSON.parse(receiptDetailsResult)
    : receiptDetailsResult;
  const normalizedReceiptDetails = (Array.isArray(receiptDetails) ? receiptDetails : [])
    .map((receipt) => typeof receipt === 'string' ? JSON.parse(receipt) : receipt);
  return {
    paired: status?.paired === true,
    enabled: status?.enabled === true,
    feedbackMode: status?.feedbackMode ?? null,
    requests: (Array.isArray(status?.requests) ? status.requests : [])
      .filter((request) => typeof request?.project === 'string'
        && (!options.project || request.project === options.project))
      .map((request) => ({
        id: request.id,
        project: request.project,
        taskId: request.taskId ?? null,
        status: request.status ?? null,
        receiptStatus: request.receiptStatus ?? null,
        triaged: request.triaged === true,
        retryable: request.retryable === true,
        attempts: Number.isInteger(request.attempts) ? request.attempts : null,
        errorCode: request.errorCode ?? null,
      })).slice(0, options.limit ?? 10),
    activeTasks: (Array.isArray(tasks?.tasks) ? tasks.tasks : [])
      .filter((task) => typeof task?.project === 'string'
        && (!options.project || task.project === options.project))
      .map((task) => ({
        feedbackId: task.feedbackId,
        taskId: task.taskId,
        project: task.project,
        status: task.status,
        updatedAt: task.updatedAt ?? null,
      })).slice(0, options.limit ?? 10),
    receiptDetails: normalizedReceiptDetails
      .filter((receipt) => typeof receipt?.project === 'string'
        && (!options.project || receipt.project === options.project)
        && /^[0-9a-f-]{36}$/i.test(receipt.feedbackId || ''))
      .map((receipt) => ({
        feedbackId: receipt.feedbackId,
        taskId: receipt.taskId ?? null,
        receiptStatus: receipt.receiptStatus ?? null,
        project: receipt.project,
        errorCode: receipt.errorCode ?? null,
        ...(receipt.outcomeCode ? { outcomeCode: receipt.outcomeCode } : {}),
        ...(typeof receipt.analysisOnly === 'boolean' ? { analysisOnly: receipt.analysisOnly } : {}),
        ...(typeof receipt.implementationCompleted === 'boolean'
          ? { implementationCompleted: receipt.implementationCompleted }
          : {}),
        ...(receipt.updatedAt ? { updatedAt: receipt.updatedAt } : {}),
        ...(receipt.failureDiagnostic ? { failureDiagnostic: receipt.failureDiagnostic } : {}),
      })).slice(0, options.limit ?? 10),
  };
}

async function readReceiptDetails(requests, lookup = (feedbackId) =>
  callBridge('request_status', JSON.stringify({ feedbackId }))) {
  return Promise.all(requests.map(async ({ id: feedbackId, project }) => {
    try {
      const receipt = await lookup(feedbackId);
      const parsed = typeof receipt === 'string' ? JSON.parse(receipt) : receipt;
      const terminalStatus = String(parsed?.receiptStatus || '').toLowerCase();
      if (['failed', 'blocked', 'interrupted'].includes(terminalStatus)
        && !parsed?.failureDiagnostic) {
        return {
          ...parsed,
          failureDiagnostic: {
            automaticRetry: false,
            manualReviewRequired: true,
            diagnosticUnavailable: true,
            attempts: [],
          },
        };
      }
      return receipt;
    } catch (error) {
      const httpStatus = /^Only Chat HTTP ([1-5]\d{2})$/.exec(error?.message || '')?.[1];
      return {
        feedbackId,
        project: typeof project === 'string' ? project : 'unknown',
        receiptStatus: 'unavailable',
        errorCode: httpStatus ? `http_${httpStatus}` : 'status_unavailable',
      };
    }
  }));
}

function callBridge(tool, argsText = '') {
  if (tool !== 'list' && !ALLOWED_TOOLS.has(tool)) {
    return Promise.reject(new Error(`Unsupported MCP tool: ${tool}. Use "list" to inspect the bridge.`));
  }
  let args;
  try { args = parseArguments(argsText); }
  catch (error) { return Promise.reject(error); }

  const bridge = path.join(__dirname, 'bridge.cjs');
  return new Promise((resolve, reject) => {
    const child = spawn(process.execPath, [bridge, 'mcp'], { stdio: ['pipe', 'pipe', 'ignore'] });
    let stdout = '';
    let outputBytes = 0;
    const timer = setTimeout(() => {
      child.kill('SIGTERM');
      reject(new Error('For AI MCP call exceeded 30 seconds.'));
    }, 30_000);
    child.stdout.on('data', (chunk) => {
      outputBytes += chunk.length;
      if (outputBytes > MAX_OUTPUT_BYTES) {
        child.kill('SIGTERM');
        reject(new Error('For AI MCP response exceeded 4 MiB.'));
        return;
      }
      stdout += chunk.toString('utf8');
    });
    child.on('error', (error) => {
      clearTimeout(timer);
      reject(error);
    });
    child.on('close', (code) => {
      clearTimeout(timer);
      if (code !== 0) {
        reject(new Error(`For AI MCP bridge exited with code ${code}.`));
        return;
      }
      try {
        const result = responseForId(stdout, 2);
        resolve(tool === 'list' ? result.tools : result.content?.[0]?.text ?? result);
      } catch (error) { reject(error); }
    });

    const messages = [
      { jsonrpc: '2.0', id: 1, method: 'initialize', params: { protocolVersion: '2024-11-05', capabilities: {}, clientInfo: { name: 'for-ai-local-cli', version: '1.0.0' } } },
      { jsonrpc: '2.0', method: 'notifications/initialized' },
      tool === 'list'
        ? { jsonrpc: '2.0', id: 2, method: 'tools/list' }
        : { jsonrpc: '2.0', id: 2, method: 'tools/call', params: { name: tool, arguments: args } },
    ];
    child.stdin.end(`${messages.map((message) => JSON.stringify(message)).join('\n')}\n`);
  });
}

async function main(argv) {
  const tool = argv[0];
  if (!tool || tool === '--help' || tool === '-h') {
    process.stdout.write('Usage: call-mcp.cjs <list|for-ai-queue [--project ID] [--limit 1..10]|for-ai-todos [--project ID] [--note ID] [--query TEXT] [--limit 1..100] [--offset N] [--all] [--no-dedupe] [--include-boilerplate] [--source auto|local|cloud]|todo-done --note ID (--match TEXT|--line N) [--uncheck] [--all-duplicates] [--note-text TEXT] [--expected-revision N]|MCP_TOOL> < arguments.json\n');
    process.stdout.write('Pass tool arguments as a JSON object on stdin; credentials must stay in local secure storage.\n');
    return;
  }
  if (tool === 'for-ai-todos') {
    const options = parseTodoQueryOptions(argv.slice(1));
    const result = await callBridge('todos_query', JSON.stringify(options));
    const parsed = typeof result === 'string' ? JSON.parse(result) : result;
    process.stdout.write(`${JSON.stringify(parsed, null, 2)}\n`);
    return;
  }
  if (tool === 'todo-done') {
    const options = parseTodoDoneOptions(argv.slice(1));
    const result = await callBridge('todo_toggle', JSON.stringify(options));
    const parsed = typeof result === 'string' ? JSON.parse(result) : result;
    process.stdout.write(`${JSON.stringify(parsed, null, 2)}\n`);
    return;
  }
  if (tool === 'todo-triage' || tool === 'for-ai-todo-triage') {
    const options = parseTodoTriageOptions(argv.slice(1));
    const result = await callBridge('todo_triage', JSON.stringify(options));
    const parsed = typeof result === 'string' ? JSON.parse(result) : result;
    process.stdout.write(`${JSON.stringify(parsed, null, 2)}\n`);
    return;
  }
  if (tool === 'for-ai-queue') {
    const options = parseQueueOptions(argv.slice(1));
    const [status, tasks] = await Promise.all([
      callBridge('feedback_queue', JSON.stringify({
        ...(options.project ? { project: options.project } : {}),
        maxResults: 100,
      })),
      callBridge('feedback_tasks'),
    ]);
    const statusValue = typeof status === 'string' ? JSON.parse(status) : status;
    const pendingReceipts = queueReceiptRequests(statusValue, options);
    const receiptDetails = await readReceiptDetails(pendingReceipts);
    process.stdout.write(`${JSON.stringify(summarizeForAiQueue(status, tasks, receiptDetails, options), null, 2)}\n`);
    return;
  }
  let input = '';
  for await (const chunk of process.stdin) {
    input += chunk;
    if (Buffer.byteLength(input, 'utf8') > MAX_INPUT_BYTES) throw new Error('MCP input exceeds 2 MiB.');
  }
  const result = await callBridge(tool, input);
  if (typeof result === 'string') {
    try { process.stdout.write(`${JSON.stringify(JSON.parse(result), null, 2)}\n`); }
    catch { process.stdout.write(`${result}\n`); }
  } else process.stdout.write(`${JSON.stringify(result, null, 2)}\n`);
}

if (require.main === module) {
  main(process.argv.slice(2)).catch((error) => {
    process.stderr.write(`${error.message}\n`);
    process.exitCode = 1;
  });
}

module.exports = {
  ALLOWED_TOOLS,
  parseArguments,
  responseForId,
  summarizeForAiQueue,
  parseQueueOptions,
  parseTodoQueryOptions,
  parseTodoDoneOptions,
  parseTodoTriageOptions,
  queueReceiptRequests,
  readReceiptDetails,
  callBridge,
};
