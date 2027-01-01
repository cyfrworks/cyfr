// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The person of the update proof (run.sh), at the home of the install. They
// have an account at the directory's stand-in, set the home up by its link,
// and are kept by the cookie it sets, which each command after that goes in by:
// nobody signs in twice. The install's folder of theirs, PERSON, has their
// account, that cookie and the names of what they made, for this user alone.
//
//   node tests/update-proof/person.mjs COMMAND PERSON ...
//
//   account PERSON DIRECTORY STAND_IN
//       Makes the account at DIRECTORY and writes it to the stand-in, at the
//       address of this machine's own that takes it.
//   sets-up PERSON PORT < TOKEN
//       Sets the home at PORT up by the token of its setup link.
//   makes PERSON PORT MARK
//       What is to outlast the update, each holding MARK: a note, a file of
//       bytes that are drawn here, a model on a canvas, a message in a thread of their own, which
//       their Aqua remembers, one of their crew, who is that Aqua, a credential, a reagent's run,
//       which writes a file of its own once they allowed it to for good, and a
//       reagent of theirs, built.
//   reads PERSON PORT
//       All of it as the home answers it now, one line of JSON: who they are,
//       and each thing whole, a file by its size and its digest.
//   runs PERSON PORT MARK
//       A run begun now, which writes another file and does not ask: what they
//       allowed for good stands.
//   follows PERSON PORT
//       Holds the home to what this tree ships: its scroll is in use, and their
//       Aqua is told this release's soul.
//   builds PERSON PORT VERSION
//       That version of the reagent of theirs, by the Locus of the release that
//       runs now. It needs no other crate, so that its build asks nobody
//       outside for one.
//   program PERSON PORT [MARK]
//       Their program, whose folder is kept: made and MARK written into that
//       folder, or without one opened again. Answers the uid it runs as, its
//       folder, whose the folder and the file in it are, and what the file has.
//
// MARK is the run's own, `update-proof-` and twelve hexadecimal digits, and
// nothing else is taken for one.

import assert from "node:assert/strict";
import { createHash, randomBytes } from "node:crypto";
import { existsSync, readFileSync, readdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";

import { accountsIn, accountsOf, published } from "../lib/accounts.mjs";
import { Home } from "../lib/home.mjs";

const NAME = "update-proof";
const MARK = /^update-proof-[0-9a-f]{12}$/;
const USAGE = "usage: person.mjs account|sets-up|makes|reads|runs|follows|builds|program PERSON ...";
const FILES = "r:local.files";
const BUILT = `r:local.${NAME}`;
const SCROLL = "s:local.cyfr";
const SEED = new URL("../../seed/", import.meta.url);
const KEPT = `data/${NAME}/kept.bin`;
const SAID = `data/${NAME}/said.txt`;
const AGAIN = `data/${NAME}/again.txt`;
/** More than one piece of a file that is read, which is 32 KiB at the most. */
const BYTES = 100_000;
/** How long the home may take for what it does by itself: fill an athanor, end a turn. */
const WITHIN = 120_000;
/** How a run and a turn end. */
const RUN_ENDED = ["completed", "failed", "stopped", "lapsed", "uncertain"];
const TURN_ENDED = ["answered", "stopped", "failed"];

/** The soul this tree ships, as Aqua reads it (crates/aqua/src/seed.rs): what follows its settings, without the empty lines around that. */
function soul() {
  const file = readFileSync(new URL("aqua/aqua.md", SEED), "utf8");
  const ends = file.indexOf("\n---\n");
  assert.ok(file.startsWith("---\n") && ends > 0, "the soul has no settings before it");
  return file.slice(ends + 5).replace(/^\n+|\n+$/g, "");
}

const kept = (person, name) => join(person, name);
const keeps = (person, name, text) => writeFileSync(kept(person, name), text, { mode: 0o600 });
const held = (person) => JSON.parse(readFileSync(kept(person, "made.json"), "utf8"));
const account = (person) => accountsIn(kept(person, "accounts.json"))[NAME];
const homeAt = (port) => new Home({ origin: `http://localhost:${port}`, port: Number(port) });
const sessionOf = (person, port) => homeAt(port).session(readFileSync(kept(person, "cookie"), "utf8"), account(person));

/** `mark`, which is written into files and typed into a shell, where it is a run's. */
function marked(mark) {
  if (!MARK.test(mark)) throw new Error(`${JSON.stringify(mark)} is not a run's mark`);
  return mark;
}

/** Asks until `asks` answers something, for as long as the home may take. */
async function until(what, asks) {
  for (const end = Date.now() + WITHIN; ; ) {
    const found = await asks();
    if (found !== undefined) return found;
    if (Date.now() > end) throw new Error(`never: ${what}`);
    await new Promise((resolve) => setTimeout(resolve, 250));
  }
}

/**
 * Has the reagent that keeps files write `text` to `path`, and answers the run
 * once it completed. It asks its person before it writes below `data/`, and
 * `verdict` is what they say; without one they allowed it before, and it is not
 * to ask again.
 */
async function writes(session, path, text, verdict) {
  const sync = await session.sync();
  try {
    const cards = sync.sub("system.cards");
    const { started } = await sync.call("run.start", { entry: FILES, function: "api#write-text", input: { path, content: text } });
    const events = sync.sub("run.events", { run: started.run });
    if (verdict !== undefined) {
      const asks = await events.until(({ state }) => state?.card);
      const card = await cards.until((it) => (it.card === asks ? it : undefined));
      await sync.call("system.settle", { card: card.card, revision: card.revision, verdict });
    }
    const ended = await events.until(({ state }) => {
      if (state?.card && verdict === undefined) throw new Error("the run asks for what its person allowed for good");
      return RUN_ENDED.includes(state?.state) ? state.state : undefined;
    });
    assert.equal(ended, "completed", `the run of ${FILES} ended ${ended}`);
    return started.run;
  } finally {
    sync.close();
  }
}

/** A file of theirs, whole, a piece after the other. */
async function read(session, path) {
  const pieces = [];
  for (let from = 0; from !== undefined; ) {
    const { piece } = await session.call("file.read", { path, from });
    pieces.push("text" in piece.content ? Buffer.from(piece.content.text) : Buffer.from(piece.content.base64, "base64"));
    from = piece.next;
  }
  return Buffer.concat(pieces);
}

/** What their reagent is built from at `version`: it offers nothing to call. */
const sourceAt = (version) => ({
  "cyfr-manifest.json": JSON.stringify({ name: NAME, publisher: "local", version, description: "Built by each release of the update proof." }),
  "Cargo.toml": `[package]\nname = "${NAME}"\nversion = "${version}"\nedition = "2024"\n\n[lib]\ncrate-type = ["cdylib"]\n`,
  "Cargo.lock": `version = 4\n\n[[package]]\nname = "${NAME}"\nversion = "${version}"\n`,
  "src/lib.rs": "//! Nothing: that it is built is the whole of it.\n",
  "wit/world.wit": `package local:${NAME}@${version};\n\nworld reagent {\n    include cyfr:host/reagent@1.0.0;\n}\n`,
});

/** What was said in their thread, up to the end of the turn that answered it. */
async function said(session, thread) {
  const sync = await session.sync();
  try {
    const messages = [];
    const turn = await sync.sub("thread.events", { thread }).until(
      (event) => {
        if (event.message) messages.push(event.message);
        return TURN_ENDED.includes(event.turn?.state) ? event.turn : undefined;
      },
      { within: WITHIN },
    );
    return { messages, turn };
  } finally {
    sync.close();
  }
}

/**
 * What their Aqua remembers of `message`, found by its words. The home learns
 * of a message by itself, behind whoever sent it, and asks no model for it.
 */
async function remembered(session, message) {
  const { recalled } = await session.call("memory.recall", { about: message.body, limit: 50 });
  return recalled.memories.find(({ memory }) => memory === message.id);
}

const commands = {
  async account(person, directory, standIn) {
    const [made] = accountsOf(kept(person, "accounts.json"), directory, [NAME]);
    await published(standIn, made);
  },

  async setsUp(person, port) {
    const session = await homeAt(port).setUp(account(person), readFileSync(0, "utf8").trim());
    keeps(person, "cookie", session.cookie);
    const { athanor } = await session.call("athanor.get", {});
    return { person: athanor.person };
  },

  async makes(person, port, mark) {
    const session = sessionOf(person, port);
    // An athanor is filled with what ships as the home finds the record it is owed.
    await until("their athanor has the reagents that ship", async () => {
      const { entries } = await session.call("entry.search", { text: "files" });
      return JSON.stringify(entries).includes(FILES) || undefined;
    });
    await session.call("note.add", { body: mark });
    await session.adds({ name: NAME, title: mark, text: mark });
    const bytes = randomBytes(BYTES);
    await session.call("file.write", { path: KEPT, content: { base64: bytes.toString("base64") } });
    const { created } = await session.call("thread.create", { title: mark });
    const plate = readFileSync(new URL("../fixtures/canvas_assets/plate.glb", import.meta.url));
    const path = `data/${NAME}/plate.glb`;
    const { written } = await session.call("file.write", { path, content: { base64: plate.toString("base64") } });
    const { applied } = await session.call("canvas.apply", { thread: created.thread, base: 0, ops: [
      { bring: { asset: "plate", file: path, seen: written.revision } },
      { add: { node: "yard", is: { scene: {} } } },
      { add: { node: "plate", at: { inside: "yard" }, is: { model: { asset: "plate" } } } },
    ] });
    assert.equal(applied.revision, 1);
    await session.call("message.send", { thread: created.thread, body: mark });
    const credential = await session.stores({
      name: mark,
      fields: { value: randomBytes(24).toString("base64url") },
      destination: { hosts: ["fixture.test"], scheme: "https", port: 443, methods: ["GET"], paths: [] },
    });
    const run = await writes(session, SAID, mark, "allow_always");
    await commands.builds(person, port, "1.0.0");
    keeps(person, "made.json", JSON.stringify({ thread: created.thread, credential: credential.entry, run }));
    const sent = (await said(session, created.thread)).messages[0];
    await until("their Aqua remembers what they said", () => remembered(session, sent));
    // What the home answers of them is what was given to it, before anything is asked to outlast an update.
    const all = await commands.reads(person, port);
    assert.deepEqual(all.notes.map(({ body }) => body), [mark]);
    assert.deepEqual([all.member.title, all.member.text, all.member.revision, all.aqua], [mark, mark, 1, NAME]);
    assert.deepEqual(all.file, { size: BYTES, sha256: createHash("sha256").update(bytes).digest("hex") });
    assert.equal(all.canvas.assets[0].blob, `sha256:${createHash("sha256").update(plate).digest("hex")}`);
    assert.deepEqual([all.thread.title, all.thread.messages[0].author, all.thread.messages[0].body], [mark, { person: all.person }, mark]);
    assert.deepEqual([all.memory.kind, all.memory.text], ["person", mark]);
    assert.deepEqual([all.credential.name, all.credential.state], [mark, "live"]);
    assert.equal(all.said, mark);
    assert.deepEqual(all.built.versions.map(({ version }) => version), ["1.0.0"]);
  },

  async reads(person, port) {
    const session = sessionOf(person, port);
    const made = held(person);
    const { athanor } = await session.call("athanor.get", {});
    const { notes } = await session.call("note.list", {});
    const { crew } = await session.call("crew.list", {});
    const file = await read(session, KEPT);
    const { threads } = await session.call("thread.list", {});
    const thread = threads.threads.find(({ id }) => id === made.thread);
    const spoken = await said(session, made.thread);
    const { entry } = await session.call("vault.list", { entry: made.credential });
    const { run } = await session.call("run.get", { run: made.run });
    const { entry: built } = await session.call("entry.inspect", { entry: BUILT });
    const { canvas } = await session.call("canvas.read", { thread: made.thread });
    return {
      person: athanor.person,
      athanor: athanor.athanor,
      administrator: athanor.administrator,
      notes: notes.notes,
      member: crew.members.find(({ name }) => name === NAME),
      aqua: crew.aqua.is,
      file: { size: file.length, sha256: createHash("sha256").update(file).digest("hex") },
      canvas,
      thread: { ...thread, ...spoken },
      memory: await remembered(session, spoken.messages[0]),
      credential: entry.entry,
      run,
      said: (await read(session, SAID)).toString(),
      built,
    };
  },

  async runs(person, port, mark) {
    const session = sessionOf(person, port);
    const run = await writes(session, AGAIN, mark);
    assert.notEqual(run, held(person).run, "the run is the one before it");
    assert.equal((await read(session, AGAIN)).toString(), mark);
  },

  async follows(person, port) {
    const session = sessionOf(person, port);
    const [version] = readdirSync(new URL("entries/local/s/cyfr/", SEED));
    const { entry } = await session.call("entry.inspect", { entry: SCROLL });
    assert.deepEqual([entry.active, entry.origin], [version, "seed"]);
    const { aqua } = (await session.call("crew.list", {})).crew;
    assert.equal(aqua.shipped, true);
    assert.ok(aqua.text === soul(), "their Aqua is not told this release's soul");
  },

  async builds(person, port, version) {
    const session = sessionOf(person, port);
    const held = await session.call("entry.inspect", { entry: BUILT }).catch(() => undefined);
    let at = held?.entry.source.revision ?? 0;
    for (const [path, text] of Object.entries(sourceAt(version))) {
      const { written } = await session.call("source.write", { entry: BUILT, at, path, content: { text } });
      assert.ok(written, `${path} was written by somebody else`);
      at = written.revision;
    }
    const { build } = await session.call("build.compile", { entry: BUILT });
    assert.notEqual(build.build, held?.entry.build.build, "the build is the one before it");
    const entry = await until(`${build.entry} is built`, async () => {
      const { entry: now } = await session.call("entry.inspect", { entry: BUILT });
      if (now.build.state === "refused") throw new Error(`${build.entry} is not built: ${now.build.reason}`);
      return now.build.build === build.build && now.build.state === "built" ? now : undefined;
    });
    assert.ok(entry.versions.some((it) => it.version === version), `${version} was built and is not there`);
  },

  async program(person, port, mark) {
    const session = sessionOf(person, port);
    if (mark !== undefined) await session.confirmed("program.create", { program: NAME, way: "terminal", command: "sh", folder: { kept: { megabytes: 64 } } });
    const sync = await session.sync();
    try {
      const { opened } = await sync.call("program.session", { program: NAME, act: { open: { columns: 1000, rows: 24 } } });
      const shown = sync.sub("program.output", { program: NAME, session: opened.session });
      const writes = mark === undefined ? "" : `printf %s '${mark}' >mark; `;
      // What is typed is shown too, and has no digit where the answer has one.
      const asks = `${writes}printf '{"uid":%s,"home":"%s","home_owner":%s,"mark":"%s","mark_owner":%s}\\n' "$(id -u)" "$PWD" "$(stat -c %u .)" "$(cat mark)" "$(stat -c %u mark)"\n`;
      await sync.call("program.input", { program: NAME, session: opened.session, input: { base64: Buffer.from(asks).toString("base64") } });
      let text = "";
      const told = await shown.until(
        (written) => {
          if (written.ended) throw new Error(`the program ended: ${written.ended.reason ?? "with no reason"}: ${text.slice(-400)}`);
          text += Buffer.from(written.base64 ?? "", "base64").toString();
          return text.match(/\{"uid":\d.*?\}/)?.[0];
        },
        { within: WITHIN },
      );
      await sync.call("program.session", { program: NAME, act: { close: { session: opened.session } } });
      return JSON.parse(told);
    } finally {
      sync.close();
    }
  },
};

/** The command's answer, where it has one. */
function does(command, person, [first, second]) {
  switch (command) {
    case "account":
      return commands.account(person, first, second);
    case "sets-up":
      return commands.setsUp(person, first);
    case "makes":
      return commands.makes(person, first, marked(second));
    case "reads":
      return commands.reads(person, first);
    case "runs":
      return commands.runs(person, first, marked(second));
    case "follows":
      return commands.follows(person, first);
    case "builds":
      return commands.builds(person, first, second);
    case "program":
      return commands.program(person, first, second === undefined ? undefined : marked(second));
    default:
      console.error(USAGE);
      process.exit(64);
  }
}

const [command, person, ...rest] = process.argv.slice(2);
if (!person || !existsSync(person)) {
  console.error(USAGE);
  process.exit(64);
}
try {
  const answer = await does(command, person, rest);
  if (answer) console.log(JSON.stringify(answer));
} catch (why) {
  console.error(`${command}: ${why.message}`);
  process.exit(1);
}
