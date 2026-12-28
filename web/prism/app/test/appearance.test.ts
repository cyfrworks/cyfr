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
    "file.read": ({ path }: Json) => {
      assert.equal(path, APPEARANCE_PATH);
      return file.text === undefined ? refusal("file_not_found", "There is no such file.", "not_found") : { piece: { content: { text: file.text }, revision: file.revision, size: file.text.length } };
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
  assert.deepEqual(kernel.calls, [], "nothing is asked of a home that is not there yet");
  appearance.reach(true);
  await turns();
  assert.deepEqual([appearance.get(), theme(), appearance.kept], [{ theme: "system", lens: "studio" }, null, "current"]);
  assert.deepEqual(kernel.asked("file.write"), []);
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
  const { appearance, kernel } = kept();
  kernel.answers["file.read"] = { piece: { content: { base64: btoa(JSON.stringify({ theme: "dark", lens: "voxel" })) }, revision: 1, size: 1 } };
  appearance.reach(true);
  await turns();
  assert.deepEqual(appearance.get(), { theme: "dark", lens: "voxel" });
});
