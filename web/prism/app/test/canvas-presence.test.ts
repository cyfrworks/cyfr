// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Who else has a canvas open: a screen that is named before it tells
// anything, a list that comes in as many items as it takes, and a place
// that is told whole, one telling at a time.

import assert from "node:assert/strict";
import { test } from "node:test";

import { Presence, TELL_MS } from "../src/canvas/presence.ts";
import type { Where } from "../src/canvas/types.ts";
import { FakeHome, THREAD, clock, later, settle } from "./canvas.ts";

const here = (screen: string, person: string, now: Where = {}) => ({ screen, person, now });

function opened(answers: Record<string, unknown> = { "canvas.tell": { told: {} } }) {
  const home = new FakeHome(answers);
  const time = clock();
  let changes = 0;
  const presence = new Presence(home, THREAD, () => changes++, time.as);
  presence.open();
  return { home, presence, time, changes: () => changes };
}

test("who is there comes in as many items as it takes, and nobody is said to be absent before the last of them", () => {
  const { home, presence } = opened();
  assert.deepEqual([presence.you, presence.complete, presence.others.length], [undefined, false, 0]);
  home.says("canvas.presence", { you: "scr_me", here: [here("scr_me", "per_me"), here("scr_ana", "per_ana", { cursor: { board: { x: 1, y: 2 } } })], left: [] });
  assert.deepEqual([presence.you, presence.complete, presence.others.map(({ screen }) => screen)], ["scr_me", false, ["scr_ana"]]);
  home.says("canvas.presence", { here: [here("scr_ben", "per_ben")], left: [] });
  assert.equal(presence.complete, false);
  home.says("canvas.presence", { here: [here("scr_cy", "per_cy")], left: [], done: true });
  assert.deepEqual([presence.complete, presence.others.map(({ person }) => person)], [true, ["per_ana", "per_ben", "per_cy"]]);
  // After that, one rule in the stream's order: a screen in `here` replaces what was held of it, and one in `left` is removed.
  home.says("canvas.presence", { here: [here("scr_ana", "per_ana", { picked: ["a"] })], left: ["scr_ben"] });
  assert.deepEqual(presence.others.map(({ screen, now }) => [screen, now]), [["scr_ana", { picked: ["a"] }], ["scr_cy", {}]]);
});

test("nothing is told before the home names this screen, and then its place is told once, whole", async () => {
  const { home, presence } = opened();
  presence.tell({ cursor: { board: { x: 1, y: 1 } } });
  presence.tell({ cursor: { board: { x: 9, y: 9 } }, picked: ["a"] });
  await settle();
  assert.deepEqual(home.asked("canvas.tell"), []);
  home.says("canvas.presence", { you: "scr_me", here: [], left: [] });
  await settle();
  assert.deepEqual(home.asked("canvas.tell"), [{ thread: THREAD, screen: "scr_me", now: { cursor: { board: { x: 9, y: 9 } }, picked: ["a"] } }]);
});

test("one telling flies at a time, at most twenty a second, and only the newest place waits", async () => {
  const first = later<unknown>();
  let tells = 0;
  const { home, presence, time } = opened({ "canvas.tell": () => (++tells === 1 ? first.promise : { told: {} }) });
  home.says("canvas.presence", { you: "scr_me", here: [], left: [], done: true });
  presence.tell({ drags: [{ node: "a", rect: { x: 1, y: 1, w: 9, h: 9 } }] });
  for (const x of [2, 3, 4]) presence.tell({ drags: [{ node: "a", rect: { x, y: 1, w: 9, h: 9 } }] });
  await settle();
  assert.equal(home.asked("canvas.tell").length, 1);
  // The answer is in, but too little time has passed for another.
  first.resolve({ told: {} });
  await settle();
  assert.equal(home.asked("canvas.tell").length, 1);
  time.pass(TELL_MS);
  await settle();
  assert.deepEqual(home.asked("canvas.tell").map(({ now }) => now.drags[0].rect.x), [1, 4]);
});

test("a view is told only while its person lets others follow, and nothing is told while the app is hidden", async () => {
  const { home, presence, time } = opened();
  home.says("canvas.presence", { you: "scr_me", here: [], left: [], done: true });
  const view = { board: { center: { x: 5, y: 5 }, zoom: 1000 } };
  presence.tell({ picked: ["a"], view });
  await settle();
  assert.deepEqual(home.asked("canvas.tell").at(-1)?.now, { picked: ["a"] });
  presence.followed = true;
  time.pass(TELL_MS);
  presence.tell({ picked: ["a"], view });
  await settle();
  assert.deepEqual(home.asked("canvas.tell").at(-1)?.now, { picked: ["a"], view });

  time.made.seen = false;
  time.pass(TELL_MS);
  presence.tell({ picked: ["b"] });
  await settle();
  assert.equal(home.asked("canvas.tell").length, 2);
  time.made.seen = true;
  presence.shown();
  await settle();
  assert.deepEqual(home.asked("canvas.tell").at(-1)?.now, { picked: ["b"] });
});

test("a telling longer than a message may be is not sent", async () => {
  const { home, presence } = opened();
  home.says("canvas.presence", { you: "scr_me", here: [], left: [], done: true });
  presence.tell({ picked: Array.from({ length: 32 }, (_, nth) => `${"n".repeat(300)}${nth}`) });
  await settle();
  assert.deepEqual(home.asked("canvas.tell"), []);
});

test("every other screen is cleared when the stream ends or the home is lost, and opening again makes a new screen that tells its place once", async () => {
  const { home, presence, time } = opened();
  home.says("canvas.presence", { you: "scr_1", here: [here("scr_ana", "per_ana")], left: [], done: true });
  presence.tell({ picked: ["a"] });
  await settle();
  home.ends("canvas.presence", "session");
  assert.deepEqual([presence.you, presence.complete, presence.others.length], [undefined, false, 0]);

  presence.open();
  // What the first screen was told is nobody's now.
  assert.deepEqual([presence.you, presence.others.length], [undefined, 0]);
  home.says("canvas.presence", { you: "scr_2", here: [], left: [], done: true });
  time.pass(TELL_MS);
  await settle();
  assert.deepEqual(home.asked("canvas.tell").map(({ screen, now }) => [screen, now]), [["scr_1", { picked: ["a"] }], ["scr_2", { picked: ["a"] }]]);
  presence.lost();
  assert.equal(presence.you, undefined);
});
