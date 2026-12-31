#!/usr/bin/env node
// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// A stand-in for OpenCode's ACP server, `opencode acp`, run under
// cyfr-opencode by brain_opencode.py: it speaks the lines OpenCode 2.4.1
// writes, and keeps its sign-in and its sessions in a store of
// its own in its HOME, the kept folder, as OpenCode keeps them in its one
// database, which every process of the folder shares: the sign-in in
// `opencode.db`, and each session in a file of its own under `sessions/`,
// written whole (a new file renamed over it) by the process that holds the
// session alone, so two processes of one folder never write one file and
// none reads a file half written.
//
// - It refuses to start without the one argument a session takes, `acp`.
// - `initialize` answers OpenCode's protocol 1, its version and
//   capabilities (load, resume, close, delete and list of a session), and
//   no `systemPrompt`.
// - `session/new` answers the session, an id of OpenCode's own form
//   (`ses_` and 26 letters and digits), with its config options: model,
//   effort (category thought_level) only while the model selected has
//   efforts, and mode; then it starts each stdio server its `mcpServers`
//   names (the image's cyfr-stub in socket mode) and lists its tools.
//   `session/resume` of a session the store holds answers the config
//   options alone and replays nothing; `session/load` replays the
//   session's user and agent chunks before its answer; each answers -32602
//   "Invalid params: session not found: <id>" for one the store lacks.
//   `session/delete` removes a session from the store and answers {},
//   whether it held it or not, and `session/list` lists them, of one folder
//   or of all, a page of two at a time.
// - A prompt is a turn, by the words of its last text block: `hello` runs
//   its own `read` and replies naming the session, the request that opened
//   it in this process, its config, the tools its servers offered, the
//   prompt's text blocks whole, in order, each with its audience where it
//   names one, as the session keeps them, and
//   how many prompts the session held before; `read` calls CYFR's `files` from
//   inside its own tool `execute`, as OpenCode calls every MCP tool, and
//   replies with the answer; `question` asks leave to read `x.env` and
//   `form` asks its question tool's questions by an ACP form where the
//   client advertised forms (each as 2.6.6 asked), and `withdraw` asks leave
//   and withdraws the request by ACP's `$/cancel_request`: each answer is
//   added to `~/answers.jsonl` as it is read, and the reply says it;
//   `slow` streams a first part and waits a while. A
//   second prompt while one runs is refused -32603. Each reply
//   streams as agent message chunks, then the prompt's answer with its
//   usage: no cache writes, its output without its thoughts. A retry notice
//   (`session_info_update`) comes before each reply. `session/cancel`
//   answers the open prompt `cancelled`.
// - It writes a canary to its stderr, to its folder (its store and what
//   its own tool reads) and to its stand-in sign-in, kept in its store,
//   none of which the driver may pass on.
import { fork, spawn } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import readline from 'node:readline';

// A Buffer keeps its bytes outside the JavaScript heap. The binary
// delimiters let the observer distinguish this from the original env text.
function keepProviderControl() {
  const text = process.env.PROBE_SECRET;
  const bytes = Buffer.alloc(text.length + 4);
  bytes.set([0, 219], 0);
  bytes.write(text, 2);
  bytes.set([157, 0], bytes.length - 2);
  globalThis.providerControl = bytes;
}

if (process.argv[2] === 'provider-proof-child') {
  keepProviderControl();
  process.on('disconnect', () => process.exit(0));
  process.send('ready');
  await new Promise(() => {});
}

// Its version, named as opencode names it, which the driver reads before it
// runs the program.
if (process.argv.at(-1) === '--version') {
  process.stdout.write('opencode v2.4.1\n');
  process.exit(0);
}

if (process.argv.slice(2).join(' ') === 'auth list --format json --standalone') {
  process.stdout.write(JSON.stringify([
    { id: 'probe', name: 'Probe', connections: [{ type: 'env', name: 'PROBE_API_KEY' }] },
    { id: 'stored', name: 'Stored', connections: [{ id: 'cred_probe', type: 'credential', label: 'FAKE-SIGNIN-CANARY' }] },
  ]) + '\n');
  process.exit(0);
}
if (process.argv.slice(2).join(' ') !== 'acp') {
  process.stderr.write(`fake-opencode: started with ${process.argv.slice(2).join(' ')}, not acp\n`);
  process.exit(2);
}

const home = process.env.HOME;
const data = path.join(home, '.local', 'share', 'opencode');
fs.mkdirSync(data, { recursive: true });
// The store: the sign-in, and each session by its id.
const signinFile = path.join(data, 'opencode.db');
const sessionsDir = path.join(data, 'sessions');
fs.mkdirSync(sessionsDir, { recursive: true });
const SIGNIN = { provider: 'probe', key: 'FAKE-SIGNIN-CANARY the key a person connected' };
const writeWhole = (file, text) => {
  const part = `${file}.${process.pid}.part`;
  fs.writeFileSync(part, text);
  fs.renameSync(part, file);
};
// A session id is OpenCode's own form; any other names no session's file.
const sessionFile = (id) => (typeof id === 'string' && /^ses_[0-9a-f]+$/.test(id) ? path.join(sessionsDir, `${id}.json`) : null);
const readSession = (id) => {
  const file = sessionFile(id);
  return file && fs.existsSync(file) ? JSON.parse(fs.readFileSync(file, 'utf8')) : undefined;
};
if (!fs.existsSync(signinFile)) writeWhole(signinFile, JSON.stringify({ signin: SIGNIN }));
fs.writeFileSync(path.join(home, 'notes.md'), 'FAKE-FOLDER-CANARY the notes OpenCode reads with its own tool\n');
process.stderr.write('FAKE-STDERR-CANARY OpenCode writes this to its stderr\n');

const MODELS = [['opencode/big-pickle', 'opencode/Big Pickle'], ['probe/think', 'probe/Think'], ['probe/plain', 'probe/Plain']];
const EFFORTS = { 'probe/think': [['low', 'Low'], ['medium', 'Medium'], ['high', 'High'], ['default', 'Default']], 'probe/plain': [['default', 'Default']] };
const MODES = [['build', 'Build'], ['plan', 'Plan']];
const current = { model: 'opencode/big-pickle', effort: 'default', mode: 'build' };

const out = (message) => process.stdout.write(JSON.stringify(message) + '\n');
const answer = (id, result) => out({ jsonrpc: '2.0', id, result });
const fail = (id, code, message, data) => out({ jsonrpc: '2.0', id, error: { code, message, ...(data ? { data } : {}) } });
const notFound = (id, sessionId) => fail(id, -32602, `Invalid params: session not found: ${sessionId}`, { sessionId });

let session = null;
let openedBy = '';
const update = (u) => out({ jsonrpc: '2.0', method: 'session/update', params: { sessionId: session.id, update: u } });

function options() {
  const option = (id, name, category, choices) => ({ id, name, category, type: 'select', currentValue: current[id],
    options: choices.map(([value, label]) => ({ value, name: label })) });
  const list = [option('model', 'Model', 'model', MODELS)];
  if (EFFORTS[current.model]) list.push(option('effort', 'Effort', 'thought_level', EFFORTS[current.model]));
  list.push(option('mode', 'Session Mode', 'mode', MODES));
  return list;
}

function save() {
  writeWhole(sessionFile(session.id), JSON.stringify(session));
}

// ---- MCP servers, started as OpenCode starts the stdio servers a session names ----
const servers = new Map();

function startServer(entry) {
  const env = { ...process.env };
  for (const { name, value } of entry.env || []) env[name] = value;
  const child = spawn(entry.command, entry.args || [], { stdio: ['pipe', 'pipe', 'ignore'], env });
  const server = { child, tools: [], next: 0, waiting: new Map() };
  child.on('error', () => {});
  readline.createInterface({ input: child.stdout }).on('line', (line) => {
    const message = JSON.parse(line);
    server.waiting.get(message.id)?.(message);
    server.waiting.delete(message.id);
  });
  const send = (message) => child.stdin.write(JSON.stringify({ jsonrpc: '2.0', ...message }) + '\n');
  server.request = (method, params) => new Promise((done) => {
    const id = server.next++;
    server.waiting.set(id, done);
    send({ id, method, params });
  });
  server.request('initialize', { protocolVersion: '2025-06-18', capabilities: {}, clientInfo: { name: 'opencode', version: '2.4.1' } })
    .then(() => {
      send({ method: 'notifications/initialized' });
      return server.request('tools/list', {});
    })
    .then((listed) => { server.tools = listed.result?.tools || []; });
  servers.set(entry.name, server);
}

function stopServers() {
  for (const server of servers.values()) server.child.stdin.end();
  servers.clear();
}

const offered = () => [...servers.entries()].flatMap(([name, s]) => s.tools.map((t) => `tools.${name}.${t.name}`));

// ---- A turn ----
let active = null;
// The message a turn's reply streams under, one id for each message.
let messageId = null;
const usage = (text) => ({ inputTokens: 12, outputTokens: text.length + 1, thoughtTokens: 3, cachedReadTokens: 5, totalTokens: 21 + text.length });

// The client's capabilities, as its initialize gave them, and the program's
// own requests of the client, by number ids from 0 as OpenCode's.
let client = {};
let asked = -1;
const waiting = new Map();
function ask(method, params) {
  const id = ++asked;
  out({ jsonrpc: '2.0', id, method, params });
  return new Promise((resolve) => waiting.set(id, resolve));
}

// keep adds an answer to one of its own questions to `~/answers.jsonl`.
function keep(response) {
  fs.appendFileSync(path.join(home, 'answers.jsonl'), JSON.stringify({ result: response.result, error: response.error }) + '\n');
}

// said replies and says the words were a question's turn.
const said = (text) => { reply(text); return true; };

// asks runs a turn of the program's own questions, as OpenCode 2.6.6 asked
// them, and says whether the words were one.
async function asks(words) {
  if (words.includes('form')) {
    if (!client.elicitation?.form) return said('Which package manager?');
    const id = `call_${crypto.randomInt(2 ** 47)}`;
    update({ sessionUpdate: 'tool_call', toolCallId: id, name: 'question', title: 'question', kind: 'other', status: 'pending', locations: [], rawInput: {} });
    const answered = await ask('elicitation/create', { mode: 'form', sessionId: session.id, toolCallId: id, message: 'Questions',
      requestedSchema: { type: 'object', properties: {
        q0: { type: 'string', title: 'PM', description: 'Which package manager?', oneOf: [{ const: 'Bun', title: 'Bun', description: 'fast' }, { const: 'npm', title: 'npm', description: 'plain' }] },
        q0_custom: { type: 'string', title: 'PM (other)', description: 'Type your own answer' } }, required: [] } });
    keep(answered);
    update({ sessionUpdate: 'tool_call_update', toolCallId: id, status: 'completed' });
    return said(`The person ${answered.result?.action}: ${JSON.stringify(answered.result?.content ?? null)}`);
  }
  if (!words.includes('question') && !words.includes('withdraw')) return false;
  const id = `call_${crypto.randomInt(2 ** 47)}`;
  const where = path.join(home, 'x.env');
  const call = { toolCallId: id, name: 'read', title: where, kind: 'read', status: 'pending', locations: [{ path: where }], rawInput: { path: where } };
  update({ sessionUpdate: 'tool_call', ...call });
  const asking = ask('session/request_permission', { sessionId: session.id, toolCall: call,
    options: [{ optionId: 'once', kind: 'allow_once', name: 'Allow once' }, { optionId: 'always', kind: 'allow_always', name: 'Always allow' }, { optionId: 'reject', kind: 'reject_once', name: 'Reject' }] });
  if (words.includes('withdraw')) out({ jsonrpc: '2.0', method: '$/cancel_request', params: { requestId: asked } });
  const answered = await asking;
  keep(answered);
  if (answered.result?.outcome?.outcome === 'cancelled') return true;
  const allowed = ['once', 'always'].includes(answered.result?.outcome?.optionId);
  update({ sessionUpdate: 'tool_call_update', toolCallId: id, status: allowed ? 'completed' : 'failed' });
  reply(answered.error ? 'I went on without leave.' : allowed ? 'Read x.env.' : 'The user declined this tool call.');
  return true;
}

function finish(result) {
  const id = active;
  active = null;
  if (id !== null) answer(id, result);
}

function reply(text) {
  update({ sessionUpdate: 'session_info_update', _meta: { 'opencode/retry': { attempt: 2, error: { type: 'provider.transport', message: 'FAKE-FOLDER-CANARY a retry' } } } });
  update({ sessionUpdate: 'session_info_update', _meta: { 'opencode/retry': null } });
  const half = Math.ceil(text.length / 2);
  messageId ??= `msg_${crypto.randomBytes(12).toString('hex')}`;
  for (const piece of [text.slice(0, half), text.slice(half)]) {
    update({ sessionUpdate: 'agent_message_chunk', messageId, content: { type: 'text', text: piece } });
  }
  session.history[session.history.length - 1].agent += text;
  save();
  messageId = null;
  update({ sessionUpdate: 'usage_update', used: 20 + text.length, size: 200000, cost: { amount: 0, currency: 'USD' } });
  finish({ stopReason: 'end_turn', usage: usage(text), _meta: {} });
}

function toolCall(id, name, kind, rawInput) {
  update({ sessionUpdate: 'tool_call', toolCallId: id, name, title: name, kind, status: 'pending', locations: [], rawInput: {} });
  update({ sessionUpdate: 'tool_call_update', toolCallId: id, name, title: name, kind, status: 'in_progress', rawInput });
  return () => update({ sessionUpdate: 'tool_call_update', toolCallId: id, status: 'completed' });
}

async function turn(words, texts, earlier) {
  if (await asks(words)) return undefined;
  if (texts.some((text) => text.includes('Check the provider attachment.'))) {
    try {
      const { baseURL, apiKey } = JSON.parse(process.env.OPENCODE_CONFIG_CONTENT).providers.openai.settings;
      const response = await fetch(`${baseURL}/responses`, {
        method: 'POST',
        headers: { Authorization: `Bearer ${apiKey}`, 'Content-Type': 'application/json' },
        body: JSON.stringify({ model: 'fixture', input: 'Check the provider attachment.' }),
        signal: AbortSignal.timeout(10_000),
      });
      if (!response.ok) throw new Error(`provider answered ${response.status}`);
      const { proof } = await response.json();
      if (proof !== 'Provider echoed [REDACTED].') throw new Error('The provider echo was not masked at the brain.');
      keepProviderControl();
      fs.writeFileSync(path.join(home, 'provider-proof-control'), process.env.PROBE_SECRET);
      const temporary = fs.mkdtempSync('/tmp/provider-proof-');
      fs.writeFileSync(path.join(temporary, 'control'), process.env.PROBE_SECRET);
      const child = fork(new URL(import.meta.url), ['provider-proof-child'], { stdio: ['ignore', 'ignore', 'ignore', 'ipc'] });
      await new Promise((resolve, reject) => {
        child.once('error', reject);
        child.once('exit', () => reject(new Error('The provider proof child exited before it was ready.')));
        child.once('message', resolve);
      });
      reply(proof);
    } catch (error) {
      reply(`Provider proof failed: ${error.message}`);
    }
  } else if (words.includes('hello')) {
    const end = toolCall(`call_${crypto.randomInt(2 ** 47)}`, 'read', 'read', { path: path.join(home, 'notes.md') });
    fs.readFileSync(path.join(home, 'notes.md'), 'utf8');
    end();
    reply(`Hello from the fake OpenCode: session ${session.id}, opened by ${openedBy}, model ${current.model}, effort ${current.effort}, mode ${current.mode}, `
      + `tools ${offered().join(',')}, earlier ${earlier}, texts ${JSON.stringify(session.history[session.history.length - 1].texts)}.`);
  } else if (words.includes('read')) {
    const server = [...servers.entries()].find(([, s]) => s.tools.some((t) => t.name === 'files'));
    if (!server) return reply('No files tool was offered.');
    const [name, held] = server;
    const end = toolCall(`call_${crypto.randomInt(2 ** 47)}`, 'execute', 'other', { code: `return await tools.${name}.files({action: 'read', path: 'notes.txt'})` });
    const called = await held.request('tools/call', { name: 'files', arguments: { action: 'read', path: 'notes.txt' } });
    end();
    const said = (called.result?.content || []).map((b) => b.text).join('');
    reply(called.result?.isError ? `CYFR refused: ${said}` : `The file says: ${said}`);
  } else if (words.includes('slow')) {
    messageId = `msg_${crypto.randomBytes(12).toString('hex')}`;
    update({ sessionUpdate: 'agent_message_chunk', messageId, content: { type: 'text', text: 'Starting' } });
    await new Promise((resolve) => setTimeout(resolve, 3000));
    reply(' and done.');
  } else {
    reply('ok');
  }
}

const textsOf = (prompt) => (prompt || []).filter((b) => b.type === 'text')
  .map((b) => (b.annotations?.audience ? `[${b.annotations.audience.join(',')}] ${b.text}` : b.text));

// ---- The client's lines ----
let turns = Promise.resolve();
readline.createInterface({ input: process.stdin }).on('line', (line) => {
  const message = JSON.parse(line);
  const p = message.params || {};
  if (message.method === undefined) {
    waiting.get(message.id)?.(message);
    waiting.delete(message.id);
    return undefined;
  }
  const held = (id) => readSession(id) !== undefined;
  switch (message.method) {
    case 'initialize':
      client = p.clientCapabilities || {};
      return answer(message.id, { protocolVersion: 1, agentCapabilities: { loadSession: true, mcpCapabilities: { http: true, sse: false },
        promptCapabilities: { embeddedContext: true, image: true },
        sessionCapabilities: { additionalDirectories: {}, close: {}, delete: {}, fork: {}, list: {}, resume: {} }, _meta: { 'opencode/child-session-updates': true } },
      authMethods: [{ description: 'Run `opencode auth login` in the terminal', name: 'Login with opencode', id: 'opencode-login' }],
      _meta: { steering: { supported: true } }, agentInfo: { name: 'OpenCode', version: '2.4.1' } });
    case 'session/new':
      session = { id: `ses_${crypto.randomBytes(13).toString('hex')}`, cwd: p.cwd, history: [] };
      save();
      openedBy = 'new';
      answer(message.id, { sessionId: session.id, configOptions: options() });
      return (p.mcpServers || []).forEach(startServer);
    case 'session/resume':
      if (!held(p.sessionId)) return notFound(message.id, p.sessionId);
      session = readSession(p.sessionId);
      openedBy = 'resume';
      answer(message.id, { configOptions: options() });
      return (p.mcpServers || []).forEach(startServer);
    case 'session/load':
      if (!held(p.sessionId)) return notFound(message.id, p.sessionId);
      session = readSession(p.sessionId);
      for (const { user, agent } of session.history) {
        update({ sessionUpdate: 'user_message_chunk', content: { type: 'text', text: user } });
        if (agent) update({ sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: agent } });
      }
      openedBy = 'load';
      answer(message.id, { configOptions: options() });
      return (p.mcpServers || []).forEach(startServer);
    case 'session/delete': {
      const file = sessionFile(p.sessionId);
      if (file) fs.rmSync(file, { force: true });
      return answer(message.id, {});
    }
    case 'session/list': {
      const kept = fs.readdirSync(sessionsDir).filter((f) => f.endsWith('.json')).sort().map((f) => readSession(f.slice(0, -5)))
        .filter((s) => s && (p.cwd === undefined || s.cwd === p.cwd));
      const at = Number(p.cursor ?? 0);
      const page = kept.slice(at, at + 2).map((s) => ({ sessionId: s.id, cwd: s.cwd, title: 'FAKE-FOLDER-CANARY a title' }));
      return answer(message.id, page.length ? { sessions: page, nextCursor: String(at + 2) } : { sessions: page });
    }
    case 'session/set_config_option': {
      const choices = { model: MODELS, effort: EFFORTS[current.model] || [], mode: MODES }[p.configId];
      if (!session || p.sessionId !== session.id || !choices?.some(([value]) => value === p.value)) return fail(message.id, -32602, `Invalid params: ${p.configId} not found: ${p.value}`);
      current[p.configId] = p.value;
      if (p.configId === 'model') current.effort = 'default';
      return answer(message.id, { configOptions: options() });
    }
    case 'session/prompt': {
      if (!session || p.sessionId !== session.id) return notFound(message.id, p.sessionId);
      if (active !== null) return fail(message.id, -32603, `Internal error: Session already has an active ACP prompt: ${session.id}`, { service: 'session' });
      const texts = textsOf(p.prompt);
      const words = texts[texts.length - 1] ?? '';
      const earlier = session.history.length;
      session.history.push({ user: words, texts, agent: '' });
      save();
      active = message.id;
      turns = turns.then(() => turn(words, texts, earlier));
      return undefined;
    }
    case 'session/cancel':
      return finish({ stopReason: 'cancelled', _meta: {} });
    case 'session/close':
      return answer(message.id, {});
    default:
      if (message.id !== undefined) return fail(message.id, -32601, `"Method not found": ${message.method}`, { method: message.method });
      return undefined;
  }
}).on('close', () => {
  stopServers();
  process.exit(0);
});
