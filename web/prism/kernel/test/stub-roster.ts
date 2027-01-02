// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What the stub home answers of the operations it only reads: one of each
// thing a page of the application shows, some of it as hostile as an
// outsider's text may be. Nothing here changes.

type Json = Record<string, any>;

export const ME = "usr_01a09fee-045b-770b-b745-a62792bb8701";
export const OTHER_PERSON = "usr_01a09fee-045b-770b-b745-a62792bb8702";
export const RUN = "exec_01a09fee-045b-770b-b745-a62792bb8798";
const STANDING = "std_01a09fee-045b-770b-b745-a62792bb8798";
const SHARE = "shr_01a09fee-045b-770b-b745-a62792bb8798";
const DIGEST = `sha256:${"ab".repeat(32)}`;
const HOSTILE = '<img src=x onerror="globalThis.ran = true"> [x](javascript:globalThis.ran=true)';
const AT = 1_798_000_000_000;

/** The files there are, by their paths. */
export const FILES: Record<string, Buffer> = {
  "data/notes.md": Buffer.from(`# Notes\n\nSee [the docs](https://docs.example/a) and ${HOSTILE}\n`),
  "data/pixel.png": Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==", "base64"),
  "data/reports/long.txt": Buffer.from("0123456789".repeat(5000)),
  // Whoever is here was shown around: what is new to a person is offered in a test of its own.
  "data/prism-appearance.json": Buffer.from(`${JSON.stringify({ version: 1, theme: "system", lens: "studio", around: "done" })}\n`),
};
/** How much of a file one answer holds. */
const PIECE = 32_768;

const ENTRY: Json = {
  entry: "t:local.weather-lookup",
  active: "0.5.0",
  origin: "seed",
  follows: "release",
  offered: "0.6.0",
  versions: [{ version: "0.5.0", digest: DIGEST, origin: "seed", stored_at: AT }],
  described: { version: "0.5.0", digest: DIGEST, manifest: { title: "Weather Lookup", about: HOSTILE, defaults: { days: 3 } } },
  source: { revision: 3, more: false, files: [{ path: "index.html", bytes: 120 }] },
};
const RUNNING = { run: RUN, entry: "r:local.http:2.0.4", function: "api#fetch", origin: "schedule", started_at: AT, ended_at: AT + 900, state: "completed", input: `{"url":"${HOSTILE.replaceAll('"', "'")}"}` };

/** What `op` answers of `args`, or nothing where the stub reads no such thing. */
/** The private link of the home these answer for, as its directory's page hands it out. */
export const PLAIN_LINK = "https://cyfr.run/open#1/4000/tcAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA/hm66mhqsq43xng7g77b4uinxcpq2xkz5v4l5d7w3j2f6a";

export function reads(op: string, args: Json): Json | undefined {
  switch (op) {
    case "athanor.get":
      return { athanor: { administrator: true, athanor: "ath_01a09fee-045b-770b-b745-a62792bb8798", bytes: 123_456, person: ME, name: "me", name_read: true, state: "live" } };
    case "door.list":
      if (args.show === "rules") return { rules: { more: false, rules: [{ account: "alice", person: ME, rule: "allow" }, { account: `per_${"5e".repeat(30)}c0de`, rule: "deny" }] } };
      if (args.show === "invitations") return { invitations: { more: false, invitations: [{ invitation: "i1", label: "Sam", expires_at: AT }] } };
      return { people: { more: false, people: [{ account: "alice", administrator: true, admitted: true, bytes: 1, erasable: false, person: ME, name: "me", state: "live" }, { account: "bob", administrator: false, admitted: true, bytes: 2, erasable: false, person: OTHER_PERSON, name: "bob", state: "live" }] } };
    case "entry.search":
      return { entries: { more: false, entries: [{ entry: ENTRY.entry, active: "0.5.0", description: `Looks the weather up. ${HOSTILE}`, origin: "seed" }, { entry: "r:local.http", active: "2.0.4", description: "Fetches a page.", origin: "seed" }] } };
    case "entry.inspect":
      if (args.file && String(args.entry).split(":").length === 3) return { held: { content: { text: HOSTILE }, digest: DIGEST, path: args.file, version: args.entry.split(":")[2] } };
      if (args.file) return { file: { content: { text: HOSTILE }, path: args.file, revision: 3 } };
      if (args.webhook) return { webhook: { is: args.webhook === "api#fetch" ? "takes" : "unknown", digest: DIGEST, fills: "webhook", others: ["api#fetch"] } };
      if (args.functions) return { functions: { digest: DIGEST, document: { functions: [...(/^r:local\.open(?:ai|router)\b/.test(args.entry) ? [{ name: "model:chat/chat@1.0.0#chat", json: true, params: [] }] : []), { name: "api#fetch", json: true, params: [{ name: "url", type: "string" }, { name: "headers", type: { option: "string" } }] }] }, version: "2.0.4" } };
      return { entry: { ...ENTRY, entry: args.entry } };
    case "build.toolchains":
      return { toolchains: { toolchains: [{ name: "rust", digest: DIGEST }] } };
    case "file.list": {
      const under = Object.entries(FILES).filter(([path]) => path.startsWith(args.folder));
      const folders = new Set(under.map(([path]) => path.slice(args.folder.length)).filter((rest) => rest.includes("/")).map((rest) => rest.slice(0, rest.indexOf("/"))));
      const files = under.filter(([path]) => !path.slice(args.folder.length).includes("/"));
      return { files: { files: [...[...folders].map((folder) => ({ folder })), ...files.map(([path, { length }]) => ({ file: { name: path.slice(args.folder.length), revision: 1, size: length, written_at: AT } }))] } };
    }
    case "file.read": {
      const file = FILES[args.path];
      if (!file) return undefined;
      const from = args.from ?? 0;
      const next = from + PIECE < file.length ? { next: from + PIECE } : {};
      return { piece: { content: { base64: file.subarray(from, from + PIECE).toString("base64") }, revision: 1, size: file.length, ...next } };
    }
    case "file.offers":
      return { offers: { offers: [] } };
    case "run.list":
      return { runs: { runs: [RUNNING] } };
    case "run.get":
      return { run: { run: RUNNING, input: RUNNING.input, output: `{"said": "${HOSTILE.replaceAll('"', "'")}"}`, uncertain: [] } };
    case "schedule.list":
      return { schedules: { schedules: [{ schedule: STANDING, revision: 1, title: "Morning", state: "active", starts: { reagent: "r:local.http" }, when: { cron: { expression: "0 8 * * 1-5", zone: 60 } }, next: AT }] } };
    case "feed.list":
      return { feeds: { feeds: [{ feed: STANDING, revision: 1, name: "weather", label: "Weather", entry: "r:local.http", function: "api#fetch", every_minutes: 60, state: "active" }] } };
    case "webhook.list":
      return { webhooks: { webhooks: [{ webhook: STANDING, title: "Pushes", path: "/hooks/abc", starts: { reagent: "r:local.http" }, state: "active" }] } };
    case "program.list":
      return { programs: { programs: [{ program: "shell", command: "bash", way: "terminal", environment: ["HOME"], keys: [], folder: { scratch: {} }, hosts: ["github.com"], revision: 1, sessions: [], ended: [] }] } };
    case "program.inspect":
      return { program: { program: args.program, revision: 1, way: "terminal", command: "bash", environment: [{ name: "LANG", is: { text: "C" } }], keys: [], folder: { scratch: {} }, hosts: ["github.com"] } };
    case "program.refusals":
      return { refusals: { revision: 1, refusals: [{ host: "raw.githubusercontent.com", reason: "not_named", at: AT }, { host: "ipv6.example", reason: "no_ipv4", at: AT }] } };
    case "share.list":
      return args.share ? { uses: { share: args.share, uses: [{ person: OTHER_PERSON, count: 3 }] } } : { shares: { more: false, offered: [{ share: SHARE, subject: "ent_01a09fee-045b-770b-b745-a62792bb8791", owner: OTHER_PERSON }], yours: [{ share: SHARE, subject: "ent_01a09fee-045b-770b-b745-a62792bb8792", audience: { person: OTHER_PERSON }, caps: {}, state: "live", used_today: 3 }] } };
    case "channel.list":
      return { channels: { more: false, channels: [{ channel: STANDING, platform: "telegram", state: "active", allow_once: false, made_at: AT, chat: "4729" }] } };
    case "session.list":
      return { listed: { more: false, devices: [{ device: "k1", name: "Laptop", state: "admitted", at: AT, here_at: AT }], sessions: [{ session: "s", address: "https://home.example", here: true, opened_at: AT, expires_at: AT }] } };
    case "pairing.waiting":
      return { waiting: { devices: [] } };
    case "pairing.expect":
      return args.open ? { expected: { links: { app: PLAIN_LINK }, expires_at: Date.now() + 600_000 } } : { called_off: {} };
    case "door.allow":
      return { allowed: { account: args.account } };
    case "door.expect":
      return args.open ? { expected: { account: args.account, links: { app: PLAIN_LINK }, expires_at: Date.now() + 600_000 } } : { called_off: { account: args.account } };
    case "session.whose":
      return { whose: { account: "per_0e0e0e0e0e0e0e0e0e0e0e0e0e0e0e0e0e0e0e0e0e0e0e0e0e0e0e0ea11ce001" } };
    case "crew.list":
      return { crew: { aqua: { text: "You are Aqua.", tools: [], revision: 1, shipped: false, is: "ada" }, members: [{ name: "ada", title: "Ada", brain: { model: { reagent: "r:local.openai", model: "gpt-5.2" } }, retired: false, revision: 1, shipped: true, text: "You write.", tools: [] }] } };
    case "crew.inspect": {
      const whole = { name: args.name, revision: 1, retired: false, offered: false };
      if (args.name === "rules") return { crew: { crew: { ...whole, release: { revision: 1, text: "Be kind." } } } };
      // The role has its person's own words beside those it comes with, and whoever of the crew has it thinks for it.
      if (args.name === "aqua") return { crew: { crew: { ...whole, text: "You are Aqua.", release: { revision: 1, text: `You write what you are asked to write. ${"You say what you are not sure of, and ask before you guess. ".repeat(6)}`, tools: [] } } } };
      return { crew: { crew: { ...whole, title: "Ada", release: { revision: 1 }, text: "You write.", brain: { model: { reagent: "r:local.openai", model: "gpt-5.2" } }, tools: [] } } };
    }
    case "memory.list":
    case "memory.recall": {
      const memories = [{ memory: "m1", at: AT, kind: "aqua", text: args.about ? `About ${args.about}` : HOSTILE }];
      return op === "memory.list" ? { remembered: { memories, next: args.before ? undefined : 7 } } : { recalled: { memories } };
    }
    case "note.list":
      return { notes: { notes: [{ note: "n1", at: AT, body: HOSTILE, by: "aqua" }] } };
    case "toolserver.list":
      return args.server ? { tools: { state: "connected", count: 1, tools: [{ tool: "search", description: HOSTILE }] } } : { servers: { servers: ["search", "weather", "mail", "notes", "maps", "files"].map((server) => ({ server, reached: { url: "https://mcp.example/mcp" }, state: "connected", tools: 1, revision: 1 })) } };
    case "toolserver.check":
      return { checked: { server: args.server, state: "connected" } };
    case "schedule.inspect":
      return { schedule: { schedule: args.schedule, revision: 1, title: "Morning", state: "active", when: { cron: { expression: "0 8 * * *", zone: 0 } }, starts: { reagent: { entry: "r:local.http", function: "api#fetch", input: {} } }, exact: true } };
    case "feed.inspect":
      return { feed: { feed: STANDING, name: args.name, revision: 1, label: "Weather", state: "active", entry: "r:local.http:2.0.4", function: "api#fetch", input: {}, shape: { type: "string" }, every_minutes: 15, exact: true } };
    case "registry.search":
      return { published: { registry: "https://registry.example", entries: [{ entry: "r:alice.weather:1.0.0", description: HOSTILE, deprecated: HOSTILE }] } };
    case "registry.inspect":
      return { registries: { revision: 0, registries: [], namespaces: [], defaults: { revision: 0, registries: ["https://registry.example"], namespaces: [] } } };
    case "toolserver.inspect":
      return { server: { server: args.server, revision: 1, at: { url: { url: "https://mcp.example/mcp" } } } };
    case "usage.read":
      return { usage: { others: [], yours: [{ day: 20_800, kind: "run", amount: 7_200_000 }] } };
    case "settings.ways":
      return { ways: { app: true, browser: "https://home.example" } };
    case "settings.get":
      return { settings: { caps: { seats_per_thread: 20 }, revision: 1 } };
    case "decision.list":
      return { decisions: { decisions: [{ decision: 1, operation: "message.send", title: "Send a message", actor: "person", admitted: true, came_to: "done", at: AT, ended_at: AT }] } };
    case "shared_thread.everyone":
      return { everyone: { more: false, people: [{ person: ME, name: "me" }, { person: OTHER_PERSON, name: "bob" }] } };
    case "shared_thread.people":
      return { people: { more: false, people: [ME, OTHER_PERSON] } };
    default:
      return undefined;
  }
}
