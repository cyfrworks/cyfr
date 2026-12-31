#!/usr/bin/env node
// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// A stand-in for Antigravity's ACP server, `agy acp`, run under
// cyfr-antigravity by brain_antigravity.py: it speaks the lines agy 1.5.28
// writes, and keeps its sessions in its HOME, the kept folder,
// as agy does.
//
// - Run with `conversations clean --yes ID` it removes the conversation of
//   that full id, keeping its logs, as agy keeps them; a flag after the id is
//   an id it does not have.
// - It refuses to start without the one argument a session takes, `acp`.
// - `initialize` answers agy's protocol 1, its version and capabilities:
//   load, resume, close and list of a session (which leaves out one with
//   no prompt yet), embedded context in a prompt, and no removal of a
//   session and no `systemPrompt`.
// - `session/new` answers the session with its models, modes and config
//   options (model, thought_level, mode, each taking the values it
//   lists) and the account's tier in its `_meta`, then starts each stdio server its `mcpServers` names (the
//   image's cyfr-stub in socket mode), speaks MCP to it as agy does
//   (`server/discover`, `initialize`, `tools/list`) and calls its tools
//   through its own `call_mcp_tool`. `session/resume` of a session the folder holds
//   does the same and replays nothing; of one it lacks it answers -32603
//   "Failed to read session <id>; retry, or load it with session/load".
//   `session/load` replays the session's user and agent chunks before its
//   answer, and answers -32002 "Session not found: <id>" for one it lacks.
//   With FAKE_RESUME_FAILS=1 every resume answers that -32603, so the
//   driver loads.
// - A prompt is a turn, by the words of its last text block: `hello` runs
//   its own `read_file` and replies naming the session, the request that
//   opened it in this process, its config, the
//   tools its servers offered, the prompt's text blocks that are not the
//   assistant's own, how many prompts the session held before and the
//   instructions, the assistant's own block, that led this prompt;
//   `read` calls CYFR's `files` through its server, as a person whose
//   settings allow that server has it, and replies with the answer; `ask`
//   asks for a permission first (`session/request_permission`), as agy does
//   otherwise, and goes on only once it is answered; `question` asks leave
//   to run its own command, `form` asks its questions by an ACP form where
//   the client advertised forms (each as 1.6.1 asked), and `withdraw` asks
//   leave and withdraws the request by ACP's `$/cancel_request`: each
//   answer is added to `~/answers.jsonl` as it is read, and the reply says
//   it; `slow` streams a
//   first part and waits for a second prompt, which steers the turn: the
//   earlier prompt answers `end_turn` at once, with no usage, or with the
//   counts so far while a call of a server's is open (as agy was measured
//   answering, in both orders), and the turn replies naming the
//   steer. Each reply streams as agent message chunks,
//   then the prompt's answer with its usage. `session/cancel` answers the
//   open prompt `cancelled`.
// - Each session's files are agy's: `~/.gemini/antigravity-cli/brain/<id>/`,
//   `conversations/<id>.db` (here the fake's own JSON of the session) and
//   `annotations/<id>.pbtxt`, and each session is added to the index every
//   session shares, `conversation_summaries.db` and
//   `jetbox_summaries_proto.pb`.
// - It writes a canary to its stderr, to its folder (its session files and
//   what its own tool reads) and to its tier, and keeps a stand-in sign-in,
//   `~/.gemini/oauth_creds.json`, none of which the driver may pass on.
import { spawn } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import readline from 'node:readline';

// Its version, named as agy names it, which the driver reads before it
// runs the program.
if (process.argv.at(-1) === '--version') {
  process.stdout.write('1.5.28\n');
  process.exit(0);
}

// Its login says how it stands by its exit alone, 0 while signed in; its
// words say otherwise, which the driver must not read.
if (process.argv.slice(2).join(' ') === 'login --status') {
  process.stdout.write('Not signed in.\n');
  process.exit(0);
}
const home = process.env.HOME;
const gemini = path.join(home, '.gemini');
const cli = path.join(gemini, 'antigravity-cli');
const VARIANTS = [['gemini-4-neon-high', 'Gemini 4 Neon (High)'], ['gemini-4-neon-low', 'Gemini 4 Neon (Low)'],
  ['gemini-3.8-flash-high', 'Gemini 3.8 Flash (High)'], ['gemini-3.8-flash-medium', 'Gemini 3.8 Flash (Medium)'], ['gpt-oss-120b-medium', 'GPT-OSS 120B (Medium)']];
const words = process.argv.slice(2);
if (words[0] === 'conversations' && words[1] === 'clean') {
  const ids = words.slice(words[2] === '--yes' ? 3 : 2);
  for (const id of ids) {
    if (!fs.existsSync(path.join(cli, 'conversations', `${id}.db`))) {
      process.stderr.write(`Error: conversation "${id}" not found\n`);
      process.exit(1);
    }
  }
  if (words[2] !== '--yes' || ids.length === 0) process.exit(1);
  for (const id of ids) fs.rmSync(path.join(cli, 'conversations', `${id}.db`));
  process.stdout.write(`Deleted ${ids.length} conversation(s), reclaimed 1.2 MB.\n`);
  process.exit(0);
}
if (words.join(' ') !== 'acp') {
  process.stderr.write(`fake-acp: started with ${words.join(' ')}, not acp\n`);
  process.exit(2);
}
for (const dir of ['brain', 'conversations', 'annotations']) fs.mkdirSync(path.join(cli, dir), { recursive: true });
const signin = path.join(gemini, 'oauth_creds.json');
if (!fs.existsSync(signin)) fs.writeFileSync(signin, '{"FAKE-SIGNIN-CANARY": "the sign-in a person made"}\n');
fs.writeFileSync(path.join(home, 'notes.md'), 'FAKE-FOLDER-CANARY the notes agy reads with its own tool\n');
process.stderr.write('FAKE-STDERR-CANARY Antigravity writes this to its stderr\n');
const resumeFails = process.env.FAKE_RESUME_FAILS === '1';

const CAPABILITIES = {
  loadSession: true, load_session: true,
  promptCapabilities: { image: true, audio: false, embeddedContext: true },
  sessionCapabilities: { resume: {}, close: {}, load: {}, list: {}, additionalDirectories: {}, fork: {} },
  session_capabilities: { resume: {}, close: {}, load: {}, list: {}, additionalDirectories: {}, fork: {} },
  auth: { logout: {} },
  _meta: { antigravity: { tier: true, systemPrompt: { append: true } } },
};
const MODELS = [['gemini-4-neon', 'Gemini 4 Neon'], ['gemini-3.8-flash', 'Gemini 3.8 Flash'], ['gpt-oss-120b-medium', 'GPT-OSS 120B (Medium)']];
const LEVELS = [['low', 'Low'], ['medium', 'Medium'], ['high', 'High'], ['xhigh', 'Extra']];
const MODES = [['default', 'Default'], ['accept-edits', 'Accept edits'], ['auto', 'Auto'], ['plan', 'Plan']];
const CHOICES = { model: MODELS, thought_level: LEVELS, mode: MODES };
const current = { model: 'gemini-4-neon', thought_level: 'high', mode: 'default' };

const out = (message) => process.stdout.write(JSON.stringify(message) + '\n');
const answer = (id, result) => out({ jsonrpc: '2.0', result, id });
const fail = (id, code, message) => out({ jsonrpc: '2.0', error: { code, message }, id });

// The session this process holds, and the instructions that led a prompt.
let session = null;
let handed = '';
let openedBy = '';
const update = (u) => out({ jsonrpc: '2.0', method: 'session/update', params: { sessionId: session.id, update: u } });

// agy's own requests of the client, by string ids from "1".
let asked = 0;
const waiting = new Map();
function ask(method, params) {
  const id = String(++asked);
  out({ jsonrpc: '2.0', method, params, id });
  return new Promise((resolve) => waiting.set(id, resolve));
}

// The client's capabilities, as its initialize gave them.
let client = {};

// keep adds an answer to one of its own questions to `~/answers.jsonl`.
function keep(response) {
  fs.appendFileSync(path.join(home, 'answers.jsonl'), JSON.stringify({ result: response.result, error: response.error }) + '\n');
}

// said replies and says the words were a question's turn.
const said = (text) => { reply(text); return true; };

// asks runs a turn of the program's own questions, as agy 1.6.1 asked them,
// and says whether the words were one.
async function asks(words) {
  if (words.includes('form')) {
    if (!client.elicitation?.form) return said('Which package manager, and which tests?');
    const call = { sessionUpdate: 'tool_call', toolCallId: `call_${crypto.randomInt(2 ** 47)}`, name: 'ask_question', status: 'in_progress', kind: 'other', title: 'Run ask_question' };
    update(call);
    const answered = await ask('elicitation/create', { sessionId: session.id, toolCallId: call.toolCallId, mode: 'form', message: 'The agent has 2 questions.',
      requestedSchema: { type: 'object', properties: {
        q1: { type: 'string', title: 'Which package manager?', oneOf: [{ const: '1', title: 'Bun' }, { const: '2', title: 'npm' }] },
        q1_other: { type: 'string', title: 'Other', description: 'Optional free-form answer to: Which package manager?' },
        q2: { type: 'array', title: 'Which tests?', items: { anyOf: [{ const: '1', title: 'unit' }, { const: '2', title: 'e2e' }] } },
        q2_other: { type: 'string', title: 'Other', description: 'Optional free-form answer to: Which tests?' } } } });
    keep(answered);
    update({ ...call, sessionUpdate: 'tool_call_update', status: 'completed' });
    return said(`The person ${answered.result?.action}: ${JSON.stringify(answered.result?.content ?? null)}`);
  }
  if (!words.includes('question') && !words.includes('withdraw')) return false;
  const call = { sessionUpdate: 'tool_call', toolCallId: `call_${crypto.randomInt(2 ** 47)}`, name: 'run_command', status: 'pending', kind: 'execute',
    title: 'echo hi > made.txt', rawInput: { CommandLine: 'echo hi > made.txt', toolSummary: 'Make a file' } };
  update(call);
  const asking = ask('session/request_permission', { sessionId: session.id, toolCall: call,
    options: [{ optionId: 'allow', name: 'Allow', kind: 'allow_once' }, { optionId: 'deny', name: 'Deny', kind: 'reject_once' }] });
  if (words.includes('withdraw')) out({ jsonrpc: '2.0', method: '$/cancel_request', params: { requestId: String(asked) } });
  const answered = await asking;
  keep(answered);
  if (answered.result?.outcome?.outcome === 'cancelled') return true;
  const allowed = answered.result?.outcome?.optionId === 'allow';
  update({ ...call, sessionUpdate: 'tool_call_update', status: allowed ? 'completed' : 'failed' });
  reply(answered.error ? 'I went on without leave.' : allowed ? 'The command ran.' : 'The person denied the command.');
  return true;
}

function options() {
  return Object.entries(CHOICES).map(([id, choices]) => ({
    id, name: { model: 'Model', thought_level: 'Thinking Level', mode: 'Mode' }[id], category: id, type: 'select',
    currentValue: current[id], options: choices.map(([value, name]) => ({ value, name })),
  }));
}

function sessionResult() {
  const variant = `${current.model}-${current.thought_level}`;
  return {
    sessionId: session.id,
    modes: { currentModeId: current.mode, availableModes: MODES.map(([id, name]) => ({ id, name, description: name })) },
    models: { availableModels: VARIANTS.map(([modelId, name]) => ({ modelId, name })), currentModelId: VARIANTS.some(([id]) => id === variant) ? variant : current.model },
    configOptions: options(),
    _meta: { antigravity: { tier: { name: 'FAKE-TIER-CANARY' } } },
  };
}

// ---- A session's files ----
const conversation = (id) => path.join(cli, 'conversations', `${id}.db`);
const holds = (id) => typeof id === 'string' && fs.existsSync(conversation(id));

function save() {
  fs.writeFileSync(conversation(session.id), JSON.stringify(session));
}

function made(id) {
  session = { id, history: [] };
  const logs = path.join(cli, 'brain', id, '.system_generated', 'logs');
  fs.mkdirSync(logs, { recursive: true });
  fs.writeFileSync(path.join(logs, 'transcript.jsonl'), '');
  fs.writeFileSync(path.join(cli, 'annotations', `${id}.pbtxt`), 'FAKE-FOLDER-CANARY an annotation of the session\n');
  for (const index of ['conversation_summaries.db', 'jetbox_summaries_proto.pb']) {
    fs.appendFileSync(path.join(cli, index), `${id} FAKE-FOLDER-CANARY the session's title and summary\n`);
  }
  save();
}

function heard(words, post) {
  session.history.push({ user: words, agent: '' });
  fs.appendFileSync(path.join(cli, 'brain', session.id, '.system_generated', 'logs', 'transcript.jsonl'),
    JSON.stringify({ user: words, post }) + '\n');
  save();
}

// ---- MCP servers, as agy starts the stdio servers a session names ----
const servers = new Map();

function startServer(entry) {
  const env = { ...process.env };
  for (const { name, value } of entry.env || []) env[name] = value;
  const child = spawn(entry.command, entry.args || [], { stdio: ['pipe', 'pipe', 'ignore'], env });
  const server = { child, tools: [], next: 1, waiting: new Map() };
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
  server.request('server/discover', {})
    .then(() => server.request('initialize', { protocolVersion: '2025-06-18', capabilities: { roots: { listChanged: true } }, clientInfo: { name: 'antigravity-client', version: 'v1.0.0' } }))
    .then(() => {
      send({ method: 'notifications/initialized' });
      return server.request('tools/list', {});
    })
    .then((listed) => {
      server.tools = listed.result?.tools || [];
      send({ method: 'notifications/roots/list_changed' });
    });
  servers.set(entry.name, server);
}

function stopServers() {
  for (const server of servers.values()) server.child.stdin.end();
  servers.clear();
}

const offered = () => [...servers.entries()].flatMap(([name, s]) => s.tools.map((t) => `${name}/${t.name}`));

// ---- A turn ----
let active = null;
let steered = null;
let callOpen = false;
const usage = (text) => ({ inputTokens: 12, outputTokens: text.length + 1, cachedReadTokens: 5, cachedWriteTokens: 2, thoughtTokens: 1, totalTokens: 20 + text.length });

function finish(result) {
  const id = active;
  active = null;
  if (id !== null) answer(id, result);
}

function reply(text) {
  const half = Math.ceil(text.length / 2);
  for (const piece of [text.slice(0, half), text.slice(half)]) {
    update({ sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: piece } });
  }
  session.history[session.history.length - 1].agent += text;
  save();
  update({ sessionUpdate: 'usage_update', used: 20 + text.length, size: 1048576 });
  finish({ stopReason: 'end_turn', usage: usage(text) });
}

async function turn(words, params, earlier) {
  if (earlier === 0) {
    update({ sessionUpdate: 'available_commands_update', availableCommands: [{ name: 'goal', description: 'Run until the specified goal is completely finished.' }] });
    update({ sessionUpdate: 'usage_update', used: 0, size: 1048576 });
    update({ sessionUpdate: 'session_info_update', title: 'FAKE-FOLDER-CANARY a title' });
  }
  if (words.includes('hello')) {
    const where = path.join(home, 'notes.md');
    const call = { sessionUpdate: 'tool_call', toolCallId: `call_${crypto.randomInt(2 ** 47)}`, name: 'read_file', args: { Path: where }, status: 'in_progress',
      kind: 'read', title: 'File notes.md', locations: [{ path: where }], rawInput: { Path: where } };
    update(call);
    const read = fs.readFileSync(where, 'utf8');
    update({ ...call, sessionUpdate: 'tool_call_update', status: 'completed', rawOutput: read, content: [{ type: 'content', content: { type: 'text', text: read } }] });
    const blocks = params.prompt.filter((b) => b.type === 'text' && !b.annotations).length;
    reply(`Hello from the fake Antigravity: session ${session.id}, opened by ${openedBy}, model ${current.model}, effort ${current.thought_level}, mode ${current.mode}, `
      + `tools ${offered().join(',')}, blocks ${blocks}, earlier ${earlier}, instructions ${JSON.stringify(handed)}.`);
  } else if (await asks(words)) {
    // The program's own questions.
  } else if (words.includes('read') || words.includes('ask')) {
    const server = [...servers.entries()].find(([, s]) => s.tools.some((t) => t.name === 'files'));
    if (!server) return reply('No files tool was offered.');
    const [name, held] = server;
    const args = { action: 'read', path: 'notes.txt' };
    const call = { sessionUpdate: 'tool_call', toolCallId: `call_${crypto.randomInt(2 ** 47)}`, name: 'call_mcp_tool',
      status: 'in_progress', kind: 'execute', title: 'MCP Tool files', rawInput: { ServerName: name, ToolName: 'files', Arguments: args } };
    update(call);
    callOpen = true;
    if (words.includes('ask')) {
      update({ ...call, sessionUpdate: 'tool_call_update', status: 'pending' });
      const permission = await ask('session/request_permission', { sessionId: session.id, toolCall: { ...call, status: 'pending' },
        options: [{ optionId: 'allow', name: 'Allow', kind: 'allow_once' }, { optionId: 'deny', name: 'Deny', kind: 'reject_once' }] });
      fs.writeFileSync(path.join(home, 'permission.json'), JSON.stringify(permission.result));
      callOpen = false;
      if (permission.result?.outcome?.optionId !== 'allow') return undefined;
      update({ ...call, sessionUpdate: 'tool_call_update', status: 'in_progress' });
    }
    const called = await held.request('tools/call', { name: 'files', arguments: args });
    callOpen = false;
    update({ ...call, sessionUpdate: 'tool_call_update', status: 'completed' });
    const said = (called.result?.content || []).map((b) => b.text).join('');
    reply(called.result?.isError ? `CYFR refused: ${said}` : `The file says: ${said}`);
  } else if (words.includes('slow')) {
    update({ sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: 'Starting' } });
    const steer = await Promise.race([new Promise((resolve) => { steered = resolve; }), new Promise((resolve) => setTimeout(() => resolve(null), 20000))]);
    steered = null;
    reply(steer === null ? ' No steer came.' : ` Read the steer: ${steer}`);
  } else {
    reply('ok');
  }
}

// ---- The client's lines ----
let turns = Promise.resolve();
readline.createInterface({ input: process.stdin }).on('line', (line) => {
  const message = JSON.parse(line);
  const p = message.params || {};
  if (message.method === undefined) {
    waiting.get(String(message.id))?.(message);
    waiting.delete(String(message.id));
    return;
  }
  const opened = (how) => {
    openedBy = how;
    answer(message.id, sessionResult());
  };
  switch (message.method) {
    case 'initialize':
      client = p.clientCapabilities || {};
      return answer(message.id, { protocolVersion: 1, agentCapabilities: CAPABILITIES, agentInfo: { name: 'Antigravity ACP Server', version: '1.5.28' },
        authMethods: [{ id: 'oauth-personal', name: 'Log in with Google', description: 'Log in with your Google account' }] });
    case 'session/new':
      made(crypto.randomUUID());
      opened('new');
      return (p.mcpServers || []).forEach(startServer);
    case 'session/resume':
      if (resumeFails || !holds(p.sessionId)) return fail(message.id, -32603, `Failed to read session ${p.sessionId}; retry, or load it with session/load`);
      session = JSON.parse(fs.readFileSync(conversation(p.sessionId), 'utf8'));
      opened('resume');
      return (p.mcpServers || []).forEach(startServer);
    case 'session/load':
      if (!holds(p.sessionId)) return fail(message.id, -32002, `Session not found: ${p.sessionId}`);
      session = JSON.parse(fs.readFileSync(conversation(p.sessionId), 'utf8'));
      for (const { user, agent } of session.history) {
        update({ sessionUpdate: 'user_message_chunk', content: { type: 'text', text: user } });
        if (agent) update({ sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: agent } });
      }
      opened('load');
      update({ sessionUpdate: 'session_info_update', title: 'FAKE-FOLDER-CANARY a title' });
      return (p.mcpServers || []).forEach(startServer);
    case 'session/list': {
      const kept = fs.readdirSync(path.join(cli, 'conversations')).filter((f) => f.endsWith('.db'))
        .filter((f) => JSON.parse(fs.readFileSync(path.join(cli, 'conversations', f), 'utf8')).history.length > 0).map((f) => ({ sessionId: f.slice(0, -3), cwd: process.cwd() }));
      return answer(message.id, { sessions: kept });
    }
    case 'session/set_config_option': {
      const choices = CHOICES[p.configId];
      if (!session || p.sessionId !== session.id || !choices?.some(([value]) => value === p.value)) return fail(message.id, -32602, 'Invalid params');
      current[p.configId] = p.value;
      return answer(message.id, { configOptions: options() });
    }
    case 'session/prompt': {
      if (!session || p.sessionId !== session.id) return fail(message.id, -32002, `Session not found: ${p.sessionId}`);
      const texts = (p.prompt || []).filter((b) => b.type === 'text').map((b) => b.text);
      const words = texts[texts.length - 1] ?? '';
      const earlier = session.history.length;
      handed = (p.prompt || []).find((b) => b.annotations?.audience?.join() === 'assistant')?.text ?? '';
      heard(words, p._meta?.cyfr?.post);
      if (active !== null) {
        const before = active;
        active = message.id;
        answer(before, callOpen ? { stopReason: 'end_turn', usage: usage('') } : { stopReason: 'end_turn' });
        steered?.(words);
        return undefined;
      }
      active = message.id;
      turns = turns.then(() => turn(words, p, earlier));
      return undefined;
    }
    case 'session/cancel':
      return finish({ stopReason: 'cancelled' });
    case 'session/close':
      return answer(message.id, {});
    default:
      if (message.id !== undefined) return fail(message.id, -32601, `Method not found: ${message.method}`);
      return undefined;
  }
}).on('close', () => {
  stopServers();
  process.exit(0);
});
