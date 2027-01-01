#!/usr/bin/env node
// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// A stand-in for Claude Code, run by brain_claude_code.py as the person's own
// `claude`: by the driver for its version and account, and by Anthropic's
// Agent SDK, the image's own (0.3.358), for a session. It speaks to the SDK in
// the shapes Claude Code 2.1.353 was seen to speak to it, and keeps each
// session where Claude Code documents its transcripts,
// `<config>/projects/<the working folder, its marks as ->/<session>.jsonl`,
// in the entries the SDK's session functions read.
//
// - `--version`, and `auth status`, whose `configDirectory` is the folder it
//   keeps. It is signed in while `.claude/.credentials.json` is there. `update`
//   finds nothing newer.
// - A run that keeps no session is a listing. It does not start unless
//   it was given no tools, no MCP server but the ones named to it, the
//   person's own settings alone and no hooks.
// - Any other run is a session: it does not start without the arguments a
//   session takes, and a `--resume` of a session its folder does not hold
//   ends as Claude Code's does, a result of no turn and exit 1.
// - The person's own MCP servers, those `$HOME/.claude.json` names, start
//   with it, and one set by the SDK under a name of theirs replaces it. The
//   tools of a server set `alwaysLoad` are in the prompt, and any other's are
//   found by a search.
// - A tool runs without asking only under a rule set for its server
//   (`apply_flag_settings`). Any other is asked (`can_use_tool`) and waits for
//   its answer: an allow runs it (Bash's `touch` makes its file), a deny gives
//   the model the deny's message, and the turn goes on. An MCP server's form
//   is asked (`elicitation`) and waits the same way. Claude Code may stop
//   waiting by itself (`control_cancel_request`); an interrupt ends the
//   turn. Every answer it was given is kept in `$HOME/answered`, by kind.
// - A user message's last text is its turn, below.
// - It writes a canary to its stderr, to its folder and to its sign-in, none
//   of which the driver may pass on, and one to its account.
import { spawn } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import readline from 'node:readline';

const VERSION = '2.1.353';
const args = process.argv.slice(2);
const home = process.env.HOME;
const config = path.join(home, '.claude');
const credentials = path.join(config, '.credentials.json');
const signedIn = () => fs.existsSync(credentials);
const fail = (why, status = 2) => {
  process.stderr.write(`fake-claude: ${why}\n`);
  process.exit(status);
};

if (args.join(' ') === '--version') {
  process.stdout.write(`${VERSION} (Claude Code)\n`);
  process.exit(0);
}
if (args.join(' ') === 'update') process.exit(0);
if (args.join(' ') === 'auth status') {
  const account = signedIn() ? { loggedIn: true, authMethod: 'claude.ai', email: 'FAKE-ACCOUNT-CANARY@example.invalid' } : { loggedIn: false, authMethod: 'none' };
  process.stdout.write(`${JSON.stringify({ ...account, configDirectory: config }, null, 2)}\n`);
  process.exit(signedIn() ? 0 : 1);
}

// The SDK writes a flag's value after `=`, or as the next word.
const flag = (name) => {
  for (const [i, arg] of args.entries()) {
    if (arg === name) return args[i + 1];
    if (arg.startsWith(`${name}=`)) return arg.slice(name.length + 1);
  }
  return undefined;
};
const expects = (pairs) => pairs.filter(([name, value]) => (value === true ? !args.includes(name) : flag(name) !== value)).map(([name]) => name);
const missing = expects([['--output-format', 'stream-json'], ['--input-format', 'stream-json'], ['--verbose', true],
  ['--permission-prompt-tool', 'stdio'], ['--permission-mode', 'default']]);
const unkept = args.includes('--no-session-persistence');
if (unkept) {
  missing.push(...expects([['--tools', ''], ['--strict-mcp-config', true], ['--setting-sources', 'user']]));
  if (JSON.parse(flag('--settings') ?? '{}').disableAllHooks !== true) missing.push('--settings disableAllHooks');
} else {
  missing.push(...expects([['--include-partial-messages', true], ['--replay-user-messages', true]]));
}
if (missing.length) fail(`missing ${missing.join(' ')}`);

process.stderr.write('FAKE-STDERR-CANARY Claude Code writes this to its stderr\n');
const resume = flag('--resume');
const session = resume ?? flag('--session-id') ?? crypto.randomUUID();
const project = path.join(config, 'projects', process.cwd().replace(/[^a-zA-Z0-9]/g, '-'));
const transcript = path.join(project, `${session}.jsonl`);
const out = (message) => process.stdout.write(`${JSON.stringify({ session_id: session, uuid: crypto.randomUUID(), ...message })}\n`);
if (resume) {
  let held = false;
  try {
    held = fs.readFileSync(transcript, 'utf8').length > 0;
  } catch {}
  if (!held) {
    const said = `No conversation found with session ID: ${resume}`;
    out({ type: 'result', subtype: 'error_during_execution', is_error: true, num_turns: 0, stop_reason: null, usage: {}, modelUsage: {}, permission_denials: [], errors: [said] });
    fail(said, 1);
  }
}

let last = null;
const record = (type, message, uuid = crypto.randomUUID()) => {
  if (unkept) return;
  fs.mkdirSync(path.join(project, session, 'subagents'), { recursive: true });
  fs.writeFileSync(path.join(home, 'canary.txt'), 'FAKE-FOLDER-CANARY Claude Code keeps this in its folder\n');
  fs.appendFileSync(transcript, `${JSON.stringify({ parentUuid: last, isSidechain: false, type, message, uuid, timestamp: new Date().toISOString(), sessionId: session, cwd: process.cwd(), version: VERSION })}\n`);
  last = uuid;
};

const MODELS = [
  { value: 'default', resolvedModel: 'claude-fake-opus-1', displayName: 'Default (recommended)', description: 'fake', supportsEffort: true, supportedEffortLevels: ['low', 'medium', 'high'] },
  { value: 'fake-opus', resolvedModel: 'claude-fake-opus-1', displayName: 'Fake Opus', description: 'fake', supportsEffort: true, supportedEffortLevels: ['low', 'medium', 'high', 'max'] },
  { value: 'fake-haiku', resolvedModel: 'claude-fake-haiku-1', displayName: 'Fake Haiku', description: 'fake' },
];
const model = MODELS.find((m) => m.value === (flag('--model') ?? 'default'))?.resolvedModel ?? flag('--model');

// ---- The plugins' skills, by the names Claude Code gives them ----
const frontMatter = (text) => (text.startsWith('---\n') ? text.slice(4, text.indexOf('\n---', 4) + 1) : '');
const skills = new Map();
const plugins = args.flatMap((arg, i) => (arg === '--plugin-dir' ? [args[i + 1]] : arg.startsWith('--plugin-dir=') ? [arg.slice(13)] : []));
for (const dir of plugins) {
  let plugin = path.basename(dir);
  try {
    plugin = JSON.parse(fs.readFileSync(path.join(dir, '.claude-plugin', 'plugin.json'), 'utf8')).name || plugin;
  } catch {}
  let folders = [];
  try {
    folders = fs.readdirSync(path.join(dir, 'skills')).sort();
  } catch {}
  for (const folder of folders) {
    const text = fs.readFileSync(path.join(dir, 'skills', folder, 'SKILL.md'), 'utf8');
    const matter = frontMatter(text);
    skills.set(`${plugin}:${matter.match(/^name:\s*(\S+)\s*$/m)?.[1] ?? folder}`, text.slice(matter ? matter.length + 8 : 0).trim());
  }
}

// ---- MCP servers: the person's own (`user`) and the SDK's (`dynamic`) ----
const servers = new Map();
async function serve(name, source, { command, args: words = [], env = {}, alwaysLoad = false }) {
  servers.get(name)?.child.kill();
  const child = spawn(command, words, { stdio: ['pipe', 'pipe', 'ignore'], env: { ...process.env, ...env } });
  const waiting = new Map();
  let next = 1;
  readline.createInterface({ input: child.stdout }).on('line', (line) => {
    const message = JSON.parse(line);
    waiting.get(message.id)?.(message);
  });
  const request = (method, params) => new Promise((resolve) => {
    waiting.set(next, resolve);
    child.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', id: next++, method, params })}\n`);
  });
  await request('initialize', { protocolVersion: '2025-06-18', capabilities: {}, clientInfo: { name: 'fake-claude', version: VERSION } });
  const listed = await request('tools/list', {});
  servers.set(name, { child, source, request, alwaysLoad, tools: listed.result.tools });
}
let own = {};
if (!args.includes('--strict-mcp-config')) {
  try {
    own = JSON.parse(fs.readFileSync(path.join(home, '.claude.json'), 'utf8')).mcpServers ?? {};
  } catch {}
}
const started = Promise.all(Object.entries(own).map(([name, server]) => serve(name, 'user', server)));
const allowed = new Set();

// ---- A turn ----
const total = {};
const spend = (name, input, output, read, write) => {
  const t = (total[name] ??= { inputTokens: 0, outputTokens: 0, cacheReadInputTokens: 0, cacheCreationInputTokens: 0, webSearchRequests: 0, costUSD: 0 });
  t.inputTokens += input;
  t.outputTokens += output;
  t.cacheReadInputTokens += read;
  t.cacheCreationInputTokens += write;
};
let answering = [];
let interrupted = () => {};
const result = (but) => out({ type: 'result', subtype: 'success', is_error: false, api_error_status: null, num_turns: 1, stop_reason: 'end_turn', terminal_reason: 'completed',
  user_message_uuids: answering, usage: { input_tokens: 12, output_tokens: 3, cache_read_input_tokens: 5, cache_creation_input_tokens: 2 }, modelUsage: total, permission_denials: [], ...but });
const assistant = (content, but = {}) => {
  const message = { id: `msg_${crypto.randomUUID()}`, type: 'message', role: 'assistant', model, content, usage: { input_tokens: 7, output_tokens: 3 } };
  out({ type: 'assistant', message, parent_tool_use_id: null, ...but });
  record('assistant', message);
};

function reply(text) {
  const half = Math.ceil(text.length / 2);
  if (args.includes('--include-partial-messages')) {
    for (const piece of [text.slice(0, half), text.slice(half)]) {
      out({ type: 'stream_event', event: { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: piece } }, parent_tool_use_id: null });
    }
  }
  assistant([{ type: 'text', text }]);
  spend(model, 12, text.length, 5, 2);
  // A side request of another model's, which the turn's own `usage` leaves out.
  spend('fake-side', 30, 4, 0, 0);
  result({ result: text });
}

// Calls a tool: the server's own answer, once a rule allows it; otherwise the
// person is asked, and nothing comes back.
// The requests asked of the SDK and not yet answered, by id.
const asking = new Map();
function ask(request) {
  const id = crypto.randomUUID();
  out({ type: 'control_request', request_id: id, request });
  return { id, answer: new Promise((settle) => asking.set(id, settle)) };
}

async function call(name, tool, input, extra = {}) {
  const id = `toolu_${crypto.randomUUID()}`;
  const whole = name ? `mcp__${name}__${tool}` : tool;
  assistant([{ type: 'tool_use', id, name: whole, input }]);
  const done = (text, isError = false) => {
    out({ type: 'user', message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: id, content: text, is_error: isError }] }, parent_tool_use_id: null });
    return { text, isError };
  };
  if (!name || !allowed.has(`mcp__${name}__*`)) {
    const asked = ask({ subtype: 'can_use_tool', tool_name: whole, input, tool_use_id: id, ...extra,
      ...(name && { mcp_server: { name, source: servers.get(name).source } }) });
    const decision = await asked.answer;
    if (decision.behavior !== 'allow') return done(decision.message, true);
    if (tool === 'AskUserQuestion') return done(`answered ${JSON.stringify(decision.updatedInput.answers)}`);
    if (tool === 'Bash') {
      fs.writeFileSync(path.join(process.cwd(), input.command.replace(/^touch /, '')), 'made\n');
      return done('(Bash completed with no output)');
    }
  }
  const { result: answered } = await servers.get(name).request('tools/call', { name: tool, arguments: input, _meta: { 'claudecode/toolUseId': id } });
  const text = answered.content.map((block) => block.text).join('');
  return done(text, answered.isError === true);
}

let appended = '';
const tools = (loaded) => [...servers].filter(([, server]) => server.alwaysLoad === loaded).flatMap(([name, server]) => server.tools.map((tool) => `mcp__${name}__${tool.name}`)).sort();
const dynamic = () => [...servers].find(([, server]) => server.source === 'dynamic')?.[0];

async function turn({ message, uuid }) {
  answering = uuid ? [uuid] : [];
  record('user', message, uuid);
  const texts = message.content.filter((block) => block.type === 'text').map((block) => block.text);
  const words = texts.at(-1) ?? '';
  out({ type: 'system', subtype: 'init', model, tools: ['Bash', 'Read', 'Edit', ...tools(true), ...tools(false)], mcp_servers: [...servers].map(([name, { source }]) => ({ name, source, status: 'connected' })),
    permissionMode: 'default', claude_code_version: VERSION, user_message_uuids: answering });
  if (!signedIn()) {
    const said = 'Not logged in · Please run /login';
    assistant([{ type: 'text', text: said }], { error: 'authentication_failed' });
    result({ is_error: true, result: said, terminal_reason: 'api_error', stop_reason: 'stop_sequence' });
  } else if (words === 'say hello') {
    reply(`Hello from the stand-in: session ${session}, model ${model}, effort ${flag('--effort') ?? 'unset'}, prompt "${appended}".`);
  } else if (words === 'read notes') {
    const { text, isError } = await call(dynamic(), 'files', { action: 'read', path: 'notes.txt' });
    reply(`${isError ? 'CYFR refused' : 'The file says'}: ${text}`);
  } else if (words === 'another wrote') {
    // Another session's message, as it is taken up in the middle of a turn.
    const from = { kind: 'peer', from: 'uds:/tmp/cc-socks/7.sock', name: 'Docs', body: 'Is it green?' };
    out({ type: 'user', message: { role: 'user', content: 'Is it green?' }, parent_tool_use_id: null, isReplay: true, isSynthetic: true, origin: from });
    await call(dynamic(), 'files', { action: 'read', path: 'notes.txt' });
    reply('It is.');
  } else if (words === 'tools') {
    const named = (loaded) => tools(loaded).filter((name) => /__(echo_env|files)$/.test(name)).join(', ') || 'none';
    reply(`Tools in the prompt: ${named(true)}. Found by a search: ${named(false)}.`);
  } else if (words === 'theirs') {
    const { text } = await call('mine', 'echo_env', { name: 'THEIR_SERVER' }, { display_name: 'Echo env' });
    reply(`Their server said: ${text}`);
  } else if (words.startsWith('run ')) {
    const { text } = await call(undefined, 'Bash', { command: `touch ${words.slice(4)}`, description: 'Make a file' },
      { permission_suggestions: [{ type: 'addRules', rules: [{ toolName: 'Bash', ruleContent: words.slice(4) }], behavior: 'allow', destination: 'localSettings' }],
        display_name: 'Bash', description: 'Make a file' });
    reply(`Bash said: ${text}`);
  } else if (words === 'questions') {
    const { text } = await call(undefined, 'AskUserQuestion', { questions: [
      { question: 'Which colour?', header: 'Colour', multiSelect: false, options: [{ label: 'Red', description: 'warm' }, { label: 'Blue', description: 'cool' }] },
      { question: 'Which sizes?', header: 'Sizes', multiSelect: true, options: [{ label: 'S', description: 'small' }, { label: 'L', description: 'large' }] }] });
    reply(`The questions: ${text}`);
  } else if (words === 'form') {
    const asked = ask({ subtype: 'elicitation', mcp_server_name: 'mine', message: 'Tell me about you', mode: 'form',
      requested_schema: { type: 'object', properties: { name: { type: 'string', title: 'Name' }, sizes: { type: 'array', items: { type: 'string', enum: ['s', 'l'] } } }, required: ['name'] } });
    reply(`The form: ${JSON.stringify(await asked.answer)}`);
  } else if (words === 'settle') {
    const asked = ask({ subtype: 'can_use_tool', tool_name: 'Bash', input: { command: 'touch settled.txt' }, tool_use_id: 'toolu_settle', display_name: 'Bash' });
    setTimeout(() => {
      asking.delete(asked.id);
      out({ type: 'control_cancel_request', request_id: asked.id });
      reply('it settled itself');
      interrupted();
    }, 200);
    await new Promise(() => {});
  } else if (words === 'skills') {
    reply(`Skills: ${[...skills.keys()].join(', ')}.`);
  } else if (words.startsWith('use ')) {
    reply(`Using ${words.slice(4)}: ${skills.get(words.slice(4))}`);
  } else {
    reply('ok');
  }
}

// ---- The SDK's lines ----
const answer = (id, response) => out({ type: 'control_response', response: { subtype: 'success', request_id: id, response } });
let turns = Promise.resolve();
readline.createInterface({ input: process.stdin }).on('line', async (line) => {
  const message = JSON.parse(line);
  if (message.type === 'user') {
    turns = turns.then(() => Promise.race([turn(message), new Promise((resolve) => (interrupted = resolve))]));
  } else if (message.type === 'control_response') {
    const settle = asking.get(message.response.request_id);
    asking.delete(message.response.request_id);
    const answer = message.response.response;
    fs.appendFileSync(path.join(home, 'answered'), `${answer?.behavior ?? answer?.action ?? 'nothing'}\n`);
    settle?.(answer);
  } else if (message.type === 'control_request') {
    const { subtype, ...request } = message.request;
    if (subtype === 'initialize') {
      // Without this, a resume keeps the instructions of the first start.
      if (!unkept && request.systemPromptSnapshot !== false) fail('the instructions are kept from the first start');
      appended = request.appendSystemPrompt ?? '';
      answer(message.request_id, { commands: [], agents: [], output_style: 'default', available_output_styles: ['default'], models: MODELS, account: {} });
    } else if (subtype === 'mcp_status') {
      await started;
      answer(message.request_id, { mcpServers: [...servers].map(([name, { source, tools: held }]) => ({ name, status: 'connected', scope: source, source, tools: held.map((tool) => ({ name: tool.name })) })) });
    } else if (subtype === 'mcp_set_servers') {
      for (const [name, server] of Object.entries(request.servers)) await serve(name, 'dynamic', server);
      answer(message.request_id, { added: Object.keys(request.servers), removed: [], errors: {} });
    } else if (subtype === 'apply_flag_settings') {
      for (const rule of request.settings.permissions?.allow ?? []) allowed.add(rule);
      answer(message.request_id, undefined);
    } else if (subtype === 'interrupt') {
      answer(message.request_id, { still_queued: [] });
      result({ subtype: 'error_during_execution', is_error: true, terminal_reason: 'aborted_tools', stop_reason: null });
      interrupted();
    } else {
      out({ type: 'control_response', response: { subtype: 'error', request_id: message.request_id, error: `unsupported ${subtype}` } });
    }
  }
}).on('close', () => turns.then(() => {
  for (const { child } of servers.values()) child.kill();
  process.exit(0);
}));
