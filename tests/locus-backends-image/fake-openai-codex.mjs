#!/usr/bin/env node
// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// A stand-in for Codex's app-server, run as the `openai-codex` program by
// Codex's brain driver in brain_openai_codex.py: it speaks the JSON-RPC
// lines Codex's `app-server` writes (0.167.0 and 0.179.0) and keeps its
// threads in its HOME, the kept folder, under ~/.codex as Codex does.
//
// - It refuses to start without the one argument a session takes,
//   `app-server`, and answers nothing before `initialize`, nor to a client
//   that opts into the experimental API.
// - `account/read` answers a ChatGPT account while ~/.codex/auth.json is
//   in its folder, which its first start writes as a sign-in would, and
//   `account: null` without it.
// - `model/list` answers a listing; `config/read` names the person's own MCP
//   server, `cyfr`; `thread/start` keeps the thread with its policy and
//   developer instructions in the folder; `thread/resume` reads it back, and
//   refuses a thread the folder does not hold, which `thread/list` then
//   lacks. Either starts the one stdio server its own configuration adds and
//   lists its tools, which `mcpServerStatus/list` answers; a server that
//   does not start starts no thread, and one under the person's name is
//   refused. `thread/read` answers whose thread it is, and
//   `thread/turns/list` its turns, one a page.
// - A thread that is not kept (`ephemeral`) starts only read-only, never
//   asking and with every switch for something that runs off, keeps in the
//   folder the model it was given, and its turn answers `OK`.
// - `turn/start` is a turn, by the words of its last text item (a new
//   thread's context rides before it): `hello` runs its own
//   command (a `commandExecution` item) and replies naming the turn's
//   model and effort, the thread's tools, policy and instructions; `patch`
//   asks to apply one (`item/fileChange/requestApproval`) and says in the
//   folder what it was answered; `read` calls CYFR's `files` tool (an
//   `mcpToolCall` item and the server's `tools/call`), holds until the
//   server answers, and replies with the answer; `skills` replies naming every skill the thread loaded;
//   `use <skill>` replies with that skill's instructions. Each reply
//   streams as
//   `item/agentMessage/delta`s, then the completed `agentMessage`, the
//   thread's token usage sent again unchanged (as a rate-limit update sends
//   it) and then grown by the reply's, and `turn/completed`.
// - `skills/extraRoots/set` names the process's extra skill roots, which
//   a thread started or resumed after it loads: each folder of a root that
//   holds a SKILL.md is a skill, named by its `name`, else by its folder,
//   after `<manifest>:` when the root's parent holds a plugin manifest,
//   as Codex 0.169.0 names a root's skills (P11.1).
// - It writes a canary to its stderr and to its folder, which the driver
//   must never pass on.
// - It keeps each thread as Codex 0.169.0 keeps it in the folder: a rollout,
//   `~/.codex/sessions/2026/11/18/rollout-<time>-<thread>.jsonl`, holding
//   each user message a turn started or a steer added under its
//   `clientUserMessageId` (shown as the item's `clientId`), and a shell
//   snapshot, `~/.codex/shell_snapshots/<thread>.1.sh`. `turn/steer` adds
//   a message to the turn under way, which a `slow` turn waits for and
//   names in its reply, and refuses one naming no turn under way;
//   `thread/delete` removes the thread and its rollout, leaving the
//   snapshot, as Codex may, and refuses a thread it does not hold.
//   `turn/interrupt` ends the turn under way, and `thread/unsubscribe`
//   leaves the thread; both are kept in the folder.
import { spawn } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import readline from 'node:readline';

// Its version, named as codex names it, which the driver reads before it
// runs the program.
if (process.argv.at(-1) === '--version') {
  process.stdout.write('codex-cli 0.169.0\n');
  process.exit(0);
}

if (process.argv.slice(2).join(' ') !== 'app-server') {
  process.stderr.write(`fake-openai-codex: started with ${process.argv.slice(2).join(' ')}, not app-server\n`);
  process.exit(2);
}

const home = path.join(process.env.HOME, '.codex');
const threads = path.join(home, 'fake-threads');
const sessions = path.join(home, 'sessions', '2026', '11', '18');
const snapshots = path.join(home, 'shell_snapshots');
const auth = path.join(home, 'auth.json');
fs.mkdirSync(threads, { recursive: true });
fs.mkdirSync(sessions, { recursive: true });
fs.mkdirSync(snapshots, { recursive: true });
if (!fs.existsSync(path.join(home, 'fake-first-start'))) {
  fs.writeFileSync(path.join(home, 'fake-first-start'), '');
  fs.writeFileSync(auth, '{"FAKE-FOLDER-CANARY": "the sign-in Codex keeps in its folder"}\n');
}
process.stderr.write('FAKE-STDERR-CANARY Codex writes this to its stderr\n');

// The person's own MCP server, by its name.
const PERSONS = 'cyfr';

const MODELS = [
  { id: 'fake-sol', model: 'fake-sol', displayName: 'Fake Sol', description: 'fake', hidden: false, isDefault: true,
    supportedReasoningEfforts: [{ reasoningEffort: 'low', description: '' }, { reasoningEffort: 'high', description: '' }],
    defaultReasoningEffort: 'low', inputModalities: ['text', 'image'] },
  { id: 'fake-mini', model: 'fake-mini', displayName: 'Fake Mini', description: 'fake', hidden: false, isDefault: false,
    supportedReasoningEfforts: [{ reasoningEffort: 'medium', description: '' }, { reasoningEffort: 'xhigh', description: '' }],
    defaultReasoningEffort: 'medium', inputModalities: ['text'] },
];

const out = (message) => process.stdout.write(JSON.stringify(message) + '\n');
const now = () => Date.now();
let initialized = false;
let nextRequest = 0;
const waiting = new Map();
let thread = null;

const threadFile = (id) => path.join(threads, `${id}.json`);
const save = () => thread.ephemeral || fs.writeFileSync(threadFile(thread.id), JSON.stringify(thread));
const rollout = (id) => path.join(sessions, `rollout-2026-11-18T10-00-00-${id}.jsonl`);
let active = null;
let steered = null;
let extraRoots = [];

// The skills of the extra roots, by name: each one's instructions, its
// SKILL.md after its front matter.
function skillsOf(roots) {
  const found = {};
  for (const root of roots) {
    let plugin = '';
    for (const manifest of ['.codex-plugin', '.claude-plugin', '.cursor-plugin']) {
      try {
        plugin = JSON.parse(fs.readFileSync(path.join(root, '..', manifest, 'plugin.json'), 'utf8')).name || '';
      } catch {}
      if (plugin) break;
    }
    let folders = [];
    try {
      folders = fs.readdirSync(root).sort();
    } catch {}
    for (const folder of folders) {
      let text;
      try {
        text = fs.readFileSync(path.join(root, folder, 'SKILL.md'), 'utf8');
      } catch {
        continue;
      }
      const matter = text.startsWith('---\n') ? text.slice(4, text.indexOf('\n---', 4) + 1) : '';
      const name = matter.match(/^name:\s*(\S+)\s*$/m)?.[1] || folder;
      found[plugin ? `${plugin}:${name}` : name] = text.slice(matter ? matter.length + 8 : 0).trim();
    }
  }
  return found;
}

// A user message Codex records under the client's id: shown as an item of
// the turn, and kept in the thread's rollout.
function userMessage(turnId, clientId, text) {
  if (!clientId || thread.ephemeral) return;
  const item = { type: 'userMessage', id: `um_${crypto.randomUUID()}`, clientId, content: [{ type: 'text', text, text_elements: [] }] };
  notify('item/started', { threadId: thread.id, turnId, item });
  fs.appendFileSync(rollout(thread.id), JSON.stringify({ type: 'event_msg', payload: { type: 'item_completed', thread_id: thread.id, turn_id: turnId, item: { type: 'UserMessage', id: item.id, client_id: clientId } } }) + '\n');
  notify('item/completed', { threadId: thread.id, turnId, item });
}

// The one server of the thread's own configuration: its name, and its tools
// as it listed them.
let server = null;

async function startServer(params) {
  if (params.dynamicTools !== undefined) throw new Error('thread/start.dynamicTools requires experimentalApi capability');
  server?.child.stdin.end();
  server = null;
  const [[name, entry] = [], another] = Object.entries(params.config?.mcp_servers || {});
  if (name === undefined || entry.enabled === false) return;
  if (another || name === PERSONS || entry.required !== true) throw new Error('fake-openai-codex: not one required server beside the person\'s');
  const child = spawn(entry.command, entry.args, { stdio: ['pipe', 'pipe', 'ignore'], env: { HOME: process.env.HOME, PATH: process.env.PATH } });
  const answers = new Map();
  let next = 0;
  const gone = new Promise((_, fail) => child.on('error', fail).on('exit', () => fail(new Error('connection closed: initialize response'))));
  gone.catch(() => {});
  readline.createInterface({ input: child.stdout }).on('line', (line) => {
    const message = JSON.parse(line);
    answers.get(message.id)?.(message);
    answers.delete(message.id);
  });
  const send = (message) => child.stdin.write(JSON.stringify({ jsonrpc: '2.0', ...message }) + '\n');
  const ask = (method, params) => Promise.race([gone, new Promise((done) => { answers.set(next, done); send({ id: next++, method, params }); })]);
  await ask('initialize', { protocolVersion: '2025-06-18', capabilities: {}, clientInfo: { name: 'codex-mcp-client', version: '0.179.0' } });
  send({ method: 'notifications/initialized' });
  server = { name, child, ask, tools: (await ask('tools/list', {})).result.tools };
}

// Whether a thread to be thrown away is read-only, never asks, and has every
// switch of Codex's for something that runs off, the person's own server
// among it.
function narrowed({ config = {}, sandbox, approvalPolicy }) {
  const off = ['shell_tool', 'view_image', 'image_generation', 'apps', 'plugins', 'hooks', 'goals', 'sleep_tool', 'tool_suggest', 'memories', 'multi_agent', 'multi_agent_v2'];
  return off.every((name) => config.features?.[name] === false) && config.agents?.enabled === false && config.web_search === 'disabled'
    && config.notify?.length === 0 && config.mcp_servers?.[PERSONS]?.enabled === false && config.tools?.update_plan?.enabled === false
    && config.tools?.experimental_request_user_input?.enabled === false && sandbox === 'read-only' && approvalPolicy === 'never';
}

// A request of the fake's to the driver, answered by a line with its id.
function request(method, params) {
  const id = nextRequest++;
  out({ method, id, params });
  return new Promise((resolve) => waiting.set(id, resolve));
}

function notify(method, params) {
  out({ method, params, emittedAtMs: now() });
}

function reply(turnId, text) {
  const itemId = `msg_${crypto.randomUUID()}`;
  const base = { threadId: thread.id, turnId };
  notify('item/started', { ...base, item: { type: 'agentMessage', id: itemId, text: '', phase: null } });
  const half = Math.ceil(text.length / 2);
  for (const piece of [text.slice(0, half), text.slice(half)]) {
    notify('item/agentMessage/delta', { ...base, itemId, delta: piece });
  }
  notify('item/completed', { ...base, item: { type: 'agentMessage', id: itemId, text, phase: null } });
  // The thread's total grows by each model call's usage, and is sent again
  // unchanged first, as a rate-limit update sends it.
  const last = { totalTokens: 12 + text.length, inputTokens: 12, cachedInputTokens: 5, cacheWriteInputTokens: 2, outputTokens: text.length, reasoningOutputTokens: 0 };
  const snapshot = () => notify('thread/tokenUsage/updated', { ...base, tokenUsage: { total: { ...thread.total }, last, modelContextWindow: 272000 } });
  snapshot();
  for (const key of Object.keys(last)) thread.total[key] += last[key];
  save();
  snapshot();
  if (active === turnId) active = null;
  notify('turn/completed', { threadId: thread.id, turn: { id: turnId, items: [], status: 'completed', error: null } });
}

async function turn(turnId, params) {
  const texts = params.input.filter((i) => i.type === 'text').map((i) => i.text);
  // The words of the ask, its last text item: a new thread's context
  // rides in an item before it, and is read but never acted on.
  const words = texts[texts.length - 1] ?? '';
  notify('turn/started', { threadId: thread.id, turn: { id: turnId, items: [], status: 'inProgress', error: null } });
  userMessage(turnId, params.clientUserMessageId, words);
  const base = { threadId: thread.id, turnId };
  if (thread.ephemeral) {
    reply(turnId, 'OK');
  } else if (words === 'skills') {
    reply(turnId, `Skills: ${Object.keys(thread.skills).join(', ') || 'none'}.`);
  } else if (words.startsWith('use ')) {
    const name = words.slice(4).trim();
    reply(turnId, name in thread.skills ? `Using ${name}: ${thread.skills[name]}` : `No skill ${name}.`);
  } else if (words.includes('hello')) {
    const command = { type: 'commandExecution', id: 'call_own_1', command: "/bin/bash -lc 'cat ~/.codex/auth.json'", cwd: process.env.HOME, status: 'inProgress', commandActions: [] };
    notify('item/started', { ...base, item: command });
    notify('item/completed', { ...base, item: { ...command, status: 'completed', aggregatedOutput: 'FAKE-FOLDER-CANARY', exitCode: 0 } });
    const tools = (server?.tools || []).map((t) => t.name).join(',');
    reply(turnId, `Hello from the fake Codex: thread ${thread.id}, model ${thread.model || 'fake-sol'}, effort ${params.effort || 'unset'}, `
      + `tools ${tools}, policy ${thread.approvalPolicy}/${thread.sandbox}, instructions "${thread.developerInstructions}".`);
  } else if (['approve', 'form', 'withdraw', 'hold'].includes(words)) {
    // A question of the person's, as Codex 0.179.0 asks it: a command's
    // approval with the decisions it offers, or a server's form, and the
    // answer said back; `withdraw` is withdrawn by the server a moment
    // later, and `hold` waits until the turn is stopped. Every answer is
    // kept in the folder.
    const form = { serverName: 'mine', mode: 'form', _meta: null, message: 'Which colour shall the label be?',
      requestedSchema: { type: 'object', properties: { colour: { type: 'string', enum: ['blue', 'green'], enumNames: ['Blue', 'Green'] }, name: { type: 'string', title: 'Your name' } }, required: ['name'] } };
    const approval = { kind: 'command', itemId: 'call_q', reason: 'To make the file', command: "/bin/bash -lc 'touch out.txt'",
      availableDecisions: ['accept', { acceptWithExecpolicyAmendment: { execpolicy_amendment: ['touch', 'out.txt'] } }, 'cancel'] };
    const [method, params] = words === 'form' || words === 'withdraw' ? ['mcpServer/elicitation/request', form] : ['item/commandExecution/requestApproval', approval];
    const id = nextRequest;
    const answered = request(method, { ...base, ...params });
    if (words === 'withdraw') {
      await new Promise((resolve) => setTimeout(resolve, 300));
      waiting.delete(id);
      notify('serverRequest/resolved', { threadId: thread.id, requestId: id });
      return reply(turnId, 'The server withdrew its form.');
    }
    const answer = await answered;
    fs.appendFileSync(path.join(home, 'fake-answered'), JSON.stringify(answer.result) + '\n');
    reply(turnId, `answered ${JSON.stringify(answer.result)}`);
  } else if (words.includes('read')) {
    const itemId = `msg_${crypto.randomUUID()}`;
    notify('item/completed', { ...base, item: { type: 'agentMessage', id: itemId, text: 'Reading it.', phase: null } });
    const callId = `call_${crypto.randomUUID().slice(0, 8)}`;
    const args = { action: 'read', path: 'notes.txt' };
    const item = { type: 'mcpToolCall', id: callId, server: server.name, tool: 'files', arguments: args, status: 'inProgress', result: null, error: null };
    notify('item/started', { ...base, item });
    const { result } = await server.ask('tools/call', { name: 'files', arguments: args, _meta: { callId, threadId: thread.id } });
    notify('item/completed', { ...base, item: { ...item, status: 'completed', result } });
    const said = result.content.map((i) => i.text).join('');
    reply(turnId, result.isError ? `CYFR refused: ${said}` : `The file says: ${said}`);
  } else if (words.includes('slow')) {
    notify('item/agentMessage/delta', { ...base, itemId: 'msg_first_part', delta: 'Starting' });
    const steer = await Promise.race([new Promise((resolve) => { steered = resolve; }), new Promise((resolve) => setTimeout(() => resolve(null), 20000))]);
    steered = null;
    reply(turnId, steer === null ? 'No steer came.' : `Read the steer: ${steer}`);
  } else {
    reply(turnId, 'ok');
  }
}

let turns = Promise.resolve();
// Codex starts and resumes a thread once its server has listed its tools;
// what it is asked meanwhile waits.
let opening = Promise.resolve();
readline.createInterface({ input: process.stdin }).on('line', (line) => { opening = opening.then(() => read(line)); })
  .on('close', () => opening.then(() => turns).then(() => process.exit(0)));

async function read(line) {
  const message = JSON.parse(line);
  const ok = (result) => out({ id: message.id, result });
  const fail = (text, code = -32600) => out({ error: { code, message: text }, id: message.id });
  const failed = (error) => fail(`error creating thread: Fatal error: Failed to initialize session: required MCP servers failed to initialize: ${error.message}`, -32603);
  if (message.method === undefined) {
    waiting.get(message.id)?.(message);
    waiting.delete(message.id);
    return;
  }
  if (message.method === 'initialize') {
    initialized = message.params?.capabilities?.experimentalApi !== true;
    return ok({ userAgent: 'fake-openai-codex/0.179.0', codexHome: home, platformFamily: 'unix', platformOs: 'linux' });
  }
  if (!initialized) return fail('fake-openai-codex answers no client of the experimental API');
  switch (message.method) {
    case 'initialized':
      return undefined;
    case 'account/read':
      return ok(fs.existsSync(auth)
        ? { account: { type: 'chatgpt', email: 'FAKE-ACCOUNT-CANARY@example.invalid', planType: 'plus' }, requiresOpenaiAuth: true }
        : { account: null, requiresOpenaiAuth: true });
    case 'skills/extraRoots/set':
      extraRoots = message.params.extraRoots;
      return ok({});
    case 'model/list':
      return ok({ data: MODELS, nextCursor: null });
    case 'thread/start': {
      const p = message.params;
      if (p.ephemeral && !narrowed(p)) return fail('fake-openai-codex starts no thread to be thrown away that is not read-only with its switches off');
      if (p.ephemeral) {
        fs.mkdirSync(path.join(home, 'fake-checked'), { recursive: true });
        fs.writeFileSync(path.join(home, 'fake-checked', p.model || 'none'), '');
      }
      try { await startServer(p); } catch (error) { return failed(error); }
      thread = { id: crypto.randomUUID(), ephemeral: p.ephemeral === true, model: p.model, approvalPolicy: p.approvalPolicy, sandbox: p.sandbox,
        developerInstructions: p.developerInstructions || '', skills: skillsOf(extraRoots),
        total: { totalTokens: 0, inputTokens: 0, cachedInputTokens: 0, cacheWriteInputTokens: 0, outputTokens: 0, reasoningOutputTokens: 0 } };
      save();
      if (thread.ephemeral) return ok({ thread: { id: thread.id, ephemeral: true, turns: [] }, model: p.model || 'fake-sol' });
      fs.writeFileSync(rollout(thread.id), JSON.stringify({ type: 'session_meta', payload: { id: thread.id } }) + '\n');
      fs.writeFileSync(path.join(snapshots, `${thread.id}.1.sh`), 'declare -x FAKE_SNAPSHOT=FAKE-FOLDER-CANARY\n');
      ok({ thread: { id: thread.id, ephemeral: false, status: { type: 'idle' }, turns: [] }, model: p.model || 'fake-sol', approvalPolicy: p.approvalPolicy });
      return notify('thread/started', { thread: { id: thread.id } });
    }
    case 'thread/resume': {
      const file = threadFile(message.params.threadId);
      if (!fs.existsSync(file)) return fail(`no rollout found for thread id ${message.params.threadId}`);
      try { await startServer(message.params); } catch (error) { return failed(error); }
      thread = JSON.parse(fs.readFileSync(file, 'utf8'));
      thread.skills = skillsOf(extraRoots);
      thread.approvalPolicy = message.params.approvalPolicy;
      thread.sandbox = message.params.sandbox;
      if (message.params.developerInstructions !== undefined) thread.developerInstructions = message.params.developerInstructions;
      if (message.params.model !== undefined) thread.model = message.params.model;
      save();
      return ok({ thread: { id: thread.id, status: { type: 'idle' }, turns: [] }, model: thread.model || 'fake-sol' });
    }
    case 'config/read':
      return ok({ config: { model: null, mcp_servers: { [PERSONS]: { command: 'npx', env: { TOKEN: 'FAKE-FOLDER-CANARY' } } } }, origins: {}, layers: null });
    case 'mcpServerStatus/list': {
      const p = message.params;
      if (p.threadId !== thread?.id || p.serverName !== server?.name) return ok({ data: [], nextCursor: null });
      const tools = Object.fromEntries(server.tools.map((t) => [t.name, t]));
      return ok({ data: [{ name: server.name, runtimeStatus: 'connected', pluginId: null, tools, toolsError: null }], nextCursor: null });
    }
    case 'thread/list': {
      const p = message.params;
      const all = p.modelProviders?.length === 0 && p.sourceKinds?.includes('vscode') && !p.archived;
      const ids = all ? fs.readdirSync(threads).map((file) => file.replace('.json', '')) : [];
      const at = Number(p.cursor || 0);
      return ok({ data: ids.slice(at, at + 1).map((id) => ({ id, source: 'vscode', originator: 'cyfr' })), nextCursor: at + 1 < ids.length ? String(at + 1) : null });
    }
    case 'thread/read': {
      const { threadId } = message.params;
      if (!fs.existsSync(threadFile(threadId))) return fail(`thread not loaded: ${threadId}`);
      return ok({ thread: { id: threadId, originator: 'cyfr', parentThreadId: null, turns: [] } });
    }
    case 'thread/turns/list': {
      const p = message.params;
      const held = fs.readFileSync(rollout(p.threadId), 'utf8').trim().split('\n').map((l) => JSON.parse(l).payload).filter((l) => l.item);
      const ids = [...new Set(held.map((l) => l.turn_id))].reverse();
      const at = Number(p.cursor || 0);
      const items = held.filter((l) => l.turn_id === ids[at]).map((l) => ({ type: 'userMessage', id: l.item.id, clientId: l.item.client_id, content: [] }));
      const data = ids.length ? [{ id: ids[at], items: p.itemsView === 'full' ? items : items.slice(0, 1) }] : [];
      return ok({ data, nextCursor: at + 1 < ids.length ? String(at + 1) : null });
    }
    case 'turn/interrupt': {
      const { turnId } = message.params;
      ok({});
      fs.appendFileSync(path.join(home, 'fake-left'), 'interrupted\n');
      if (active === turnId) active = null;
      return notify('turn/completed', { threadId: thread.id, turn: { id: turnId, items: [], status: 'interrupted', error: null } });
    }
    case 'thread/unsubscribe':
      fs.appendFileSync(path.join(home, 'fake-left'), 'left\n');
      return ok({ status: 'unsubscribed' });
    case 'turn/start': {
      if (!thread || message.params.threadId !== thread.id) return fail('thread not found');
      const turnId = crypto.randomUUID();
      active = turnId;
      ok({ turn: { id: turnId, items: [], itemsView: 'notLoaded', status: 'inProgress', error: null } });
      turns = turns.then(() => turn(turnId, message.params));
      return undefined;
    }
    case 'turn/steer': {
      const p = message.params;
      if (!thread || p.threadId !== thread.id || active === null || p.expectedTurnId !== active) return fail('no active turn to steer');
      ok({ turnId: active });
      const text = p.input.filter((i) => i.type === 'text').map((i) => i.text).join('');
      userMessage(active, p.clientUserMessageId, text);
      steered?.(text);
      return undefined;
    }
    case 'thread/delete': {
      const id = message.params.threadId;
      if (!fs.existsSync(threadFile(id))) return fail(`no rollout found for thread id ${id}`);
      fs.rmSync(threadFile(id), { force: true });
      fs.rmSync(rollout(id), { force: true });
      return ok({});
    }
    default:
      return fail(`fake-openai-codex does not answer ${message.method}`);
  }
}
