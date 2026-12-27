// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The V2 side of fixture.exs: what a release proof has someone do at a running
// home (release-v2.sh `server_fixture`). It is a person's client and nothing
// more. The home has no other way in, so everything here goes by its public
// addresses (tests/lib/home.mjs), and whoever acts has signed in there. What a
// home is to start with is not made here: that is cyfr-fixture's `seed`, which
// writes it before anything opens it (release-v2.sh `cell_seed`).
//
//   node tests/release-boot/fixture.mjs CELL COMMAND [ARGUMENT...]
//
// Each command answers one line, `FIXTURE=` and a JSON object. One that the
// home refuses exits 1, with the refusal on standard error and no argument of
// it, but for `console` and `confirmed`, whose answer says why. A TOKEN is a
// session's cookie as the home set it, which the first command answers.
//
//   person SUB [loopback|proxy]
//       The person of the account SUB, made at the cell's directory where
//       there is none, signed in at the home as their browser does, by their
//       account alone. A home that does not let them in so refuses the command:
//       nobody is let in by another way than the proof asked for. A session is
//       good at the address it was opened at: `proxy` is the home's name behind
//       its front, `loopback` this machine, and without either it is the first
//       where the home has it. Answers user_id, athanor_id, administrator,
//       token, and cookie, its name.
//   sets-up SUB [loopback|proxy]
//       The same, by the setup link the home's operator was given.
//   joins SUB TOKEN [loopback|proxy]
//       The same, by an invitation that the administrator of TOKEN makes.
//   account SUB sign_in|setup|invite [TOKEN]
//       What a browser of SUB's needs to come in by one of those doors, who is
//       signed in nowhere by this: what its authenticator is given to sign with
//       the passkey (`credential`), and the `word` of the link it opens, for an
//       invitation one that the administrator of TOKEN makes.
//   signed SUB COOKIE
//       That account signed in at the home's name in a browser, by the cookie
//       the home set there. Answers what `person` does.
//   console TOKEN OPERATION ARGUMENTS_JSON
//       One call. Answers `ok` and what it did, or `error`, the refusal.
//   confirmed TOKEN OPERATION ARGUMENTS_JSON [refused]
//       One call its person signs for (`Session.confirmed`). With `refused` two
//       wrong signatures are given first, another person's and one over another
//       change, and `refused` says how the home refused each.
//   vault TOKEN NAME FIELD VALUE
//       A credential NAME, sealed to the teller's own key and signed for: an
//       `api_key` for the field `value`, and else a `bundle` of the one field
//       FIELD, which code may be shown. Answers its id and name.
//   tincture TOKEN DIR NAME
//       The files below DIR as the person's tincture `t:local.NAME`, built and
//       chosen. Answers its name and the entry at its version.
//   page TOKEN NAME
//       That tincture opened: its frame, and the path of its page.
//   key TOKEN NAME
//       A chat app of the person's own, NAME: the token it calls with, `key`,
//       which is what a machine presents to a V2 home.

import { existsSync, readFileSync, readdirSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { join, relative } from "node:path";
import { pathToFileURL } from "node:url";

import { accountsIn, accountsOf, published } from "../lib/accounts.mjs";
import { Home, Refused, passkeySigns, virtualCredential } from "../lib/home.mjs";

const MANIFEST = "cyfr-manifest.json";
/** How long a tincture nothing builds may take to be made. */
const MADE_MS = 30_000;

/** A cell of release-v2.sh, by its folder. */
export class Cell {
  constructor(folder, accounts = process.env.CELL_ACCOUNTS) {
    this.folder = folder;
    this.accountsFile = accounts;
    const lines = readFileSync(join(folder, ".env"), "utf8").split("\n").filter(Boolean);
    this.env = Object.fromEntries(lines.map((line) => [line.slice(0, line.indexOf("=")), line.slice(line.indexOf("=") + 1)]));
  }

  /** The home at one of its addresses. */
  home(at = this.env.CYFR_HOST ? "proxy" : "loopback") {
    const { CYFR_PORT: port, CYFR_PROXY_PORT: proxy, CYFR_HOST: host } = this.env;
    if (at === "loopback") return new Home({ origin: `http://localhost${port === "80" ? "" : `:${port}`}`, port: Number(port) });
    if (at !== "proxy" || !host) throw new Error(`the cell has no address ${at}`);
    return new Home({ origin: `https://${host}`, port: Number(proxy) });
  }

  /** The account the proof calls `name`, with its keys, or nothing. */
  account(name) {
    return accountsIn(this.accountsFile)[name];
  }

  /** The same, made where there is none, and written to the directory. */
  async accountOf(name) {
    const [account] = accountsOf(this.accountsFile, this.env.CYFR_DIRECTORY_URL, [name]);
    await published(this.env.CYFR_STAND_IN_URL, account);
    return account;
  }

  /** Who is signed in, by cookie: `{ name, at }`. */
  get people() {
    const path = join(this.folder, "people.json");
    return existsSync(path) ? JSON.parse(readFileSync(path, "utf8")) : {};
  }

  keeps(session, name, at) {
    const path = join(this.folder, "people.json");
    writeFileSync(`${path}.part`, JSON.stringify({ ...this.people, [session.cookie]: { name, at } }), { mode: 0o600 });
    renameSync(`${path}.part`, path);
    return session;
  }

  /** The session the cookie `token` is of. */
  session(token) {
    const kept = this.people[token];
    if (!kept) throw new Error("nobody signed in here has that session");
    return this.home(kept.at).session(token, this.account(kept.name));
  }

  /** The token of the setup link the home's operator was given, for as long as nobody came in by it. */
  get setup() {
    const path = join(this.folder, "setup");
    const token = existsSync(path) ? readFileSync(path, "utf8").trim().split("#")[1] : undefined;
    if (!token) throw new Error("the home's operator has no setup link that is not used");
    return token;
  }

  /** The code of an invitation for `name`, of the administrator whose session `token` is. */
  async invites(name, token) {
    return (await this.session(token).call("invitation.create", { label: name })).invited.code;
  }

  /** Where somebody is signed in who does not say where. */
  get front() {
    return this.env.CYFR_HOST ? "proxy" : "loopback";
  }

  /** Signs `name` in by their account alone. */
  async signsIn(name, at = this.front) {
    return this.keeps(await this.home(at).signIn(await this.accountOf(name)), name, at);
  }

  /** Has `name` set the home up. The link is good until they have. */
  async setsUp(name, at = this.front) {
    const session = await this.home(at).setUp(await this.accountOf(name), this.setup);
    rmSync(join(this.folder, "setup"));
    return this.keeps(session, name, at);
  }

  /** Has `name` join by an invitation of the administrator whose session `token` is. */
  async joins(name, token, at = this.front) {
    const account = await this.accountOf(name);
    return this.keeps(await this.home(at).join(account, await this.invites(name, token)), name, at);
  }

  /** What a browser of `name`'s needs to come in by `door`. */
  async comesBy(name, door, token) {
    const words = { sign_in: () => "", setup: () => this.setup, invite: () => this.invites(name, token) };
    if (!Object.hasOwn(words, door)) throw new Error(`a home has no door ${door}`);
    const account = await this.accountOf(name);
    return { credential: virtualCredential(account), door, word: await words[door]() };
  }
}

/** Every file below `folder` by its path there, the manifest first. */
function files(folder) {
  const all = readdirSync(folder, { recursive: true, withFileTypes: true }).filter((entry) => entry.isFile());
  const paths = all.map((entry) => relative(folder, join(entry.parentPath, entry.name)));
  return paths.sort((a, b) => (b === MANIFEST) - (a === MANIFEST) || (a < b ? -1 : 1));
}

/** The files below `folder` as the person's tincture `entry`, built and chosen. Answers it at its version. */
export async function tincture(session, folder, entry) {
  let at = 0;
  for (const path of files(folder)) {
    const bytes = readFileSync(join(folder, path));
    const text = bytes.toString("utf8");
    const content = Buffer.from(text).equals(bytes) ? { text } : { base64: bytes.toString("base64") };
    const { written } = await session.call("source.write", { entry, at, path, content });
    if (!written) throw new Error(`${entry} has a source already`);
    at = written.revision;
  }
  const { build } = await session.call("build.compile", { entry });
  for (const until = Date.now() + MADE_MS; ; ) {
    const { entry: held } = await session.call("entry.inspect", { entry });
    if (held.build?.state === "built") break;
    if (held.build?.state === "refused") throw new Error(`${build.entry} was not made: ${held.build.reason}`);
    if (Date.now() > until) throw new Error(`${build.entry} was not made within ${MADE_MS} ms`);
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
  await session.call("entry.activate", { entry: build.entry });
  return build.entry;
}

/** What `asks` comes to, as `ok`, or the home's refusal of it, as `error`. */
async function outcome(asks) {
  try {
    return { ok: await asks() };
  } catch (why) {
    if (!(why instanceof Refused)) throw why;
    return { error: why.rejection };
  }
}

async function refusedFirst(cell, session, op, args) {
  const raised = await outcome(() => session.call(op, args));
  const card = raised.error?.card;
  if (!card) return raised;
  const other = Object.values(cell.people).find(({ name }) => name !== session.account.name);
  if (!other) throw new Error("nobody else is signed in here, whose signature would be the wrong one");
  const { signing } = await session.card(card);
  const document = JSON.parse(Buffer.from(signing, "base64url"));
  const changed = Buffer.from(JSON.stringify({ ...document, title: "Another change" })).toString("base64url");
  const wrong = async (signed) => (await outcome(() => session.signs(card, () => signed))).error?.reason ?? null;
  const refused = {
    other: await wrong(passkeySigns(cell.account(other.name), signing)),
    changed: await wrong(passkeySigns(session.account, changed)),
  };
  return { ...(await outcome(() => session.confirmed(op, args))), refused };
}

async function who(session) {
  const { athanor } = await session.call("athanor.get", {});
  return { user_id: athanor.person, athanor_id: athanor.athanor, administrator: athanor.administrator, token: session.cookie, cookie: session.home.cookieName };
}

const commands = {
  person: async (cell, sub, at) => who(await cell.signsIn(sub, at)),
  "sets-up": async (cell, sub, at) => who(await cell.setsUp(sub, at)),
  joins: async (cell, sub, token, at) => who(await cell.joins(sub, token, at)),
  account: (cell, sub, door, token) => cell.comesBy(sub, door, token),
  async signed(cell, sub, cookie) {
    const session = cell.home("proxy").session(cookie, cell.account(sub));
    const answer = await who(session);
    cell.keeps(session, sub, "proxy");
    return answer;
  },
  console: (cell, token, op, args) => outcome(() => cell.session(token).call(op, JSON.parse(args))),
  confirmed(cell, token, op, args, refused) {
    const session = cell.session(token);
    if (refused === "refused") return refusedFirst(cell, session, op, JSON.parse(args));
    return outcome(() => session.confirmed(op, JSON.parse(args)));
  },
  async vault(cell, token, name, field, value) {
    const destination = { hosts: ["fixture.test"], scheme: "https", port: 443, methods: ["GET", "POST"], paths: [] };
    const kind = field === "value" ? "api_key" : "bundle";
    const fields = kind === "bundle" ? { [field]: value } : { value };
    const { entry } = await cell.session(token).stores({ name, kind, fields, destination, disclosable: true });
    return { id: entry, name };
  },
  tincture: async (cell, token, folder, name) => ({ name, entry: await tincture(cell.session(token), folder, `t:local.${name}`) }),
  async page(cell, token, name) {
    const { opened } = await cell.session(token).call("frame.open", { entry: `t:local.${name}` });
    return { frame: opened.frame, path: opened.path };
  },
  async key(cell, token, name) {
    const { created } = await cell.session(token).confirmed("channel.create", { label: name });
    return { key: created.token, name };
  },
};

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [folder, command, ...rest] = process.argv.slice(2);
  if (!folder || !Object.hasOwn(commands, command)) {
    console.error(`usage: fixture.mjs CELL ${Object.keys(commands).join("|")} [ARGUMENT...]`);
    process.exit(64);
  }
  try {
    console.log(`FIXTURE=${JSON.stringify(await commands[command](new Cell(folder), ...rest))}`);
  } catch (why) {
    console.error(`${command}: ${why.message}`);
    process.exit(1);
  }
}
