// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The canvas proof's overview_layout step (tests/canvas-proof/proof.mjs), run
// as the proof runs it against a stand-in browser on a clock the test moves:
// the file loads at one moment, the step starts at another and its page
// reads the cards at a third. The cards it streams are drawn by the shipped
// overview's model in UTC, the zone of the proof's browser, at the clock the
// step's page reads: today's three finished cards are "Finished today", in
// their order, and the old one an earlier day's, however the day turns
// between loading, building and reading.

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import vm from "node:vm";
import { test } from "node:test";

import { EMPTY, bound, canvas, fold, overview, resynced, snapshotted } from "../../../../../seed/entries/local/t/overview/2.0.0/src/model.ts";

const text = readFileSync(new URL("../../../../../tests/canvas-proof/proof.mjs", import.meta.url), "utf8");
const slice = (from, until) => {
  const i = text.indexOf(from);
  const j = text.indexOf(until, i);
  assert(i >= 0 && j > i, `proof.mjs holds ${from}`);
  return text.slice(i, j + 3);
};
const source = [
  slice("async function onShipped(", "\n}\n"),
  slice("// ---- the overview ---", "// Each section and control"),
  slice("async function stepOverviewLayout(", "\n}\n"),
  ";stepOverviewLayout",
].join("\n");

const RealDate = Date;
const at = (iso) => RealDate.parse(iso);
const DAY = 86_400_000;

// Loads the proof's code at `load`, runs its overview step from `step` with
// its page opened at `open`, and returns the cards it streamed and the
// clock the page reads them by: the time the proof fixed for the page, or,
// where it fixed none, the moment the page read them. Each moment is a
// number or a function the clock calls on every reading.
async function run({ load, step, open }) {
  let moment = load;
  const now = () => (typeof moment === "function" ? moment() : moment);
  class Clock extends RealDate {
    constructor(...args) { super(...(args.length ? args : [now()])); }
    static now() { return now(); }
  }
  let subscribe = null;
  let fixed = null;
  let readAt = null;
  const sent = [];
  const page = {
    async routeWebSocket(_match, setup) {
      setup({
        connectToServer: () => ({ send() {} }),
        onMessage(fn) { subscribe = fn; },
        send(message) {
          const { type, data } = JSON.parse(message);
          if (type === "event") sent.push(data);
        },
      });
    },
    async close() {},
  };
  const opened = async () => { moment = open; return page; };
  const own = {
    clock: { async setFixedTime(time) { fixed = new RealDate(time instanceof RealDate ? time.getTime() : time).getTime(); } },
    newPage: opened,
    async close() {},
  };
  const shell = { context: () => ({ newPage: opened, browser: () => ({}) }) };
  const read = new Error("the page read its cards");
  const stepOverviewLayout = vm.runInNewContext(source, {
    Date: Clock, KANBAN_LONG: "a".repeat(80), canvasSocket: () => true, BASE: "https://cyfr.test", COOKIE: "c",
    context: async () => own,
    makeThread: async () => {}, openShell: async () => {}, archiveThread: async () => {},
    showCanvas: async (_page, name) => {
      if (name === "start") return null;
      readAt = now();
      subscribe(JSON.stringify({ type: "subscribe", stream: "cards.changes", sub: "s1" }));
      throw read;
    },
  });
  moment = step;
  await assert.rejects(stepOverviewLayout(shell, "chromium", { width: 1280, height: 900, posture: "desk" }), (e) => e === read);
  return { cards: sent, clock: fixed ?? readAt };
}

// What the step's page draws of the cards at its clock, and whether every
// card was made, closed and ended at or before that clock, in order.
function drawn({ cards, clock }) {
  const state = canvas(bound(EMPTY, { kind: "workspace", id: "t_overview", title: "overview" }), { appearance: { time_zone: "UTC" } });
  const view = overview(snapshotted(cards.reduce((s, item) => fold(s, item), resynced(state))), clock);
  const keys = (list) => list.map((c) => [c.id, c.inside.map((i) => i.id)]);
  const t = (iso) => (iso ? RealDate.parse(iso) : null);
  const closed = Object.fromEntries(cards.filter((c) => c.closed_at).map((c) => [c.id, t(c.closed_at)]));
  const startOfDay = clock - (clock % DAY);
  const inOrder = cards.every((c) => {
    const times = c.kind === "card" ? [t(c.made_at), t(c.closed_at)] : [t(c.asked_at), t(c.delivered_at), t(c.ended_at)];
    const set = times.filter((x) => x !== null);
    return set.every((x, i) => x <= clock && (i === 0 || set[i - 1] <= x));
  });
  return {
    today: keys(view.today), todayCount: view.todayCount, earlier: keys(view.earlier), earlierCount: view.earlierCount,
    todayInOrder: closed.ov_done > closed.ov_done_a && closed.ov_done_a > closed.ov_done_b && closed.ov_done_b >= startOfDay,
    madeBeforeClosedBeforeClock: inOrder,
  };
}

const HELD = {
  today: [["ov_done", ["ov_done_a", "ov_done_b"]]], todayCount: 3, earlier: [["ov_old", []]], earlierCount: 1,
  todayInOrder: true, madeBeforeClosedBeforeClock: true,
};

for (const time of ["2026-12-13T00:00:00Z", "2026-12-13T00:00:01Z", "2026-12-13T00:03:00Z", "2026-12-13T12:00:00Z", "2026-12-13T23:59:59Z"]) {
  test(`loaded, started and read at ${time}, the step's cards are drawn today and earlier, in order`, async () => {
    const t = at(time);
    assert.deepEqual(drawn(await run({ load: t, step: t, open: t })), HELD);
  });
}

test("loaded before midnight, started and read after it, the step's cards are drawn today and earlier", async () => {
  const t = at("2026-12-13T00:00:01Z");
  assert.deepEqual(drawn(await run({ load: at("2026-12-12T23:59:59.999Z"), step: t, open: t })), HELD);
});

test("started before midnight and read after it, the step's cards are drawn today and earlier", async () => {
  assert.deepEqual(drawn(await run({ load: at("2026-12-12T23:00:00Z"), step: at("2026-12-12T23:59:59.999Z"), open: at("2026-12-13T00:00:00.001Z") })), HELD);
});

test("on a clock that moves on every reading just after midnight, the step's cards keep their order", async () => {
  let readings = 0;
  const moving = () => at("2026-12-13T00:00:00Z") + 2 * Math.floor(readings++ / 11);
  assert.deepEqual(drawn(await run({ load: moving, step: moving, open: moving })), HELD);
});
