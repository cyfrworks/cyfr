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
//       there is none, signed in at the home as their browser does: by the
//       account alone where the home lets it in; as the first person of a home
//       nobody was put in, by the setup link its operator was given; and
//       otherwise by an invitation of whoever set it up. A session is good at
//       the address it was opened at: `proxy` is the home's name behind its
//       front, `loopback` this machine, and without either it is the first
//       where the home has it. Answers user_id, athanor_id, administrator,
//       token, and cookie, its name.
//   account SUB
//       The account SUB, made as for `person` and signed in nowhere: what a
//       browser's authenticator is given to sign with its passkey (`credential`)
//       and the word that lets it in, by the door it is for: `sign_in` with
//       none, `setup` with the setup link's, `invite` with an invitation's.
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

import { existsSync, readFileSync, readdirSync, renameSync, writeFileSync } from "node:fs";
import { execFileSync } from "node:child_process";
import { join, relative } from "node:path";
import { pathToFileURL } from "node:url";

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
    if (!existsSync(this.accountsFile)) return undefined;
    const { directory, accounts } = JSON.parse(readFileSync(this.accountsFile, "utf8"));
    return Object.hasOwn(accounts, name) ? { ...accounts[name], name, directory } : undefined;
  }

  /** The same, made where there is none, and written to the directory. */
  accountOf(name) {
    const { CYFR_DIRECTORY_URL: directory, CYFR_STAND_IN_URL: stand_in } = this.env;
    const asked = { file: this.accountsFile, directory, stand_in, names: [name] };
    execFileSync(process.env.V2_FIXTURE, ["accounts"], { input: JSON.stringify(asked), stdio: ["pipe", "ignore", "inherit"] });
    return this.account(name);
  }

  #keeps(file, value) {
    const path = join(this.folder, file);
    writeFileSync(`${path}.part`, value, { mode: 0o600 });
    renameSync(`${path}.part`, path);
  }

  /** Who is signed in, by cookie: `{ name, at }`. */
  get people() {
    const path = join(this.folder, "people.json");
    return existsSync(path) ? JSON.parse(readFileSync(path, "utf8")) : {};
  }

  keeps(session, name, at) {
    this.#keeps("people.json", JSON.stringify({ ...this.people, [session.cookie]: { name, at } }));
  }

  /** The session the cookie `token` is of. */
  session(token) {
    const kept = this.people[token];
    if (!kept) throw new Error("nobody signed in here has that session");
    return this.home(kept.at).session(token, this.account(kept.name));
  }

  /** The token of the setup link, the first time only: it is good once. */
  setup() {
    const path = join(this.folder, "setup");
    const token = existsSync(path) ? readFileSync(path, "utf8").trim().split("#")[1] : undefined;
    if (token) this.#keeps("setup", "");
    return token;
  }

  /** Signs `account` in at `home` where that lets them in, and else says by which door they would come: `{ session }` or `{ door, word }`. */
  async #door(home, account) {
    try {
      return { session: await home.signIn(account) };
    } catch (why) {
      const reason = why instanceof Refused ? why.rejection.reason : undefined;
      const word = reason === "not_set_up" ? this.setup() : undefined;
      if (word) return { door: "setup", word };
      if (reason === "not_admitted") return { door: "invite", word: await this.#invites(account.name) };
      throw why;
    }
  }

  /** Signs `name` in at the home, by whichever door lets them in, and keeps the cookie it set. */
  async signsIn(name, at = this.env.CYFR_HOST ? "proxy" : "loopback") {
    const [account, home] = [this.account(name) ?? this.accountOf(name), this.home(at)];
    const { session = undefined, door, word } = await this.#door(home, account);
    const opened = session ?? (door === "setup" ? await home.setUp(account, word) : await home.join(account, word));
    this.keeps(opened, name, at);
    return opened;
  }

  /** How a browser of `name`'s is to come in: with which passkey, and by which door with what word. */
  async comesBy(name) {
    const account = this.account(name) ?? this.accountOf(name);
    const { session, door = "sign_in", word = "" } = await this.#door(this.home(), account);
    // It is let in by its account alone: the browser opens a session of its own.
    if (session) await session.call("session.end", {});
    return { credential: virtualCredential(account), door, word };
  }

  /** The code of an invitation for `name`, of the first person signed in here who administers the home. */
  async #invites(name) {
    for (const token of Object.keys(this.people)) {
      const session = this.session(token);
      const who = await session.call("athanor.get", {}).catch(() => undefined);
      if (!who?.athanor.administrator) continue;
      return (await session.call("invitation.create", { label: name })).invited.code;
    }
    throw new Error(`nobody signed in here can invite ${name}`);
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
  account: (cell, sub) => cell.comesBy(sub),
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
