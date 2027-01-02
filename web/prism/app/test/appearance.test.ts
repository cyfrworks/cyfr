// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// How one person's Prism looks: shown the moment it is chosen, kept in a
// small file of theirs, and never lost to what the file says meanwhile.

import assert from "node:assert/strict";
import { test } from "node:test";

import { APPEARANCE_PATH, Appearance } from "../src/appearance.ts";
import { later } from "./canvas.ts";
import { FakeKernel, refusal } from "./home.ts";
import { type Page, page, settle } from "./page.ts";

type Json = Record<string, any>;

/** A home that keeps the one file, with revisions as a home counts them. */
function kept(first?: string) {
  page();
  const file = { text: first, revision: first === undefined ? 0 : 3 };
  const kernel = new FakeKernel({
    "file.list": ({ folder, after }: Json) => ({ files: { files: ["notes.md", "prism-appearance.json", "zebra.txt"].filter((name) => `${folder}${name}` !== APPEARANCE_PATH || file.text !== undefined).filter((name) => name > after).map((name) => ({ file: { name, revision: 3, size: 2, written_at: 1 } })) } }),
    "file.read": ({ path }: Json) => {
      assert.equal(path, APPEARANCE_PATH);
      return file.text === undefined ? refusal("file_not_found", "There is no such file.", "not_found") : { piece: { content: { text: file.text }, revision: file.revision, size: Buffer.byteLength(file.text) } };
    },
    "file.write": ({ path, content, seen }: Json) => {
      assert.equal(path, APPEARANCE_PATH);
      if (seen !== undefined && seen !== file.revision) return { changed: { revision: file.revision, size: 1 } };
      [file.text, file.revision] = [content.text, file.revision + 1];
      return { written: { revision: file.revision, size: content.text.length } };
    },
  });
  const appearance = new Appearance(kernel.as);
  const root = document.documentElement as unknown as Page;
  return { appearance, kernel, file, theme: () => root.getAttribute("data-theme"), said: () => JSON.parse(file.text ?? "null") };
}
const turns = async () => {
  for (let turn = 0; turn < 6; turn++) await settle();
};

test("a home nothing was chosen in shows CYFR Classic on the board, and says nothing of it", async () => {
  const { appearance, kernel, theme } = kept();
  assert.deepEqual(kernel.calls, [], "nothing is asked of a home that isn’t there yet");
  appearance.reach(true);
  await turns();
  assert.deepEqual([appearance.get(), theme(), appearance.kept], [{ theme: "system", lens: "studio" }, null, "current"]);
  // Nothing is asked for that is not there: a home records that as a refusal of its person's.
  assert.deepEqual([kernel.asked("file.read"), kernel.asked("file.write")], [[], []]);
});

test("the file is found behind a page of names that come before its own, and is not looked for past where it would be", async () => {
  const { appearance, kernel, file } = kept(JSON.stringify({ version: 1, theme: "dark", lens: "voxel" }));
  const [name, before] = ["prism-appearance.json", ["prism-appearance.jso-1", "prism-appearance.jso-2"]];
  kernel.answers["file.list"] = ({ after }: Json) => {
    const [first, ...more] = [...before, ...(file.text === undefined ? [] : [name]), "zebra.txt"].filter((one) => one > after);
    return { files: { files: [{ file: { name: first, revision: 3, size: 2, written_at: 1 } }], ...(more.length > 0 && { next: first }) } };
  };
  appearance.reach(true);
  await turns();
  assert.deepEqual([appearance.get(), appearance.kept], [{ theme: "dark", lens: "voxel" }, "current"]);
  assert.deepEqual(kernel.asked("file.list").map(({ after }) => after), ["prism-appearance.jso", ...before]);
  // Where it is not there the look for it ends at the first name past its own.
  file.text = undefined;
  appearance.again();
  await turns();
  assert.deepEqual([appearance.get(), kernel.asked("file.list").length, kernel.asked("file.read").length], [{ theme: "system", lens: "studio" }, 6, 1]);
});

test("what was kept is shown once the home is live, and a choice is shown at once and written over the revision that was read", async () => {
  const { appearance, kernel, theme, said } = kept(JSON.stringify({ version: 1, theme: "grand-line", lens: "voxel" }));
  const heard: string[] = [];
  const stop = appearance.subscribe(({ theme, lens }) => void heard.push(`${theme} ${lens} ${appearance.kept}`));
  appearance.reach(true);
  await turns();
  assert.deepEqual([theme(), appearance.get().lens], ["grand-line", "voxel"]);
  appearance.setTheme("citadel");
  assert.equal(theme(), "citadel", "before the home answered");
  await turns();
  assert.deepEqual(said(), { version: 1, theme: "citadel", lens: "voxel" });
  assert.deepEqual(kernel.asked("file.write").map(({ seen }) => seen), [3]);
  assert.equal(appearance.kept, "saved");
  assert.ok(heard.includes("citadel voxel saving") && heard.at(-1) === "citadel voxel saved");
  stop();
  appearance.setTheme("system");
  await turns();
  assert.deepEqual([theme(), said().theme, heard.at(-1)], [null, "system", "citadel voxel saved"]);
  assert.deepEqual(kernel.asked("file.write").map(({ seen }) => seen), [3, 4]);
});

test("the first choice in a new home is written as a new file, and no other's file is overwritten by it", async () => {
  const { appearance, kernel, file, said } = kept();
  appearance.reach(true);
  await turns();
  // Another device of theirs chose a lens since this one looked.
  [file.text, file.revision] = [JSON.stringify({ version: 1, theme: "dark", lens: "citadel" }), 1];
  appearance.setTheme("hidden-leaf");
  await turns();
  assert.deepEqual(kernel.asked("file.write").map(({ seen }) => seen), [0, 1]);
  assert.deepEqual([said(), appearance.get(), appearance.kept], [{ version: 1, theme: "hidden-leaf", lens: "citadel" }, { theme: "hidden-leaf", lens: "citadel" }, "saved"]);
});

test("a file that is another each time it is written is written over twice at the most, and the choice still shows", async () => {
  const { appearance, kernel, theme } = kept("{}");
  kernel.answers["file.write"] = { changed: { revision: 9, size: 1 } };
  appearance.reach(true);
  await turns();
  appearance.setTheme("light");
  await turns();
  assert.deepEqual([kernel.asked("file.write").length, theme(), appearance.kept], [2, "light", "unsaved_error"]);
});

test("a file that begins with a mark of its encoding says what it says without one", async () => {
  const { appearance, said, theme } = kept(`\ufeff${JSON.stringify({ version: 1, theme: "dark", lens: "voxel" })}`);
  appearance.reach(true);
  await turns();
  assert.equal(theme(), "dark");
  // Nor is what else it says lost with the next choice.
  appearance.setTheme("light");
  await turns();
  assert.deepEqual(said(), { version: 1, theme: "light", lens: "voxel" });
});

test("a choice made while the file is being read, or another being written, is the one that stands", async () => {
  const { appearance, kernel, said, theme } = kept(JSON.stringify({ version: 1, theme: "dark", lens: "voxel" }));
  const [reads, writes] = [kernel.answers["file.read"] as (args: Json) => unknown, kernel.answers["file.write"] as (args: Json) => unknown];
  const read = later<void>();
  kernel.answers["file.read"] = async (args: Json) => (await read.promise, reads(args));
  appearance.reach(true);
  appearance.setTheme("grand-line");
  read.resolve();
  await turns();
  assert.deepEqual([theme(), said()], ["grand-line", { version: 1, theme: "grand-line", lens: "voxel" }]);

  const written = later<void>();
  kernel.answers["file.write"] = async (args: Json) => (await written.promise, writes(args));
  appearance.setTheme("light");
  await turns();
  appearance.setLens("citadel");
  appearance.setTheme("hidden-leaf");
  written.resolve();
  await turns();
  assert.deepEqual([said(), appearance.kept], [{ version: 1, theme: "hidden-leaf", lens: "citadel" }, "saved"]);
});

test("a choice that was written is the file's from then on: what another device chose since stands, under the one choice still to be written", async () => {
  const { appearance, kernel, file, said, theme } = kept("{}");
  const writes = kernel.answers["file.write"] as (args: Json) => unknown;
  appearance.reach(true);
  await turns();
  const acknowledged = later<void>();
  let count = 0;
  kernel.answers["file.write"] = async (args: Json) => {
    const answer = writes(args);
    if (++count === 1) {
      await acknowledged.promise;
      // Between the answer and the next write, another device of theirs chose a theme.
      [file.text, file.revision] = [JSON.stringify({ version: 1, theme: "grand-line", lens: "studio" }), file.revision + 1];
    }
    return answer;
  };
  appearance.setTheme("dark");
  await turns();
  appearance.setLens("voxel");
  acknowledged.resolve();
  await turns();
  assert.deepEqual([said(), appearance.get(), theme(), appearance.kept], [{ version: 1, theme: "grand-line", lens: "voxel" }, { theme: "grand-line", lens: "voxel" }, "grand-line", "saved"]);
  // Of one thing chosen twice, the later is still to be written, though the earlier was acknowledged.
  const again = later<void>();
  kernel.answers["file.write"] = async (args: Json) => (await again.promise, writes(args));
  appearance.setTheme("light");
  await turns();
  appearance.setTheme("citadel");
  again.resolve();
  await turns();
  assert.deepEqual(said(), { version: 1, theme: "citadel", lens: "voxel" });
});

/** Has the home give the file in pieces, as one does. `between` runs before each piece but the first. */
function inPieces(at: ReturnType<typeof kept>, piece: number, between: (nth: number) => void = () => {}): void {
  at.kernel.answers["file.read"] = ({ from = 0 }: Json) => {
    if (from > 0) between(from / piece);
    const bytes = new TextEncoder().encode(at.file.text);
    const next = from + piece < bytes.length ? { next: from + piece } : {};
    const part = bytes.subarray(from, from + piece);
    // A home spells a piece as text where it is that, and in base64 otherwise.
    return { piece: { content: from === 0 ? { text: new TextDecoder().decode(part) } : { base64: btoa(String.fromCharCode(...part)) }, revision: at.file.revision, size: bytes.length, ...next } };
  };
}

test("a file its home gives in pieces is read whole before anything is made of it, and keeps what was not chosen anew", async () => {
  const at = kept(`${" ".repeat(33_000)}${JSON.stringify({ version: 1, theme: "hidden-leaf", lens: "voxel" })}`);
  inPieces(at, 32_768);
  at.appearance.reach(true);
  await turns();
  assert.deepEqual([at.appearance.get(), at.kernel.asked("file.read").map(({ from }) => from)], [{ theme: "hidden-leaf", lens: "voxel" }, [undefined, 32_768]]);
  at.appearance.setTheme("citadel");
  await turns();
  assert.deepEqual(at.said(), { version: 1, theme: "citadel", lens: "voxel" });
});

test("a file that is written as it is read is read once more; one that is never had whole, or is too long, is written over by nothing", async () => {
  const text = `${" ".repeat(40_000)}${JSON.stringify({ version: 1, theme: "dark", lens: "citadel" })}`;
  const once = kept(text);
  let changes = 1;
  inPieces(once, 32_768, () => void (changes-- > 0 && once.file.revision++));
  once.appearance.reach(true);
  await turns();
  assert.deepEqual(once.appearance.get(), { theme: "dark", lens: "citadel" });

  const always = kept(text);
  inPieces(always, 32_768, () => void always.file.revision++);
  const long = kept(`${" ".repeat(70_000)}{}`);
  inPieces(long, 32_768);
  /** One whose home answers each reading so: what it is asked from, and how often it was asked. */
  const answers = (piece: (from: number, nth: number) => Json) => {
    const at = kept(text);
    let nth = 0;
    at.kernel.answers["file.read"] = ({ from = 0 }: Json) => {
      // A reading that gets nowhere would go on for good.
      assert.ok(++nth < 20, "it is read without end");
      return { piece: { revision: 3, ...piece(from, nth) } };
    };
    return at;
  };
  const spaces = (count: number) => ({ content: { text: " ".repeat(count) } });
  const odd = {
    "one that is always another": always,
    "one that is too long": long,
    "a last piece cut short": answers((from) => (from === 0 ? { ...spaces(32_768), size: 65_536, next: 32_768 } : { content: { text: "{}" }, size: 65_536 })),
    "a first piece cut short": answers(() => ({ content: { text: "{}" }, size: 65_536 })),
    "more than it says it is": answers(() => ({ content: { text: JSON.stringify({ theme: "dark" }) }, size: 2 })),
    "an empty piece that leads back to itself": answers(() => ({ ...spaces(0), size: 40_000, next: 0 })),
    "a piece that leads back": answers((from) => (from === 0 ? { ...spaces(10), size: 40_000, next: 10 } : { ...spaces(10), size: 40_000, next: 5 })),
    "a piece that leads past its end": answers(() => ({ ...spaces(10), size: 10, next: 10 })),
    "a size that is another with each piece": answers((from) => (from === 0 ? { ...spaces(10), size: 40, next: 10 } : { ...spaces(10), size: 20 })),
  };
  for (const [what, { appearance, kernel, file }] of Object.entries(odd)) {
    const was = file.text;
    appearance.reach(true);
    await turns();
    assert.equal(appearance.kept, "unread_error", what);
    assert.equal(appearance.kept, "unread_error");
    appearance.setTheme("light");
    await turns();
    assert.deepEqual([kernel.asked("file.write"), file.text === was, appearance.get().theme, appearance.kept], [[], true, "light", "unsaved_error"], what);
  }
});

test("out of reach a choice shows and waits, and is written once the home is back, over what another device chose", async () => {
  const { appearance, kernel, file, said, theme } = kept(JSON.stringify({ version: 1, theme: "dark", lens: "studio" }));
  appearance.reach(true);
  await turns();
  appearance.reach(false);
  appearance.setTheme("citadel");
  await turns();
  assert.deepEqual([theme(), appearance.kept, kernel.asked("file.write").length], ["citadel", "away", 0]);
  [file.text, file.revision] = [JSON.stringify({ version: 1, theme: "light", lens: "voxel" }), 8];
  appearance.reach(true);
  await turns();
  assert.deepEqual([said(), appearance.get(), appearance.kept], [{ version: 1, theme: "citadel", lens: "voxel" }, { theme: "citadel", lens: "voxel" }, "saved"]);
  // A home that started again is read again, and with nothing waiting its word is taken.
  [file.text, file.revision] = [JSON.stringify({ version: 1, theme: "grand-line", lens: "studio" }), 1];
  appearance.reach(true, true);
  await turns();
  assert.deepEqual(appearance.get(), { theme: "grand-line", lens: "studio" });
});

test("a write that was lost with the connection is made again as soon as the home is back, though it had not failed yet", async () => {
  const { appearance, kernel, said } = kept("{}");
  const writes = kernel.answers["file.write"] as (args: Json) => unknown;
  appearance.reach(true);
  await turns();
  const lost = later<void>();
  kernel.answers["file.write"] = async () => (await lost.promise, refusal("disconnected", "Gone.", "unavailable"));
  appearance.setTheme("citadel");
  await turns();
  appearance.reach(false);
  appearance.reach(true);
  kernel.answers["file.write"] = writes;
  lost.resolve();
  await turns();
  assert.deepEqual([said().theme, appearance.kept], ["citadel", "saved"]);
});

test("a home that offers no files, or refuses, leaves the choice on the screen and says so", async () => {
  const { appearance, kernel, theme } = kept();
  kernel.answers = {};
  appearance.reach(true);
  await turns();
  assert.equal(appearance.kept, "unread_error");
  appearance.setTheme("hidden-leaf");
  await turns();
  assert.deepEqual([theme(), appearance.kept], ["hidden-leaf", "unsaved_error"]);
});

test("what a file says of no theme and no view there is is not taken, nor is a file that is no look at all", async () => {
  for (const text of ["", "[]", "null", "not json", JSON.stringify({ theme: "constructor", lens: 4 }), JSON.stringify({ theme: { id: "dark" } })]) {
    const { appearance, theme } = kept(text);
    appearance.reach(true);
    await turns();
    assert.deepEqual([appearance.get(), theme()], [{ theme: "system", lens: "studio" }, null], text);
  }
  // The bytes a home sends may be spelled either way.
  const text = JSON.stringify({ theme: "dark", lens: "voxel" });
  const { appearance, kernel } = kept(text);
  kernel.answers["file.read"] = { piece: { content: { base64: btoa(text) }, revision: 1, size: text.length } };
  appearance.reach(true);
  await turns();
  assert.deepEqual(appearance.get(), { theme: "dark", lens: "voxel" });
});

test("that they are done with being shown around is the end of it: no step is kept over it, here or from another window, but one that begins anew", async () => {
  const { appearance, kernel, file, said } = kept(JSON.stringify({ version: 1, theme: "dark", lens: "studio" }));
  const other = new Appearance(kernel.as);
  for (const one of [appearance, other]) one.reach(true);
  await turns();
  // Both windows are at the first step. One leaves it; the other goes on, and has not read the file since.
  appearance.setAround("done");
  await turns();
  other.setAround(1);
  assert.equal(other.get().around, 1, "shown at once, as any choice");
  await turns();
  assert.deepEqual([said().around, other.get().around, other.kept], ["done", "done", "current"]);
  assert.equal(kernel.asked("file.write").length, 2, "the step was refused once, and was not tried again");
  // Nor is a step kept over it where it is known.
  other.setAround(2);
  await turns();
  assert.deepEqual([said().around, other.get().around], ["done", "done"]);
  // Begun anew in the first, which the other reads: a step after that is a step like any, and what else was chosen is written with it.
  appearance.setAround(0, true);
  await turns();
  other.again();
  await turns();
  other.setTheme("light");
  other.setAround(3);
  await turns();
  assert.deepEqual([said().around, said().theme], [3, "light"]);
  // Begun anew while the file says "done" from elsewhere, and gone on from before that is written: both stand over it.
  appearance.setAround("done");
  await turns();
  const writes = kernel.answers["file.write"] as (args: Json) => unknown;
  const held = later<void>();
  kernel.answers["file.write"] = async (args: Json) => (await held.promise, writes(args));
  other.again();
  await turns();
  other.setAround(0, true);
  other.setAround(1);
  file.revision++;
  held.resolve(undefined);
  await turns();
  assert.deepEqual([said().around, other.get().around], [1, 1]);
});

