// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The driver's hands on Anthropic's TypeScript Agent SDK: it makes the calls
// the driver asks for and hands back what they answer, deciding nothing
// (driver.go does). `node bridge.mjs SDK`, SDK the absolute path of the
// pinned SDK's module, does one job, its first line on standard input, and
// ends. One JSON object a line, each way:
//
//   {op: "models", claude}                  → models
//   {op: "check", claude, model?, prompt}   → checked
//   {op: "forget", claude, session}         → forgot, or left (not confirmed)
//   {op: "start", claude, session, resume, model?, effort?, mode, system?,
//    packs, pending}                        → opened, gone or unopened, then:
//     {op: "bind", name, command, args}     → bound
//     {op: "post", uuid, content}           → message, for each of the SDK's
//     the end of its input: the native turn interrupted, the query closed
//
// `asked` says that Claude Code asked the person something. It is answered
// nothing, and its turn is interrupted. `failed` says that a job did not end,
// and in a session that Claude Code ended.
//
// `claude` is the person's own Claude Code and the only one the SDK is given.
// The bridge sets, reads and logs nothing of how it is signed in.
import { execFile } from 'node:child_process';
import { readdir } from 'node:fs/promises';
import { join } from 'node:path';
import { createInterface } from 'node:readline';
import { pathToFileURL } from 'node:url';

const sdk = await import(pathToFileURL(process.argv[2]).href);

// A call of CYFR's may wait for a person's answer for as long as they take:
// Claude Code neither moves it to the background, by default after two
// minutes, nor gives it up. TOOL_WAIT_MS is the longest a timer takes.
process.env.CLAUDE_CODE_MCP_AUTO_BACKGROUND_MS = '0';
const TOOL_WAIT_MS = 2 ** 31 - 1;
// How long an interrupted turn is given to end, and Claude Code to end once
// its input has: a query closed under it kills it, and with it a renewal of
// its sign-in under way.
const INTERRUPT_MS = 1500;
const END_MS = 3000;
const within = (ms, done) => Promise.race([done, new Promise((resolve) => setTimeout(resolve, ms))]);

const dir = process.cwd();
const say = (event) => process.stdout.write(`${JSON.stringify(event)}\n`);
const words = (error) => String(error?.message ?? error);

// The posts, as the query reads them, until it is ended.
class Posts {
  #waiting = [];
  #wake = () => {};
  #ended = false;
  push(message) {
    this.#waiting.push(message);
    this.#wake();
  }
  end() {
    this.#ended = true;
    this.#wake();
  }
  async *[Symbol.asyncIterator]() {
    for (;;) {
      while (this.#waiting.length) yield this.#waiting.shift();
      if (this.#ended) return;
      await new Promise((resolve) => (this.#wake = resolve));
    }
  }
}

const user = (content, uuid) => ({ type: 'user', uuid, message: { role: 'user', content }, parent_tool_use_id: null });

// The one query of this process.
let running;

// A query of the person's Claude Code, whose every question goes to `asked`
// and is left without an answer.
function open(claude, posts, asked, options) {
  const unanswered = () => {
    asked();
    return new Promise(() => {});
  };
  running = sdk.query({
    prompt: posts,
    options: {
      pathToClaudeCodeExecutable: claude,
      cwd: dir,
      canUseTool: unanswered,
      onElicitation: unanswered,
      stderr: (text) => process.stderr.write(text),
      ...options,
    },
  });
  return running;
}

// What a query that is no turn's runs with: nothing kept, no tool, no MCP
// server and no hook, while the person's own settings, where a provider may
// be chosen, stay.
const PROBE = {
  persistSession: false,
  tools: [],
  strictMcpConfig: true,
  settingSources: ['user'],
  settings: { disableAllHooks: true },
  settingsDelivery: 'argv',
  permissionMode: 'default',
};

// Ends a query's input and waits for Claude Code to end by itself, which
// `ended` says it did.
async function end(query, posts, ended) {
  posts.end();
  await within(END_MS, ended);
  query.close();
}

async function read(query, each) {
  for await (const message of query) each(message);
}

async function models({ claude }) {
  const posts = new Posts();
  let asked = false;
  const query = open(claude, posts, () => (asked = true), PROBE);
  const ended = read(query, () => {}).catch(() => {});
  const listed = await query.supportedModels();
  await end(query, posts, ended);
  say(asked ? { t: 'asked' } : { t: 'models', models: listed });
}

// One prompt, whose whole outcome the driver judges: the model the listing
// says the one asked for runs as, what the program says it runs with, the
// tools it called and its result.
async function check({ claude, model, prompt }) {
  const posts = new Posts();
  let asked = false;
  let query;
  let result;
  const resulted = new Promise((resolve) => (result = resolve));
  const outcome = { t: 'checked', called: [] };
  const stop = () => {
    asked = true;
    result();
  };
  query = open(claude, posts, stop, { ...PROBE, maxTurns: 1, ...(model && { model }) });
  const ended = read(query, (message) => {
    if (message.type === 'system' && message.subtype === 'init') {
      outcome.init = { model: message.model, tools: message.tools, mcp_servers: message.mcp_servers };
    } else if (message.type === 'assistant') {
      for (const block of message.message.content) if (block.type === 'tool_use') outcome.called.push(block.name);
      if (message.error) outcome.error = message.error;
    } else if (message.type === 'result') {
      outcome.result = message;
      result();
    }
  }).catch((error) => process.stderr.write(`bridge: ${words(error)}\n`));
  const listed = await query.supportedModels();
  outcome.expected = model && (listed.find((entry) => entry.value === model)?.resolvedModel ?? model);
  posts.push(user([{ type: 'text', text: prompt }], crypto.randomUUID()));
  await Promise.race([resulted, ended]);
  await end(query, posts, ended);
  say(asked ? { t: 'asked' } : outcome);
}

// Points the SDK's session functions at the folder Claude Code keeps its
// sessions in, which they take from the environment alone and the person's
// settings may move: its own status names it. Nothing else of that answer is
// read, and it comes after a query is started, which finds the folder itself.
async function locate(claude) {
  const status = await new Promise((resolve) => execFile(claude, ['auth', 'status'], (_error, out) => resolve(out)));
  const { configDirectory } = JSON.parse(status);
  if (!configDirectory) throw new Error('Claude Code did not name its configuration directory');
  process.env.CLAUDE_CONFIG_DIR = configDirectory;
}

// Whether the session is in none of the program's folders, once they are
// located. `getSessionInfo` answers undefined for one it does not find, and
// also for a sidechain, one with no summary and one it could not read, so the
// folder that Claude Code documents for its transcripts,
// `projects/<project>/<session>.jsonl`, is listed whole: one entry of the
// session's name, or one folder that does not list, and its absence is not
// proven.
async function absent(session) {
  if ((await sdk.getSessionInfo(session, { dir })) || (await sdk.getSessionInfo(session))) return false;
  const list = async (folder) => {
    try {
      return await readdir(folder);
    } catch (error) {
      if (error.code === 'ENOENT' || error.code === 'ENOTDIR') return undefined;
      throw error;
    }
  };
  try {
    const config = process.env.CLAUDE_CONFIG_DIR;
    const projects = await list(join(config, 'projects'));
    // With no folder of projects, the one that would hold it still lists.
    if (!projects) return Boolean((await list(config)) ?? (await list(join(config, '..'))));
    for (const project of projects) {
      const names = (await list(join(config, 'projects', project))) ?? [];
      if (names.some((name) => name.startsWith(session))) return false;
    }
    return true;
  } catch (error) {
    process.stderr.write(`bridge: the sessions do not list: ${words(error)}\n`);
    return false;
  }
}

async function forget({ claude, session }) {
  await locate(claude);
  try {
    await sdk.deleteSession(session, { dir });
  } catch (error) {
    // Not found, or not whole: what is there now says which.
    process.stderr.write(`bridge: ${words(error)}\n`);
  }
  say({ t: (await absent(session)) ? 'forgot' : 'left' });
}

// The posts of `pending` the session's history holds: none when it cannot be
// read, which says nothing of a post it leaves out.
async function heldOf({ claude, session, pending }) {
  if (!pending.length) return [];
  try {
    await locate(claude);
    const history = await sdk.getSessionMessages(session, { dir });
    return pending.filter((uuid) => history.some((message) => message.uuid === uuid));
  } catch (error) {
    process.stderr.write(`bridge: the history does not read: ${words(error)}\n`);
    return [];
  }
}

async function start(job, commands) {
  const posts = new Posts();
  let query;
  let asked = false;
  let busy = false;
  const interrupt = () => query.interrupt().catch((error) => process.stderr.write(`bridge: ${words(error)}\n`));
  query = open(job.claude, posts, () => {
    if (asked) return;
    asked = true;
    say({ t: 'asked' });
    interrupt();
  }, {
    ...(job.resume ? { resume: job.session } : { sessionId: job.session }),
    ...(job.model && { model: job.model }),
    ...(job.effort && { effort: job.effort }),
    permissionMode: job.mode,
    includePartialMessages: true,
    plugins: job.packs.map((path) => ({ type: 'local', path })),
    // Without `snapshot` off, a resume keeps the instructions the session was
    // first started with.
    systemPrompt: { type: 'preset', preset: 'claude_code', snapshot: false, ...(job.system && { append: job.system }) },
  });
  let opened = false;
  const ended = read(query, (message) => {
    if (!opened) return;
    if (message.type === 'system' && message.subtype === 'init') busy = true;
    if (message.type === 'result') busy = false;
    say({ t: 'message', message });
  }).then(() => 'Claude Code ended', words).then((why) => ({ why }));
  try {
    const listed = await query.supportedModels();
    const servers = await query.mcpServerStatus().catch(() => undefined);
    const held = await heldOf(job);
    opened = true;
    say({ t: 'opened', models: listed, servers: servers?.map(({ name }) => name), held });
  } catch (error) {
    query.close();
    const gone = job.resume && (await locate(job.claude).then(() => absent(job.session)).catch(() => false));
    say(gone ? { t: 'gone' } : { t: 'unopened', words: words(error) });
    return;
  }
  for (;;) {
    const next = await Promise.race([ended, commands.next()]);
    if (next.why) {
      say({ t: 'failed', words: next.why });
      return;
    }
    if (next.done) break;
    const command = next.value;
    if (command.op === 'post') {
      busy = true;
      posts.push(user(command.content, command.uuid));
    } else if (command.op === 'bind') {
      bind(query, command).then(say, (error) => say({ t: 'bound', words: words(error) }));
    }
  }
  if (busy) {
    interrupt();
    const settled = async () => {
      while (busy) await new Promise((resolve) => setTimeout(resolve, 20));
    };
    await within(INTERRUPT_MS, Promise.race([settled(), ended]));
  }
  await end(query, posts, ended);
}

// CYFR's server under the name the driver chose beside the person's own, and
// its calls allowed, since CYFR's gate decides each: no other call is.
async function bind(query, { name, command, args }) {
  const set = await query.setMcpServers({ [name]: { type: 'stdio', command, args, timeout: TOOL_WAIT_MS } });
  if (set.errors?.[name]) throw new Error(set.errors[name]);
  await query.applyFlagSettings({ permissions: { allow: [`mcp__${name}__*`] } });
  for (;;) {
    const servers = (await query.mcpServerStatus()).filter((server) => server.name === name);
    if (servers.some((server) => server.status !== 'pending')) {
      const bound = servers.map(({ source, status, tools }) => ({ name, source, status, tools: tools?.map((tool) => tool.name) }));
      return { t: 'bound', bound };
    }
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
}

// The driver's TERM comes two seconds after its input closed: what still runs
// is closed, and this process ends once it has.
process.on('SIGTERM', () => running?.close());

async function* commandsOf(lines) {
  for await (const line of lines) yield JSON.parse(line);
}

const commands = commandsOf(createInterface({ input: process.stdin, crlfDelay: Infinity }));
const { value: job } = await commands.next();
let status = 0;
try {
  await { models, check, forget, start }[job.op](job, commands);
} catch (error) {
  say({ t: 'failed', words: words(error) });
  status = 1;
}
process.stdout.write('', () => process.exit(status));
