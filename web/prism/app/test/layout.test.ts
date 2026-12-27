// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import type { Rect } from "../src/kernel.ts";
import { type Arrangement, Layout, type Placed, arranged, closed, covering, minimised, moved, opened, placedIn, unversioned } from "../src/layout.ts";
import { FakeKernel, refusal } from "./home.ts";
import { settle } from "./page.ts";

const vectors = JSON.parse(readFileSync(new URL("../../../../tests/fixtures/layout.json", import.meta.url), "utf8"));
const valid = vectors.valid as Arrangement;
const empty: Arrangement = { version: 4, daily: "t:local.canvas", workspace: "t:local.canvas", postures: {} };
const names = (document: Arrangement) => placedIn(document, "desk").map(({ tincture, order, minimised }) => [tincture, order, minimised]);

/** Whether `document` has only what the home's reader of layouts takes (`crates/compendium/src/layout.rs`). */
function isTaken(document: Arrangement): void {
  assert.deepEqual(Object.keys(document).filter((name) => !["version", "daily", "workspace", "playground", "postures"].includes(name)), []);
  for (const [posture, { tinctures }] of Object.entries(document.postures)) {
    assert.ok(["desk", "hand"].includes(posture) && tinctures.length <= 32);
    assert.equal(new Set(tinctures.map(({ tincture }) => tincture)).size, tinctures.length);
    for (const app of tinctures) {
      const takes = { window: ["geometry"], tile: ["side", "share"], full: [] }[app.placement];
      assert.deepEqual(Object.keys(app).sort(), ["tincture", "placement", "order", "minimised", ...takes].sort());
      assert.match(app.tincture, /^t:[^:]+$/);
    }
  }
}

test("a tincture is opened, put elsewhere, put out of sight, brought back and closed, in documents a home takes", () => {
  let document = opened(empty, "desk", "t:local.a");
  document = opened(document, "desk", "t:local.b");
  assert.deepEqual(names(document), [["t:local.a", 0, false], ["t:local.b", 1, false]]);
  // The other posture is another arrangement, and what was there stays.
  document = opened(document, "hand", "t:local.a");
  assert.deepEqual(document.postures.hand?.tinctures, [{ tincture: "t:local.a", placement: "full", order: 0, minimised: false }]);
  isTaken(document);
  document = minimised(document, "desk", "t:local.a");
  document = moved(document, "desk", "t:local.b", { placement: "window", geometry: { x: 1, y: 2, w: 3, h: 4 } });
  isTaken(document);
  assert.deepEqual(names(document), [["t:local.a", 0, true], ["t:local.b", 1, false]]);
  document = opened(document, "desk", "t:local.a");
  assert.deepEqual(names(document), [["t:local.b", 0, false], ["t:local.a", 1, false]]);
  document = closed(document, "desk", "t:local.b");
  assert.deepEqual(names(document), [["t:local.a", 0, false]]);
  isTaken(document);
  assert.equal(empty.postures.desk, undefined);
  assert.equal(unversioned("t:local.weather-lookup:0.5.0"), "t:local.weather-lookup");
});

test("a layout another program wrote keeps all of it that is not changed, and holds no more than a home takes", () => {
  let document = opened(valid, "desk", "t:local.vault");
  assert.deepEqual([document.playground, document.workspace, document.postures.hand], [valid.playground, valid.workspace, valid.postures.hand]);
  assert.deepEqual(placedIn(document, "desk").at(-1), { tincture: "t:local.vault", placement: "full", order: 3, minimised: false });
  isTaken(document);
  for (let nth = 0; nth < 40; nth++) document = opened(document, "desk", `t:local.n${nth}`);
  assert.equal(placedIn(document, "desk").length, 32);
  isTaken(document);
});

const app = (tincture: string, order: number, to: object): Placed => ({ tincture, order, minimised: false, ...to }) as Placed;
const tile = (side: "left" | "right", share: number) => ({ placement: "tile", side, share });
const window = (x: number, y: number, w: number, h: number) => ({ placement: "window", geometry: { x, y, w, h } });
const meet = (a: Rect, b: Rect) => a.x < b.x + b.width && b.x < a.x + a.width && a.y < b.y + b.height && b.y < a.y + a.height;

test("tiles stand beside the page, which has the rest, and a full one stands alone", () => {
  const { page, tinctures } = arranged([app("a", 0, tile("left", 2500)), app("b", 1, tile("right", 3000))], 1000, 600);
  assert.deepEqual(page, { x: 250, y: 0, width: 450, height: 600 });
  assert.deepEqual(new Map(tinctures.map(({ tincture, rect }) => [tincture, rect])), new Map([["b", { x: 700, y: 0, width: 300, height: 600 }], ["a", { x: 0, y: 0, width: 250, height: 600 }]]));
  const full = arranged([app("a", 0, tile("left", 2500)), app("c", 1, { placement: "full" }), app("d", 2, { placement: "full", minimised: true })], 1000, 600);
  assert.deepEqual(full, { page: undefined, tinctures: [{ tincture: "c", rect: { x: 0, y: 0, width: 1000, height: 600 } }] });
});

test("no two frames ever meet, none leaves the screen, and the page keeps room, however they were put", () => {
  let seed = 7;
  const random = (most: number) => (seed = (seed * 48271) % 2147483647) % most;
  for (let round = 0; round < 400; round++) {
    const placed = Array.from({ length: random(8) }, (_, nth) => app(`t${nth}`, nth, random(2) ? tile(random(2) ? "left" : "right", 1 + random(10_000)) : window(random(10_001), random(10_001), 1 + random(10_000), 1 + random(10_000))));
    const [width, height] = [300 + random(2000), 300 + random(1200)];
    const { page, tinctures } = arranged(placed, width, height);
    assert.ok(page && page.width >= Math.min(240, width) && page.x >= 0 && page.x + page.width <= width);
    for (const [at, { rect }] of tinctures.entries()) {
      assert.ok(rect.x >= 0 && rect.y >= 0 && rect.x + rect.width <= width && rect.y + rect.height <= height, JSON.stringify(rect));
      for (const other of tinctures.slice(at + 1)) assert.equal(meet(rect, other.rect), false);
    }
    // The one opened last is always there to be seen, where it has the room.
    const last = placed.at(-1);
    if (last?.placement === "window") assert.ok(tinctures.some(({ tincture }) => tincture === last.tincture));
  }
});

test("what covers a frame is said from the frame's own corner, and only where it does", () => {
  const rect = { x: 100, y: 50, width: 200, height: 100 };
  assert.deepEqual(covering(rect, [{ x: 0, y: 0, width: 150, height: 500 }, { x: 300, y: 0, width: 10, height: 10 }, { x: 250, y: 100, width: 500, height: 500 }]), [
    { x: 0, y: 0, width: 50, height: 100 },
    { x: 150, y: 50, width: 50, height: 50 },
  ]);
});

/** A home that keeps a layout as Compendium does. */
function keeping(document: Arrangement = empty, revision = 0) {
  const held = { document, revision };
  const kernel = new FakeKernel({
    "layout.put": (args: { at: number; document: Arrangement }) => {
      if (args.at !== held.revision) return { changed: { ...held } };
      Object.assign(held, { document: args.document, revision: held.revision + 1 });
      return { written: { revision: held.revision } };
    },
  });
  return { held, kernel };
}

test("the screen is the home's: read from it, and each change written at the revision it was made from", async () => {
  const { held, kernel } = keeping(valid, 7);
  let drawn = 0;
  const layout = new Layout(kernel.as, () => drawn++);
  kernel.says("layout.changes", { ...held }, 7);
  assert.deepEqual([layout.document, drawn], [valid, 1]);
  const first = layout.change((document) => closed(document, "desk", "t:local.vault"));
  const second = layout.change((document) => opened(document, "desk", "t:local.b"));
  // Both are on the screen at once.
  assert.deepEqual(placedIn(layout.document, "desk").at(-1)?.tincture, "t:local.b");
  await Promise.all([first, second]);
  assert.deepEqual([held.document, held.revision, layout.trouble], [layout.document, 9, undefined]);
  assert.deepEqual(kernel.asked("layout.put").map(({ at }) => at), [7, 8]);
});

test("a change made while another screen's was on its way is made to what that one left, and no change is lost", async () => {
  const { held, kernel } = keeping();
  const layout = new Layout(kernel.as, () => {});
  Object.assign(held, { document: opened(empty, "desk", "t:local.theirs"), revision: 5 });
  await Promise.all([layout.change((document) => opened(document, "desk", "t:local.a")), layout.change((document) => opened(document, "desk", "t:local.b"))]);
  assert.deepEqual(names(held.document).map(([name]) => name), ["t:local.theirs", "t:local.a", "t:local.b"]);
  assert.deepEqual(layout.document, held.document);
  // What the stream says of an older one is old, and of a version this code does not read is not taken.
  kernel.says("layout.changes", { document: empty, revision: 2 }, 2);
  kernel.says("layout.changes", { document: { version: 5 }, revision: 99 }, 99);
  assert.deepEqual(layout.document, held.document);
});

test("what cannot be saved stays on this screen, and says so", async () => {
  const kernel = new FakeKernel({ "layout.put": refusal("full", "Your CYFR is full.") });
  const layout = new Layout(kernel.as, () => {});
  await layout.change((document) => opened(document, "desk", "t:local.a"));
  await settle();
  assert.deepEqual([names(layout.document), layout.trouble], [[["t:local.a", 0, false]], "Your CYFR is full."]);
});
