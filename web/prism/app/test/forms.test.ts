// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a form does while its home is slow, away, or was changed by somebody
// else: nothing is sent twice, nothing is written over that its person was
// not shown, and nothing they filled in is lost.

import assert from "node:assert/strict";
import { test } from "node:test";

import { entry } from "../src/entries.ts";
import { BUILT_NOTHING } from "../src/reasons.ts";
import { files } from "../src/files.ts";
import { forgetsSource } from "../src/source.ts";
import { Page as AppPage, type Ground, goesWith, unleft } from "../src/parts.ts";
import { servers } from "../src/servers.ts";
import { aqua } from "../src/settings/aqua.ts";
import { reads } from "../../kernel/test/stub-roster.ts";
import { fixtureDigest } from "../../test/fixture-names.ts";
import { FakeKernel, refusal } from "./home.ts";
import { People } from "../src/people.ts";
import { type Page, page, settle } from "./page.ts";

type Json = Record<string, any>;
const ENTRY = "t:local.weather-lookup";

function setup(answers: Record<string, unknown>) {
  page();
  const kernel = new FakeKernel(new Proxy(answers, { get: (held, op: string) => (op in held ? held[op] : (args: Json) => reads(op, args)) }));
  return { kernel, ground: { kernel: kernel.as, people: new People(kernel.as), go() {}, handed: () => undefined } as unknown as Ground };
}
/** An answer that comes when the test says so. */
function later() {
  let resolve: (answer: unknown) => void = () => {};
  return { promise: new Promise<unknown>((come) => (resolve = come)), resolve: (answer: unknown) => resolve(answer) };
}
const rest = async () => {
  for (let turn = 0; turn < 8; turn++) await settle();
};
const form = (on: Page, title: string) => on.tagged("details").find((fold) => fold.tagged("summary")[0]?.textContent === title) as Page;
const said = (on: Page) => on.classed("trouble")[0]?.textContent ?? "";
const sends = (on: Page) => on.classed("send")[0]?.textContent;

// ── one attempt at a time ────────────────────────────────────

function noted(answer: () => unknown) {
  const { kernel, ground } = setup({ "note.add": answer });
  const done: unknown[] = [];
  const made = new AppPage(ground, "Example").form("note.add", [{ name: "body", kind: "long" }], ({ body }) => ({ body }), (answer) => void done.push(answer)) as unknown as Page;
  const typed = made.tagged("textarea")[0] as Page;
  made.open = true;
  typed.value = "One note.";
  return { kernel, ground, made, typed, done, send: made.classed("send")[0] as Page };
}

test("a form that waits is not sent a second time, nor filled in meanwhile", async () => {
  const note = later();
  const { kernel, made, typed, done, send } = noted(() => note.promise);
  send.click();
  send.click();
  assert.deepEqual([kernel.asked("note.add").length, made.classed("filling")[0]?.inert], [1, true]);
  note.resolve({ added: { note: "one" } });
  await rest();
  assert.deepEqual([done.length, made.open, typed.value, made.classed("filling")[0]?.inert], [1, false, "", false]);
});

const late = (on: Page) => on.classed("feedback")[0]?.textContent ?? "";
const WAYS: [string, (made: Page) => void][] = [
  ["Cancel", (made) => made.button("Cancel").click()],
  ["Escape", (made) => made.dispatch("keydown", { key: "Escape" })],
  ["its summary", (made) => (made.tagged("summary")[0] as Page).click()],
];
const ENDS: [string, unknown, string][] = [
  ["done", { added: { note: "one" } }, "Done."],
  ["refused", refusal("unavailable", "This CYFR is out of reach."), "This CYFR is out of reach."],
];
for (const [way, close] of WAYS) {
  for (const [what, answer, says] of ENDS) {
    test(`a form closed by ${way} while it waits sends nothing more until that is ${what}, says so, and keeps what is filled in`, async () => {
      const note = later();
      const { kernel, made, typed, done, send } = noted(() => note.promise);
      send.click();
      close(made);
      await rest();
      made.open = true;
      assert.match(late(made), /isn’t answered yet/);
      typed.value = "Another note.";
      send.click();
      assert.deepEqual([kernel.asked("note.add").length, send.disabled, made.classed("filling")[0]?.inert], [1, true, false]);
      note.resolve(answer);
      await rest();
      assert.deepEqual([done, made.open, typed.value, said(made), send.disabled], [[], true, "Another note.", "", false]);
      assert.equal(late(made), `The last one you sent: ${says}`);
      // It is one attempt after the other: the next is sent, and what was said of the last goes.
      send.click();
      assert.deepEqual([kernel.asked("note.add").length, late(made)], [2, ""]);
    });
  }
}

test("an answer that comes between a form's closing and the browser's word of it finds the attempt over", async () => {
  const note = later();
  const { made, typed, done, send } = noted(() => note.promise);
  await rest();
  send.click();
  // Closed as a browser does it: at once, and told of later.
  made.removeAttribute("open");
  note.resolve({ added: { note: "one" } });
  await rest();
  made.dispatch("toggle");
  assert.deepEqual([done, typed.value, late(made)], [[], "One note.", "The last one you sent: Done."]);
});

test("a form closed and opened again before the browser says either has ended its attempt", async () => {
  const note = later();
  const { made, typed, done, send } = noted(() => note.promise);
  await rest();
  send.click();
  const summary = made.tagged("summary")[0] as Page;
  summary.click();
  summary.click();
  assert.equal(made.open, true);
  await rest();
  note.resolve({ added: { note: "one" } });
  await rest();
  assert.deepEqual([done, typed.value, late(made)], [[], "One note.", "The last one you sent: Done."]);
});

test("a form closed while it looks at what is there sends nothing", async () => {
  const looks = later();
  const { kernel, ground } = setup({ "source.write": { written: { revision: 5 } } });
  const made = new AppPage(ground, "Example").form("source.write", [{ name: "path" }], ({ path }, at = 0) => ({ entry: ENTRY, path, at }), undefined, "Write", undefined, { over: { there: () => looks.promise as never, looksFirst: true } }) as unknown as Page;
  made.open = true;
  (made.tagged("input")[0] as Page).value = "a.txt";
  made.classed("send")[0]?.click();
  (made.tagged("summary")[0] as Page).click();
  looks.resolve({ revision: 4 });
  await rest();
  assert.deepEqual([kernel.asked("source.write"), late(made), made.classed("send")[0]?.disabled], [[], "", false]);
});

// ── a member of the crew ─────────────────────────────────────

const member = (revision: number, text: string, title = "Ada") => ({ name: title.toLowerCase(), title, brain: { program: { name: "claude" } }, retired: false, revision, shipped: false, text, tools: ["file.read"] });
const whole = (revision: number, text: string, title = "Ada") => ({ name: title.toLowerCase(), title, revision, text, brain: { program: { name: "claude" } }, tools: ["file.read"], retired: false, offered: false, release: { revision: 1 } });
/** The role of the Aqua as the crew's list has it, which the first of the crew has. */
const ROLE = { text: "You are an Aqua.", tools: [], revision: 1, shipped: true, is: "ada" };

/** The crew's page, opened on Ada, of whom its home answers `after` from then on, and says that everyone is at revision 4. */
async function crewed(after: () => unknown) {
  let isOpen = false;
  const { kernel, ground } = setup({
    "crew.list": { crew: { aqua: ROLE, members: [member(3, "Before."), member(3, "Bo's.", "Bo")] } },
    "crew.inspect": ({ name }: Json) => {
      if (name !== "ada") return { crew: { crew: whole(3, "Bo's.", "Bo") } };
      return isOpen ? after() : { crew: { crew: whole(3, "Before.") } };
    },
    "crew.set": ({ seen }: Json) => (seen === 4 ? { set: { revision: 5 } } : { changed: { revision: 4 } }),
  });
  const app = new AppPage(ground, "Aqua");
  aqua(ground, app);
  const view = app.element as unknown as Page;
  await rest();
  const changes = async (name: string) => {
    view.classed("row").find((row) => row.tagged("strong")[0]?.textContent === name)?.button("Change").click();
    // What they use is looked at before their form stands.
    await rest();
    await rest();
    return form(view, `Change ${name}`);
  };
  const open = await changes("Ada");
  isOpen = true;
  (open.tagged("textarea")[0] as Page).value = "My draft.";
  open.button("Change Ada").click();
  await rest();
  await rest();
  return { kernel, view, open, changes };
}
const now = () => ({ crew: { crew: whole(4, "Elsewhere.") } });

test("a conflict whose details come after Cancel does not arm the form that is opened next", async () => {
  const fresh = later();
  const { open } = await crewed(() => fresh.promise);
  // That it was changed is said before anything more is known of it.
  assert.match(said(open), /changed elsewhere/);
  assert.equal(sends(open), "Change Ada");
  open.button("Cancel").click();
  open.open = true;
  fresh.resolve(now());
  await rest();
  assert.deepEqual([open.tagged("textarea")[0]?.value, sends(open), said(open)], ["My draft.", "Change Ada", ""]);
});

test("closing a form by its summary takes back that it may write over something", async () => {
  const { kernel, open } = await crewed(now);
  assert.equal(sends(open), "Save mine over it");
  const summary = open.tagged("summary")[0] as Page;
  summary.click();
  summary.click();
  assert.deepEqual([open.open, sends(open)], [true, "Change Ada"]);
  open.button("Change Ada").click();
  await rest();
  assert.deepEqual(kernel.asked("crew.set").map(({ seen }) => seen), [3, 3]);
});

test("a conflict is said though what is there now cannot be read, and nothing may be written over it unseen", async () => {
  let isAway = true;
  const { kernel, open } = await crewed(() => (isAway ? refusal("unavailable", "The crew can’t be read right now.") : now()));
  assert.match(said(open), /changed elsewhere.*couldn’t be read/);
  assert.deepEqual([open.tagged("textarea")[0]?.value, sends(open)], ["My draft.", "Change Ada"]);
  isAway = false;
  open.button("Change Ada").click();
  await rest();
  assert.deepEqual([kernel.asked("crew.set").map(({ seen }) => seen), sends(open), open.tagged("dd")[0]?.textContent], [[3, 3], "Save mine over it", "Elsewhere."]);
});

test("a form that another took the place of leaves the other as it is, and the page says how it ended", async () => {
  const set = later();
  const { view, open, changes, kernel } = await crewed(now);
  kernel.answers["crew.set"] = () => set.promise;
  open.button("Save mine over it").click();
  const other = await changes("Bo");
  (other.tagged("textarea")[0] as Page).value = "Bo's draft.";
  set.resolve({ set: { revision: 5 } });
  await rest();
  assert.equal(form(view, "Change Bo").tagged("textarea")[0]?.value, "Bo's draft.");
  assert.equal(view.classed("feedback")[0]?.textContent, "Change Ada: Done.");
});

test("what is there now, read too late for a form that another took the place of, arms neither", async () => {
  const fresh = later();
  const { view, open, changes } = await crewed(() => fresh.promise);
  const other = await changes("Bo");
  (other.tagged("textarea")[0] as Page).value = "Bo's draft.";
  fresh.resolve(now());
  await rest();
  assert.equal(sends(open), "Change Ada");
  assert.equal(form(view, "Change Bo").tagged("textarea")[0]?.value, "Bo's draft.");
});

test("someone new takes nobody's place: where their name was taken meanwhile the next is tried, and nobody is told", async () => {
  const taken = new Set(["ada"]);
  const { kernel, ground } = setup({
    "crew.list": { crew: { aqua: ROLE, members: [member(3, "Before.")] } },
    "program.list": { programs: { programs: [{ program: "claude-code", way: "brain", command: "cyfr-claude-code claude", revision: 3, folder: { kept: { megabytes: 5120 } }, environment: [], keys: [], sessions: [], ended: [] }] } },
    "program.status": ({ program }: Json) => ({ status: { program, revision: 3, installs: false, updates: true, is: "available", account: { is: "signed_in" } } }),
    "program.models": ({ program }: Json) => ({ models: { program, revision: 3, models: [{ model: "opus", name: "Opus" }], default: "opus" } }),
    // Whoever is added elsewhere is there once somebody asks for their name.
    "crew.inspect": ({ name }: Json) => (taken.has(name) ? now() : refusal("crew_member_not_found", "Nobody in your crew has that name.", "not_found")),
    "crew.set": ({ name }: Json) => (taken.has(name) ? { changed: { revision: 4 } } : (taken.add("bo"), name === "bo" ? { changed: { revision: 1 } } : { set: { revision: 1 } })),
  });
  const app = new AppPage(ground, "Aqua");
  aqua(ground, app);
  await rest();
  await rest();
  const add = form(app.element as unknown as Page, "Add a crew member");
  add.open = true;
  (add.tagged("input")[0] as Page).value = "Bo";
  add.button("Add a crew member").click();
  await rest();
  assert.equal(said(add), "");
  assert.deepEqual(kernel.asked("crew.set").map(({ name, title, seen }) => [name, title, seen]), [["bo", "Bo", 0], ["bo-2", "Bo", 0]]);
  assert.equal(add.open, false);
});

// ── the source of an entry ───────────────────────────────────

/** How much of a file one answer of the source's home holds. */
const PIECE = 20;

/** A source as its home holds it: every file of it at one revision, which every write makes another. */
async function sourced(files: Record<string, string | Buffer>, more: Json = {}) {
  const held = { revision: 4, files };
  const { kernel, ground } = setup({
    "entry.inspect": ({ entry: named, file, from = 0, after }: Json) => {
      const whole = held.files[file];
      if (file !== undefined && whole === undefined) return refusal("file_not_found", "There is no such file.", "not_found");
      if (whole !== undefined) {
        const [piece, next] = [whole.slice(from, from + PIECE), from + PIECE < whole.length ? { next: from + PIECE } : {}];
        return { file: { content: typeof piece === "string" ? { text: piece } : { base64: piece.toString("base64") }, path: file, revision: held.revision, ...next } };
      }
      // It names the entry, and not the version it was asked for by.
      const { entry: of } = reads("entry.inspect", { entry: named.split(":").slice(0, 2).join(":") }) as Json;
      const later = Object.keys(held.files).filter((path) => after === undefined || path > after);
      return { entry: { ...of, source: { revision: held.revision, more: later.length > 1, files: later.slice(0, 1).map((path) => ({ path, bytes: held.files[path]?.length })) } } };
    },
    "source.write": ({ at, path, content, remove }: Json) => {
      if (at !== held.revision) return { changed: { revision: held.revision } };
      if (remove) delete held.files[path];
      else held.files[path] = content.text;
      return { written: { revision: ++held.revision } };
    },
    ...more,
  });
  /** The entry's page, come to by `named`: the entry itself, or a version of it. */
  const opens = async (named = ENTRY) => {
    const view = entry(ground, named).element as unknown as Page;
    await rest();
    return view;
  };
  const view = await opens();
  const makes = async (path: string, text: string) => {
    const open = form(view, "New file");
    open.open = true;
    [(open.tagged("input")[0] as Page).value, (open.tagged("textarea")[0] as Page).value] = [path, text];
    open.classed("send")[0]?.click();
    await rest();
    return open;
  };
  const elsewhere = (path: string, text: string) => void ((held.files[path] = text), held.revision++);
  return { kernel, ground, held, view, opens, makes, elsewhere };
}

test("a new file of a source whose name was taken meanwhile is written over it only once what is there was shown", async () => {
  const { held, makes, elsewhere, kernel } = await sourced({ "a.txt": "a" });
  elsewhere("src/notes.txt", "Another client's.");
  const open = await makes("src/notes.txt", "My draft.");
  assert.deepEqual([held.files["src/notes.txt"], open.tagged("textarea")[0]?.value, kernel.asked("source.write").length], ["Another client's.", "My draft.", 0]);
  assert.match(said(open), /This source already has src\/notes\.txt/);
  assert.equal(open.tagged("pre")[0]?.textContent, "Another client's.");

  // It was changed once more since it was shown: that is shown too.
  elsewhere("src/notes.txt", "Theirs again.");
  open.button("Write it anyway").click();
  await rest();
  assert.deepEqual([held.files["src/notes.txt"], open.tagged("pre")[0]?.textContent], ["Theirs again.", "Theirs again."]);
  open.button("Write it anyway").click();
  await rest();
  assert.equal(held.files["src/notes.txt"], "My draft.");
});

test("a text that comes in pieces is shown whole before it is written over, and all of one revision", async () => {
  const long = "0123456789".repeat(7);
  const { held, makes, kernel } = await sourced({ "a.txt": long });
  const reads = kernel.answers["entry.inspect"] as (args: Json) => unknown;
  // Somebody writes it between its second piece and its third: it is read again from its beginning.
  let isWritten = false;
  kernel.answers["entry.inspect"] = (args: Json) => {
    if (args.from === 2 * PIECE && !isWritten) {
      isWritten = true;
      held.files["a.txt"] = long.toUpperCase().replace("0", "X");
      held.revision++;
    }
    return reads(args);
  };
  const open = await makes("a.txt", "mine");
  assert.equal(open.tagged("pre")[0]?.textContent, long.replace("0", "X"));
  open.button("Write it anyway").click();
  await rest();
  assert.deepEqual([held.files["a.txt"], kernel.asked("source.write").at(-1)?.at], ["mine", 5]);
});

test("what cannot be shown of a source does not look as if it had been, and is not written over from there", async () => {
  const picture = Buffer.from([0x89, 0x50, 0xff, 0xfe]);
  const { held, makes, kernel } = await sourced({ "a.png": picture });
  const open = await makes("a.png", "mine");
  assert.match(said(open), /This source already has a\.png, 4 bytes/);
  assert.match(open.textContent, /It isn’t text, so it can’t be overwritten from here/);
  assert.deepEqual([sends(open), open.tagged("pre")], ["New file", []]);
  open.button("New file").click();
  await rest();
  assert.deepEqual([held.files["a.png"], kernel.asked("source.write")], [picture, []]);
});

test("what may be written over is the file that was shown, and none that is named after it", async () => {
  const { held, makes } = await sourced({ "a.txt": "a", "b.txt": "b" });
  const open = await makes("a.txt", "mine");
  assert.equal(sends(open), "Write it anyway");
  const path = open.tagged("input")[0] as Page;
  path.value = "b.txt";
  path.dispatch("input");
  assert.deepEqual([sends(open), said(open), open.tagged("pre")], ["New file", "", []]);
  open.button("New file").click();
  await rest();
  assert.deepEqual([held.files, open.tagged("pre")[0]?.textContent], [{ "a.txt": "a", "b.txt": "b" }, "b"]);
});

test("a change of another file stands in the way of no new one", async () => {
  const { held, makes, elsewhere } = await sourced({ "a.txt": "a" });
  elsewhere("a.txt", "changed");
  const open = await makes("new.txt", "mine");
  assert.deepEqual([held.files, open.open], [{ "a.txt": "changed", "new.txt": "mine" }, false]);
});

test("a draft and what stands in its way outlast the rows around them being read again", async () => {
  const { view, makes } = await sourced({ "a.txt": "a", "b.txt": "b" }, { "entry.activate": ({ entry }: Json) => ({ activated: { entry, revision: 1 } }) });
  await makes("a.txt", "My draft.");
  const stands = () => [form(view, "New file").open, form(view, "New file").tagged("textarea")[0]?.value, said(form(view, "New file")).slice(0, 16)];
  const rows = () => view.classed("part").find((made) => made.tagged("h2")[0]?.textContent === "Source")?.classed("row").length;
  assert.equal(rows(), 1);
  view.button("More").click();
  await rest();
  assert.deepEqual([rows(), stands()], [2, [true, "My draft.", "This source alre"]]);
  view.button("Use 0.6.0").click();
  await rest();
  assert.deepEqual([rows(), stands()], [1, [true, "My draft.", "This source alre"]]);
});

test("what was typed of a source and not saved is let go of on a computer that is let in no more", async () => {
  const { ground } = await sourced({ "a.txt": "a" });
  const comes = async () => {
    const view = entry(ground, ENTRY);
    await rest();
    return { view, made: view.element as unknown as Page };
  };
  const first = await comes();
  first.made.button("Edit").click();
  await rest();
  (form(first.made, "Edit a.txt").tagged("textarea")[0] as Page).value = "mine";
  first.view.end?.();
  forgetsSource(ground.kernel);
  const { view, made } = await comes();
  assert.equal(form(made, "Edit a.txt"), undefined);
  assert.doesNotMatch(made.textContent, /You typed this before/);
  view.end?.();
});

test("what was typed of a source and not saved stands there again as its person comes back, and says so", async () => {
  const { ground, held, opens, elsewhere } = await sourced({ "a.txt": "a\r\nb" });
  const comes = async (named = ENTRY) => {
    const view = entry(ground, named);
    await rest();
    return { view, made: view.element as unknown as Page };
  };
  const NOTE = "You typed this before. It isn’t saved.";
  const first = await comes();
  first.made.button("Edit").click();
  await rest();
  (form(first.made, "Edit a.txt").tagged("textarea")[0] as Page).value = "a\nmine";
  const fresh = form(first.made, "New file");
  fresh.open = true;
  [(fresh.tagged("input")[0] as Page).value, (fresh.tagged("textarea")[0] as Page).value] = ["new.txt", "new"];
  for (const typed of [form(first.made, "Edit a.txt").tagged("textarea")[0], fresh.tagged("input")[0]]) (typed as Page).dispatch("input");
  // Both stand filled in, so nothing takes their place on the page. Neither goes with the page, so whoever leaves is asked nothing of them: only of a form that keeps nothing.
  const [within, copy] = [first.made as unknown as Element, form(first.made, "Make your own copy")];
  assert.deepEqual([unleft(within), goesWith(within)], ["Edit a.txt is filled in and not sent. Send it or press Cancel first.", undefined]);
  (copy.tagged("input")[0] as Page).dispatch("input");
  assert.equal(goesWith(within), "Make your own copy");
  copy.button("Cancel").click();
  // Folded by their headings they hold what was typed all the same: no other file takes the editor's place, which is said, and both are kept as the page is left.
  form(first.made, "Edit a.txt").open = false;
  first.made.button("Edit").click();
  await rest();
  assert.deepEqual([form(first.made, "Edit a.txt").tagged("textarea")[0]?.value, first.made.textContent.includes("What you typed in “a.txt” isn’t saved. Save it or cancel it first.")], ["a\nmine", true]);
  form(first.made, "Edit a.txt").open = fresh.open = false;
  first.view.end?.();
  // The page is left before it was read, which loses nothing either.
  entry(ground, ENTRY).end?.();

  // It is the entry's, by whichever version its page is come to, and no other's.
  const other = await comes("t:local.other");
  assert.equal(form(other.made, "Edit a.txt"), undefined);
  other.view.end?.();
  const { view, made } = await comes(`${ENTRY}:0.5.0`);
  const [edit, add] = [form(made, "Edit a.txt"), form(made, "New file")];
  assert.deepEqual([edit.open, edit.tagged("textarea")[0]?.value, edit.textContent.includes(NOTE)], [true, "a\nmine", true]);
  assert.deepEqual([add.open, add.tagged("input")[0]?.value, add.tagged("textarea")[0]?.value, add.textContent.includes(NOTE)], [true, "new.txt", "new", true]);
  // It is in no build before it is saved.
  form(made, "Build this").open = true;
  form(made, "Build this").button("Build this").click();
  await rest();
  assert.match(form(made, "Build this").textContent, /What you typed in “a\.txt” isn’t saved/);
  // It is saved over what it was opened as, with the ends of lines the file has.
  edit.button("Save").click();
  await rest();
  assert.deepEqual([held.files["a.txt"], form(made, "Edit a.txt")], ["a\r\nmine", undefined]);
  // A name alone is as much typed.
  (add.tagged("textarea")[0] as Page).value = "";
  view.end?.();
  const named = await comes();
  assert.deepEqual([form(named.made, "New file").open, form(named.made, "New file").tagged("input")[0]?.value], [true, "new.txt"]);
  // What was cancelled is given up.
  form(named.made, "New file").button("Cancel").click();
  await rest();
  assert.equal(form(named.made, "New file").textContent.includes(NOTE), false);
  named.view.end?.();
  const last = await opens();
  assert.deepEqual([form(last, "Edit a.txt"), form(last, "New file").open, last.textContent.includes(NOTE)], [undefined, false, false]);

  // What was changed elsewhere meanwhile is shown before it is written over.
  const again = await comes();
  again.made.button("Edit").click();
  await rest();
  (form(again.made, "Edit a.txt").tagged("textarea")[0] as Page).value = "mine once more";
  again.view.end?.();
  elsewhere("a.txt", "theirs");
  const back = form((await comes()).made, "Edit a.txt");
  back.button("Save").click();
  await rest();
  assert.deepEqual([held.files["a.txt"], back.tagged("pre")[0]?.textContent, back.tagged("textarea")[0]?.value], ["theirs", "theirs", "mine once more"]);
});

test("a file that is edited is saved once, though its editor is closed and opened again meanwhile", async () => {
  const write = later();
  const { kernel, view } = await sourced({ "a.txt": "a" }, { "source.write": () => write.promise });
  const edits = async () => {
    view.button("Edit").click();
    await rest();
    return form(view, "Edit a.txt");
  };
  const first = await edits();
  (first.tagged("textarea")[0] as Page).value = "mine";
  first.button("Save").click();
  first.button("Save").click();
  first.button("Cancel").click();
  const next = await edits();
  next.button("Save").click();
  assert.deepEqual([next === first, kernel.asked("source.write").length, next.classed("send")[0]?.disabled, next.open], [false, 1, true, true]);
  assert.match(late(next), /isn’t answered yet/);
  write.resolve({ written: { revision: 5 } });
  await rest();
  assert.deepEqual([late(next), next.classed("send")[0]?.disabled, next.tagged("textarea")[0]?.value], ["The last one you sent: Done.", false, "a"]);
});

test("a file has one write under way, by whichever way its entry was come to and from whichever form", async () => {
  const writes: { resolve(answer: unknown): void }[] = [];
  const { kernel, opens } = await sourced({ "a.txt": "a", "b.txt": "b" }, {
    "source.write": () => {
      const write = later();
      writes.push(write);
      return write.promise;
    },
  });
  const edits = async (view: Page) => {
    view.button("Edit").click();
    await rest();
    return form(view, "Edit a.txt");
  };
  const forked = await opens(`${ENTRY}:0.5.0`);
  (await edits(forked)).button("Save").click();
  assert.equal(kernel.asked("source.write")[0]?.entry, ENTRY);

  forked.remove();
  const installed = await opens();
  const again = await edits(installed);
  assert.deepEqual([again.classed("send")[0]?.disabled, late(again)], [true, "The last one you sent isn’t answered yet. Send again once it is."]);
  // A new file of that name is the same file: it is asked as the name is typed, and once more as it is sent.
  const fresh = form(installed, "New file");
  fresh.open = true;
  const [path, content] = [fresh.tagged("input")[0], fresh.tagged("textarea")[0]] as [Page, Page];
  [path.value, content.value] = ["b.txt", "mine"];
  path.dispatch("input");
  assert.equal(fresh.classed("send")[0]?.disabled, false);
  path.value = "a.txt";
  fresh.classed("send")[0]?.click();
  await rest();
  fresh.classed("send")[0]?.click();
  await rest();
  path.dispatch("input");
  assert.deepEqual([kernel.asked("source.write").length, fresh.classed("send")[0]?.disabled], [1, true]);

  writes[0]?.resolve({ written: { revision: 5 } });
  await rest();
  for (const made of [again, fresh]) assert.deepEqual([made.classed("send")[0]?.disabled, late(made)], [false, "The last one you sent: Done."]);

  // Where the form it was sent from is still there and shows how it went, the other only stops waiting.
  again.button("Save").click();
  path.dispatch("input");
  assert.deepEqual([fresh.classed("send")[0]?.disabled, late(fresh)], [true, "The last one you sent isn’t answered yet. Send again once it is."]);
  writes[1]?.resolve({ written: { revision: 6 } });
  await rest();
  assert.deepEqual([fresh.classed("send")[0]?.disabled, late(fresh)], [false, ""]);
});

test("a source file that begins with a byte order mark has it still once it was saved", async () => {
  const text = "\uFEFF<b>é</b>";
  const { held, view } = await sourced({ "a.html": text });
  view.button("Edit").click();
  await rest();
  form(view, "Edit a.html").button("Save").click();
  await rest();
  assert.equal(held.files["a.html"], text);
});

test("a file that is edited keeps the end of each line outside the edit, and what is typed ends as the line it stands for, or the one before it", async () => {
  const cases: [text: string, typed: (held: string) => string, saved: string][] = [
    ["one\r\ntwo\r\nthree\r\n", (held) => held.replace("two", "2\nand a half"), "one\r\n2\r\nand a half\r\nthree\r\n"],
    ["one\r\ntwo\r\nthree\r\n", (held) => `zero\n${held}four\n`, "zero\r\none\r\ntwo\r\nthree\r\nfour\r\n"],
    ["one\r\ntwo\r\n", (held) => held.replace("two\n", ""), "one\r\n"],
    // Lines that end in several ways stay so.
    ["one\r\ntwo\nthree\rfour", (held) => held.replace("two", "2"), "one\r\n2\nthree\rfour"],
    ["one\ntwo\r\nthree", (held) => held.replace("three", "3\n4"), "one\ntwo\r\n3\r\n4"],
    ["one\r\ntwo\nthree\r\nfour", (held) => held.replace("one", "1").replace("three", "3"), "1\r\ntwo\n3\r\nfour"],
    // Two ends that would read as one lose no line.
    ["one\rtwo\nthree", (held) => held.replace("two", ""), "one\r\r\nthree"],
    ["one\ntwo", (held) => `${held}\r\nthree`, "one\ntwo\nthree"],
  ];
  for (const [text, typed, saved] of cases) {
    const { held, view } = await sourced({ "a.txt": text });
    view.button("Edit").click();
    await rest();
    const open = form(view, "Edit a.txt");
    const area = open.tagged("textarea")[0] as Page;
    area.value = typed(area.value);
    open.button("Save").click();
    await rest();
    assert.equal(held.files["a.txt"], saved, JSON.stringify(text));
  }
});

test("a file that was removed elsewhere while it is edited is said to be, and is written again only as its person says so", async () => {
  const { held, elsewhere, kernel, view } = await sourced({ "a.txt": "a" });
  view.button("Edit").click();
  await rest();
  const open = form(view, "Edit a.txt");
  (open.tagged("textarea")[0] as Page).value = "mine";
  delete held.files["a.txt"];
  held.revision++;
  open.button("Save").click();
  await rest();
  assert.deepEqual([said(open), sends(open), open.tagged("textarea")[0]?.value], ["“a.txt” was removed elsewhere since you opened it. Nothing was saved, and what you wrote is still here.", "Write it again", "mine"]);
  // Another is there by then: it is shown, and not written over unseen.
  elsewhere("a.txt", "theirs");
  open.button("Write it again").click();
  await rest();
  assert.deepEqual([held.files["a.txt"], open.tagged("pre")[0]?.textContent], ["theirs", "theirs"]);
  delete held.files["a.txt"];
  held.revision++;
  open.button("Write it anyway").click();
  await rest();
  open.button("Write it again").click();
  await rest();
  assert.deepEqual([held.files["a.txt"], kernel.asked("source.write").at(-1)?.at, open.isConnected], ["mine", 7, false]);
});

test("a file whose whole entry was removed elsewhere while it is edited keeps its draft, and is written again only as its person says so", async () => {
  const { held, kernel, view } = await sourced({ "a.txt": "a" });
  view.button("Edit").click();
  await rest();
  const open = form(view, "Edit a.txt");
  (open.tagged("textarea")[0] as Page).value = "mine";
  const reads = kernel.answers["entry.inspect"] as (args: Json) => unknown;
  kernel.answers["entry.inspect"] = (args: Json) => (held.revision === 0 ? refusal("entry_not_found", "There is no such entry here.", "not_found") : reads(args));
  const goes = () => Object.assign(held, { revision: 0, files: {} });
  goes();
  open.button("Save").click();
  await rest();
  assert.deepEqual([said(open), sends(open), open.tagged("textarea")[0]?.value], [`The whole source of ${ENTRY} was removed elsewhere since you opened it. Nothing was saved, and what you wrote is still here.`, "Write it again", "mine"]);
  // It was begun anew elsewhere since, with another file of the name: that is shown, and not written over unseen.
  Object.assign(held, { revision: 1, files: { "a.txt": "theirs" } });
  open.button("Write it again").click();
  await rest();
  assert.deepEqual([held.files["a.txt"], open.tagged("pre")[0]?.textContent], ["theirs", "theirs"]);
  goes();
  open.button("Write it anyway").click();
  await rest();
  open.button("Write it again").click();
  await rest();
  assert.deepEqual([held.files, kernel.asked("source.write").at(-1)?.at, open.isConnected], [{ "a.txt": "mine" }, 0, false]);
});

test("how a file of one's own was written is said of that file, and not of another name", async () => {
  const written = later();
  const { ground } = setup({ "file.list": { files: { files: [] } }, "file.write": () => written.promise });
  const view = files(ground).element as unknown as Page;
  await rest();
  const open = form(view, "New text file");
  const [path, content] = [open.tagged("input")[0], open.tagged("textarea")[0]] as [Page, Page];
  open.open = true;
  [path.value, content.value] = ["first.txt", "One"];
  open.button("New text file").click();
  open.button("Cancel").click();
  open.open = true;
  written.resolve({ written: { revision: 4, size: 3 } });
  await rest();
  assert.equal(late(open), "The last one you sent: Done.");
  path.value = "second.txt";
  path.dispatch("input");
  assert.equal(late(open), "");
});

test("what is kept of what ended unread is how, and of the last ones alone", async () => {
  const { ground } = setup({ "crew.set": ({ name }: Json) => ({ set: { revision: name.length } }) });
  const makes = (name: string) => new AppPage(ground, "Example").form("crew.set", [{ name: "text" }], ({ text }) => ({ name, seen: 0, text }), undefined, "Set", undefined, { of: () => name, ended: () => `${name} is set.` }) as unknown as Page;
  for (let nth = 0; nth < 60; nth++) {
    const made = makes(`n${nth}`);
    made.open = true;
    (made.tagged("input")[0] as Page).value = "x";
    made.classed("send")[0]?.click();
    made.button("Cancel").click();
    await rest();
  }
  const known = Array.from({ length: 60 }, (_, nth) => late(makes(`n${nth}`)) !== "");
  assert.deepEqual(known, Array.from({ length: 60 }, (_, nth) => nth >= 10));
});

test("a file is edited as it stood at one revision, and only the last that was asked for", async () => {
  const long = "0123456789".repeat(7);
  const { held, view, kernel } = await sourced({ "a.txt": long });
  const reads = kernel.answers["entry.inspect"] as (args: Json) => unknown;
  let changes = 1;
  kernel.answers["entry.inspect"] = (args: Json) => {
    if (args.from === 2 * PIECE && changes > 0) {
      changes--;
      held.files["a.txt"] = `${held.revision}${long.slice(1)}`;
      held.revision++;
    }
    return reads(args);
  };
  view.button("Edit").click();
  await rest();
  const editor = form(view, "Edit a.txt");
  assert.equal(editor.tagged("textarea")[0]?.value, held.files["a.txt"]);
  editor.button("Save").click();
  await rest();
  assert.equal(kernel.asked("source.write").at(-1)?.at, 5);

  // One that is written again and again is not offered to be saved over in parts.
  changes = 9;
  view.button("Edit").click();
  await rest();
  assert.equal(form(view, "Edit a.txt"), undefined);
  assert.match(said(view), /changed while it was read/);
});

for (const [what, answer] of [
  ["the pieces that are left", { file: { path: "a.txt", revision: 4, content: { text: "one" }, next: 3 } }],
  ["a refusal", refusal("file_not_found", "There is no such file.", "not_found")],
] as [string, unknown][]) {
  test(`of a file that is asked for no more, ${what} is neither fetched nor said over the next one`, async () => {
    const old = later();
    const { kernel, view } = await sourced({ "a.txt": "a", "b.txt": "b" });
    const reads = kernel.answers["entry.inspect"] as (args: Json) => unknown;
    kernel.answers["entry.inspect"] = (args: Json) => (args.file === "a.txt" ? old.promise : reads(args));
    view.button("More").click();
    await rest();
    const edits = (path: string) => view.classed("row").find((row) => row.tagged("strong")[0]?.textContent === path)?.button("Edit").click();
    edits("a.txt");
    edits("b.txt");
    await rest();
    old.resolve(answer);
    await rest();
    assert.deepEqual([form(view, "Edit b.txt").tagged("textarea")[0]?.value, form(view, "Edit a.txt"), said(view)], ["b", undefined, ""]);
    assert.equal(kernel.asked("entry.inspect").filter(({ file }) => file === "a.txt").length, 1);
  });
}

test("a file that became shorter between two pieces of it is read again from its beginning", async () => {
  const { kernel, held, view } = await sourced({ "a.txt": "0123456789".repeat(5) });
  const reads = kernel.answers["entry.inspect"] as (args: Json) => unknown;
  kernel.answers["entry.inspect"] = (args: Json) => {
    if (args.from !== PIECE) return reads(args);
    held.files["a.txt"] = "short";
    held.revision++;
    return refusal("piece_invalid", "Nothing is read from there.", "invalid_argument");
  };
  view.button("Edit").click();
  await rest();
  assert.equal(form(view, "Edit a.txt").tagged("textarea")[0]?.value, "short");
});

test("a file that was changed elsewhere while it was edited is shown before it is saved over", async () => {
  const { held, view, elsewhere } = await sourced({ "a.txt": "a" });
  view.button("Edit").click();
  await rest();
  const editor = form(view, "Edit a.txt");
  (editor.tagged("textarea")[0] as Page).value = "";
  elsewhere("a.txt", "theirs");
  editor.button("Save").click();
  await rest();
  assert.deepEqual([held.files["a.txt"], editor.tagged("pre")[0]?.textContent], ["theirs", "theirs"]);
  assert.match(editor.textContent, /“a\.txt” was changed elsewhere since you opened it\./);
  editor.button("Write it anyway").click();
  await rest();
  // A file may be saved with nothing in it, and its editor goes once it is.
  assert.deepEqual([held.files["a.txt"], form(view, "Edit a.txt")], ["", undefined]);
});

test("a build that was asked for before its form was closed is said to stand as it does", async () => {
  for (const [build, says] of [[{ state: "queued" }, "The build is waiting for its turn."], [{ state: "refused", reason: "failed" }, BUILT_NOTHING.failed], [{ state: "built" }, "It is built."]] as [Json, string][]) {
    const built = later();
    const { view } = await sourced({ "a.txt": "a" }, { "build.compile": () => built.promise });
    const open = form(view, "Build this");
    open.open = true;
    open.classed("send")[0]?.click();
    await rest();
    open.button("Cancel").click();
    built.resolve({ build: { build: "b1", entry: ENTRY, ...build } });
    await rest();
    assert.equal(late(open), `The last one you sent: ${says}`);
  }
});

// ── what is sent belongs to what it is for ───────────────────

test("a tool that is being called is not called again by whoever comes back to it, and is said to have failed where it did", async () => {
  const returned = later();
  const { kernel, ground } = setup({
    "toolserver.list": ({ server, tool }: Json) => (tool ? { tool: { tool, declared: fixtureDigest(1), input_schema: {} } } : server ? { tools: { state: "connected", count: 2, tools: [{ tool: "pay" }, { tool: "look" }] } } : { servers: { servers: [{ server: "bank", reached: { program: "bank" }, state: "connected", tools: 2, revision: 1 }] } }),
    "toolserver.call": () => returned.promise,
  });
  let view: Page;
  const comes = async (nth: number) => {
    const app = new AppPage(ground, "Tool servers");
    servers(ground, app);
    view = app.element as unknown as Page;
    await rest();
    view.button("Its tools").click();
    await rest();
    view.tagged("button").filter((button) => button.textContent === "Try it")[nth]?.click();
    await rest();
    return form(view, "Use this tool");
  };
  const first = await comes(0);
  first.classed("send")[0]?.click();
  // To its other tools and back, and to another page and back.
  view!.button("All its tools").click();
  await rest();
  view!.button("Try it").click();
  await rest();
  const again = form(view!, "Use this tool");
  const other = await comes(1);
  const last = await comes(0);
  for (const made of [again, last]) {
    made.classed("send")[0]?.click();
    assert.match(late(made), /isn’t answered yet/);
  }
  assert.deepEqual([kernel.asked("toolserver.call").map(({ tool }) => tool), other.classed("send")[0]?.disabled], [["pay"], false]);

  returned.resolve({ returned: { content: "no funds", cut: false, failed: true } });
  await rest();
  assert.deepEqual([late(last), last.classed("send")[0]?.disabled], ["The last one you sent: The tool was called, and it failed.", false]);
  // It was read: whoever comes again finds a form that says nothing of it.
  assert.equal(late(await comes(0)), "");
});

test("how something ended is there for whoever comes back only once it has", async () => {
  const note = later();
  const { made, send, kernel, ground } = noted(() => note.promise);
  await rest();
  send.click();
  made.button("Cancel").click();
  note.resolve({ added: { note: "one" } });
  await rest();
  const next = new AppPage(ground, "Example").form("note.add", [{ name: "body", kind: "long" }], ({ body }) => ({ body })) as unknown as Page;
  assert.equal(late(next), "The last one you sent: Done.");
  next.open = true;
  await rest();
  assert.equal(late(next), "The last one you sent: Done.");
  next.button("Cancel").click();
  assert.deepEqual([late(next), kernel.asked("note.add").length], ["", 1]);
});
