// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The canvas proof's overview_layout fixture (tests/canvas-proof/proof.mjs),
// built on a clock the test gives and drawn by the shipped overview's model
// in UTC, the zone of the proof's browser: today's three finished cards are
// "Finished today" and the old one an earlier day's at any hour, the first
// minutes after midnight included.

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import vm from "node:vm";
import { test } from "node:test";

import { EMPTY, bound, canvas, fold, overview, resynced, snapshotted } from "../../../../../seed/entries/local/t/overview/1.2.0/src/model.ts";

const text = readFileSync(new URL("../../../../../tests/canvas-proof/proof.mjs", import.meta.url), "utf8");
const from = text.indexOf("const minutesAgo = ");
const until = text.indexOf("\n];\n", text.indexOf("const overviewLayoutCards = "));
assert(from >= 0 && until > from);
const source = text.slice(from, until + 4);

// The fixture's cards as the proof builds them when Date.now() reads `now`.
function cardsAt(now) {
  class Clock extends Date {
    constructor(...args) { super(...(args.length ? args : [now])); }
    static now() { return now; }
  }
  return vm.runInNewContext(`${source}\noverviewLayoutCards();`, { Date: Clock, KANBAN_LONG: "a".repeat(80) });
}

function drawnAt(now) {
  const state = canvas(bound(EMPTY, { kind: "workspace", id: "t_overview", title: "overview" }), { appearance: { time_zone: "UTC" } });
  const held = snapshotted(cardsAt(now).reduce((s, item) => fold(s, item), resynced(state)));
  const view = overview(held, now);
  const keys = (cards) => cards.map((c) => [c.key, c.inside.map((i) => i.key)]);
  return { today: keys(view.today), todayCount: view.todayCount, earlier: keys(view.earlier), earlierCount: view.earlierCount };
}

for (const at of ["2026-12-13T00:03:00Z", "2026-12-13T00:00:01Z", "2026-12-13T12:00:00Z", "2026-12-13T23:59:00Z"]) {
  test(`at ${at} the overview fixture's three cards closed today fall on today and the old card on an earlier day`, () => {
    assert.deepEqual(drawnAt(Date.parse(at)), {
      today: [["C30", ["C31", "C32"]]], todayCount: 3,
      earlier: [["C33", []]], earlierCount: 1,
    });
  });
}

test("the three cards closed today keep their order: the group last, the dropped card first", () => {
  const closed = Object.fromEntries(cardsAt(Date.parse("2026-12-13T00:03:00Z")).filter((c) => c.closed_at).map((c) => [c.id, Date.parse(c.closed_at)]));
  assert.ok(closed.ov_done > closed.ov_done_a && closed.ov_done_a > closed.ov_done_b, JSON.stringify(closed));
  assert.ok(closed.ov_done_b >= Date.parse("2026-12-13T00:00:00Z"), JSON.stringify(closed));
});
