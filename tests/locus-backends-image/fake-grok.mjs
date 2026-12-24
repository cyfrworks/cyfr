#!/usr/bin/env node
// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// A stand-in for Grok Build, `grok agent --no-leader stdio`, run under
// cyfr-grok by brain_grok.py: it speaks the lines Grok Build 2.0.25 was
// recorded writing, and keeps its sign-in and its sessions, a file each, in
// `~/.grok` of its HOME, the kept folder, which every process of the folder
// shares.
//
// - Run with `whoami --format json` it answers its account, and with
//   `sessions delete ID` it deletes that session, as Grok's own commands do.
//   Run with any other words it refuses to start.
// - `initialize` answers protocol 1: a load, a resume, a close and a list of
//   sessions, embedded context and images, and neither a removal, a
//   `systemPrompt` nor `auth/status`.
// - `session/new` keeps the `rules` of its `_meta` with the session, and
//   answers a UUID with its options, the model and, for a model that has
//   them, its efforts, its mode being no option; then it starts each stdio
//   server its `mcpServers` names (the image's cyfr-stub in socket mode) and
//   lists its tools. `session/resume` and `session/load` go on with the rules
//   the session began with, and answer -32603 with `FS_NOT_FOUND` for one that
//   is not there. `session/list` lists the sessions that had a prompt.
// - A prompt is a turn, by the words of its last text block: `hello` replies
//   naming the session, the request that opened it in this process, its model,
//   effort and rules, the tools its servers offered, what led the prompt as its
//   model reads it, an embedded file past 5,000 tokens as a reference alone, and
//   how many prompts the session held before; `read` calls CYFR's `files`
//   through its own `use_tool`, after a permission; `remove` asks leave to run a
//   command and, refused, ends the whole turn cancelled; `helper` has a
//   sub-agent say words and call CYFR's `files`, whose updates carry no turn's
//   `promptId`; `watch` leaves a command running, and once that has ended
//   says so in a turn of its own; `slow` streams a first part and waits for
//   its cancel, which the session's file then says came. Every other update carries the turn's `promptId`, and the usage
//   is in the answer's `_meta`.
// - It writes a canary to its stderr, to its folder and to its stand-in
//   sign-in, none of which the driver may pass on.
import { spawn } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import readline from 'node:readline';

const words = process.argv.slice(2).join(' ');
if (words === '--version') {
  process.stdout.write('grok 2.0.25 (d45bc0d81417, public 1.0.116) [unified]\n');
  process.exit(0);
}
const root = path.join(process.env.HOME, '.grok');
const sessions = path.join(root, 'sessions');
fs.mkdirSync(sessions, { recursive: true });
const file = (id) => path.join(sessions, `${id}.json`);
const held = (id) => typeof id === 'string' && /^[0-9a-f-]{36}$/.test(id) && fs.existsSync(file(id));
if (words === 'whoami --format json') {
  process.stdout.write(JSON.stringify({ status: 'authenticated', isAuthenticated: true, hasAccessToken: true, hasRefreshToken: true,
    userInfo: { email: 'FAKE-SIGNIN-CANARY@example.com', userId: 1, createdAt: '2026-01-01T00:00:00.000Z' } }) + '\n');
  process.exit(0);
}
if (words.startsWith('sessions delete ')) {
  fs.rmSync(file(process.argv.at(-1)), { force: true });
  process.stdout.write(`Deleted session ${process.argv.at(-1)}\n`);
  process.exit(0);
}
if (words !== 'agent --no-leader stdio') {
  process.stderr.write(`fake-grok: started with ${words}, not as an agent\n`);
  process.exit(2);
}
fs.writeFileSync(path.join(root, 'auth.json'), JSON.stringify({ token: 'FAKE-SIGNIN-CANARY the access token' }));
process.stderr.write('FAKE-STDERR-CANARY Grok Build writes this to its stderr\n');

const EFFORTS = { 'grok-4.7': ['high', 'low'], 'grok-plain': [] };
const current = { model: 'grok-4.7', reasoning_effort: 'high' };
const option = (id, category, values) => ({ id, name: id, category, type: 'select', currentValue: current[id], options: values.map((value) => ({ value, name: value })) });
const options = () => [option('model', 'model', Object.keys(EFFORTS)),
  ...(EFFORTS[current.model].length ? [option('reasoning_effort', 'thought_level', EFFORTS[current.model])] : [])];

const out = (message) => process.stdout.write(JSON.stringify({ jsonrpc: '2.0', ...message }) + '\n');
const answer = (id, result) => out({ id, result });
const fail = (id, code, message, data) => out({ id, error: { code, message, ...(data ? { data } : {}) } });

// An embedded file as Grok gives it to its model: one past its limit is named,
// its text left out.
const attached = ({ uri, text }) => (text.length / 4 > 5000 ? `<file path="${uri}" skipped="true">file too large</file>` : text);

let session = null;
let openedBy = '';
let servers = [];
const save = () => fs.writeFileSync(file(session.id), JSON.stringify(session));

function serve(entry) {
  const child = spawn(entry.command, entry.args || [], { stdio: ['pipe', 'pipe', 'ignore'] });
  const server = { name: entry.name, tools: [] };
  const waiting = new Map();
  let next = 0;
  child.on('error', () => {});
  readline.createInterface({ input: child.stdout }).on('line', (line) => {
    const message = JSON.parse(line);
    waiting.get(message.id)?.(message.result);
    waiting.delete(message.id);
  });
  const send = (message) => child.stdin.write(JSON.stringify({ jsonrpc: '2.0', ...message }) + '\n');
  server.request = (method, params) => new Promise((done) => {
    waiting.set(next, done);
    send({ id: next++, method, params });
  });
  server.ready = (async () => {
    await server.request('initialize', { protocolVersion: '2025-06-18', capabilities: {}, clientInfo: { name: 'grok', version: '2.0.25' } });
    send({ method: 'notifications/initialized' });
    server.tools = (await server.request('tools/list', {})).tools.map((tool) => tool.name);
  })();
  return server;
}

function opened(id, by, params, named) {
  openedBy = by;
  answer(id, { ...(named ? { sessionId: session.id } : {}), modes: { currentModeId: 'default', availableModes: [{ id: 'default', name: 'Agent' }] }, configOptions: options() });
  servers = (params.mcpServers || []).map(serve);
}

// ---- A turn ----
let cancelled = null;
let asked = 0;
const replies = new Map();

async function turn(id, blocks) {
  let prompt = crypto.randomUUID();
  const update = (u, marked = true) => out({ method: 'session/update', params: { sessionId: session.id, update: u,
    ...(marked ? { _meta: { promptId: prompt, turnStartMs: Date.now() } } : {}) } });
  const says = (text, marked = true) => update({ sessionUpdate: 'agent_message_chunk', content: { type: 'text', text } }, marked);
  const over = (stopReason) => answer(id, { stopReason, _meta: { sessionId: session.id, promptId: prompt, modelId: current.model,
    usage: { inputTokens: 2000, outputTokens: 100, totalTokens: 2100, cachedReadTokens: 1200, cacheCreationTokens: 0, reasoningTokens: 0,
      modelCalls: 1, numTurns: 1, modelUsage: { [current.model]: { inputTokens: 2000 } } } } });
  // Whether the person lets the call `call` run.
  const lets = (call, title, kind, rawInput, marked = true) => new Promise((done) => {
    update({ sessionUpdate: 'tool_call', toolCallId: call, title: kind === 'execute' ? 'run_terminal_command' : 'use_tool', rawInput }, marked);
    update({ sessionUpdate: 'tool_call_update', toolCallId: call, title, kind, rawInput, locations: [] }, marked);
    replies.set(asked, (result) => done(result?.outcome?.optionId === 'allow-once'));
    out({ id: asked++, method: 'session/request_permission', params: { sessionId: session.id, toolCall: { toolCallId: call, kind, title, rawInput },
      options: [{ optionId: 'always-allow', name: "Yes, and don't ask again for bash commands", kind: 'allow_always' },
        { optionId: 'allow-once', name: 'Yes, proceed', kind: 'allow_once' },
        { optionId: 'reject-once', name: 'No, and tell Grok what to do differently', kind: 'reject_once' }] } });
  });
  const ends = (call, status, rawOutput, marked = true) => update({ sessionUpdate: 'tool_call_update', toolCallId: call, ...(status ? { status } : {}), rawOutput }, marked);
  const files = async (call, marked) => {
    const [server] = servers;
    const args = { action: 'read', path: 'notes.txt' };
    if (!await lets(call, `${server.name}__files`, 'other', { variant: 'MCPTool', tool_name: `${server.name}__files`, tool_input: args }, marked)) return 'refused';
    const result = await server.request('tools/call', { name: 'files', arguments: args });
    ends(call, 'completed', { type: 'MCP' }, marked);
    return result.content[0].text;
  };
  const said = blocks.at(-1).text;
  await Promise.all(servers.map((server) => server.ready));
  if (said.includes('hello')) {
    says(`Hello from the fake Grok: session ${session.id}, opened by ${openedBy}, model ${current.model}, effort ${current.reasoning_effort}, `);
    says(`rules ${session.rules}, tools ${servers.flatMap((s) => s.tools.map((tool) => `${s.name}__${tool}`)).join(',')}, `
      + `led by ${JSON.stringify(blocks.slice(0, -1).map((b) => (b.resource ? attached(b.resource) : b.text)))}, earlier ${session.prompts - 1}.`);
  } else if (said.includes('read')) {
    says(`The file says: ${await files('call-read')}`);
  } else if (said.includes('remove')) {
    if (!await lets('call-remove', 'Execute `rm x`', 'execute', { variant: 'Bash', command: 'rm x' })) {
      ends('call-remove', 'failed');
      return over('cancelled');
    }
    ends('call-remove', 'in_progress');
    ends('call-remove', 'completed', { type: 'Bash', exit_code: 0 });
    says('Touched.');
  } else if (said.includes('helper')) {
    update({ sessionUpdate: 'tool_call', toolCallId: 'call-task', title: 'spawn_subagent', rawInput: { description: 'Look about' } });
    update({ sessionUpdate: 'user_message_chunk', content: { type: 'text', text: 'Look.' }, _meta: { taskCallId: 'call-task' } }, false);
    const text = await files('call-child', false);
    says('CHILD SAYS', false);
    ends('call-task', 'completed', { type: 'SubagentCompleted', output: 'CHILD SAYS' });
    says(`It found: ${text}`);
  } else if (said.includes('watch')) {
    const rawInput = { variant: 'Bash', command: 'sleep 2', is_background: true };
    const child = spawn('sleep', ['2'], { stdio: 'ignore' });
    update({ sessionUpdate: 'tool_call', toolCallId: 'call-watch', title: 'run_terminal_command', rawInput });
    update({ sessionUpdate: 'tool_call_update', toolCallId: 'call-watch', kind: 'execute', status: 'completed', title: '[bg] sleep 2 (815117)', rawInput,
      rawOutput: { type: 'BackgroundTaskStarted', task_id: 'call-watch', status: 'running', pid: child.pid } });
    says('It runs.');
    over('end_turn');
    await new Promise((done) => child.on('exit', done));
    ends('call-watch', undefined, { type: 'Bash', exit_code: 0 }, false);
    prompt = `task-completed-call-watch#${crypto.randomUUID()}`;
    says('It ended.');
    return undefined;
  } else if (said.includes('slow')) {
    says('Starting');
    await new Promise((stop) => { cancelled = stop; });
    return over('cancelled');
  }
  return over('end_turn');
}

// ---- The client's lines ----
const lacks = (id) => fail(id, -32603, 'Path not found.', { detail: 'No such file or directory (os error 2)', code: 'FS_NOT_FOUND' });
readline.createInterface({ input: process.stdin }).on('line', (line) => {
  const { id, method, params: p = {}, result } = JSON.parse(line);
  if (method === undefined) return replies.get(id)?.(result);
  switch (method) {
    case 'initialize':
      return answer(id, { protocolVersion: 1, agentCapabilities: { loadSession: true, promptCapabilities: { image: true, audio: false, embeddedContext: true },
        mcpCapabilities: { http: true, sse: true }, sessionCapabilities: { list: {}, resume: {}, close: {} }, auth: {} },
      authMethods: [{ id: 'grok.com', name: 'Grok Build', description: 'Sign in with Grok Build' }], _meta: { agentVersion: '2.0.25' } });
    case 'session/new':
      session = { id: crypto.randomUUID(), cwd: p.cwd, rules: p._meta?.rules, title: 'FAKE-FOLDER-CANARY a title', prompts: 0 };
      save();
      return opened(id, 'new', p, true);
    case 'session/resume':
    case 'session/load':
      if (!held(p.sessionId)) return lacks(id);
      session = JSON.parse(fs.readFileSync(file(p.sessionId), 'utf8'));
      return opened(id, method.slice(8), p, false);
    case 'session/list':
      return answer(id, { sessions: fs.readdirSync(sessions).map((name) => JSON.parse(fs.readFileSync(path.join(sessions, name), 'utf8')))
        .filter((s) => s.prompts > 0).map((s) => ({ sessionId: s.id, cwd: s.cwd, title: s.title })) });
    case 'session/set_config_option':
      current[p.configId] = p.value;
      return answer(id, { configOptions: options() });
    case 'session/prompt':
      session.prompts += 1;
      save();
      turn(id, p.prompt);
      return undefined;
    case 'session/cancel':
      session.cancelled = true;
      save();
      return cancelled?.();
    case 'session/close':
      return answer(id, {});
    default:
      return id === undefined ? undefined : fail(id, -32601, `"Method not found": ${method}`);
  }
}).on('close', () => process.exit(0));
