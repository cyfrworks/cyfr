// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { test } from "node:test";

import { type Operation, families, words } from "../src/catalog.ts";
import { CREDIT, Kernel, Refused } from "../src/kernel.ts";

type Json = Record<string, any>;

/** The application's client over a kernel that says what a test scripts. */
function ported() {
  const posted: Json[] = [];
  const told: Json[] = [];
  const kernel = new Kernel((message) => void posted.push(message), {
    sysState: (open, waiting) => void told.push({ open, waiting }),
    frameVerb: (verb) => void told.push(verb),
  });
  return { kernel, posted, told };
}

const THREAD = "thr_01a09fee-045b-770b-b745-a62792bb8798";
const said = (id: string, body: string) => ({ message: { at: 1, author: { aqua: "per_1" }, body, id } });
const settle = () => new Promise<void>((resolve) => setImmediate(resolve));

test("a call is asked once with a key of its own, and answered or refused", async () => {
  const { kernel, posted } = ported();
  const sent = kernel.call("message.send", { body: "hi" });
  const stopped = kernel.call("thread.stop", { thread: THREAD });
  const [first, second] = posted as [Json, Json];
  assert.deepEqual({ ...first, idem: "k" }, { t: "op", id: 1, op: "message.send", args: { body: "hi" }, idem: "k" });
  assert.match(first.idem, /^[0-9a-f-]{36}$/);
  assert.notEqual(first.idem, second.idem);

  kernel.heard({ t: "ret", id: 2, refusal: { class: "forbidden", reason: "kernel_only", message: "Only your CYFR's own screen may do that.", stage: "surface" } });
  kernel.heard({ t: "ret", id: 1, ok: { sent: { message: "m", seq: 3, thread: THREAD } } });
  kernel.heard({ t: "ret", id: 1, ok: "twice" });
  assert.deepEqual(await sent, { sent: { message: "m", seq: 3, thread: THREAD } });
  await assert.rejects(stopped, (why: unknown) => why instanceof Refused && why.refusal.reason === "kernel_only" && why.message.startsWith("Only your"));
});

test("a stream is read against credit that is granted again as it is spent", () => {
  const { kernel, posted } = ported();
  const items: unknown[] = [];
  const ended: string[] = [];
  const close = kernel.sub("thread.events", { thread: THREAD }, { item: (item) => items.push(item), end: (reason) => ended.push(reason) }, "7");
  assert.deepEqual(posted, [{ t: "sub", id: 1, stream: "thread.events", args: { thread: THREAD }, credit: CREDIT, cursor: "7" }]);

  for (let seq = 8; seq < 8 + CREDIT; seq++) kernel.heard({ t: "ev", id: 1, seq, data: said(`m${seq}`, "x") });
  assert.equal(items.length, CREDIT);
  assert.deepEqual(posted.slice(1), [
    { t: "credit", id: 1, n: CREDIT / 2 },
    { t: "credit", id: 1, n: CREDIT / 2 },
  ]);
  kernel.heard({ t: "ev", id: 2, seq: 1, data: {} });

  close();
  close();
  kernel.heard({ t: "ev", id: 1, seq: 99, data: {} });
  assert.deepEqual([posted.at(-1), items.length, ended], [{ t: "unsub", id: 1 }, CREDIT, []]);

  kernel.sub("thread.events", { thread: THREAD }, { item() {}, end: (reason) => ended.push(reason) });
  kernel.heard({ t: "end", id: 2, reason: "gap" });
  assert.deepEqual(ended, ["gap"]);
});

test("the application is told that a card is open, and of its frames, and asks for frames and forms", async () => {
  const { kernel, posted, told } = ported();
  kernel.heard({ t: "sys_state", open: true, waiting: 2, title: "never told" });
  kernel.heard({ t: "frame_verb", frame_id: "frm_1", verb: "ready", args: {} });
  kernel.heard("nothing");
  assert.deepEqual(told, [{ open: true, waiting: 2 }, { t: "frame_verb", frame_id: "frm_1", verb: "ready", args: {} }]);

  const opened = kernel.openFrame("t:local.weather-lookup", "tincture");
  const form = kernel.form("secret_form");
  kernel.placeFrame("frm_1", { rect: { x: 1, y: 2, width: 3, height: 4 }, visible: true });
  kernel.placeFrame("frm_1", { rect: { x: 1, y: 2, width: 3, height: 4 }, visible: false, posture: "hand", covered: [{ x: 0, y: 0, width: 1, height: 4 }] });
  kernel.closeFrame("frm_1");
  assert.deepEqual(posted, [
    { t: "open_frame", id: 1, entry: "t:local.weather-lookup", binding: "tincture" },
    { t: "host", id: 2, act: "secret_form" },
    { t: "place_frame", frame_id: "frm_1", rect: { x: 1, y: 2, width: 3, height: 4 }, visible: true },
    { t: "place_frame", frame_id: "frm_1", rect: { x: 1, y: 2, width: 3, height: 4 }, visible: false, posture: "hand", covered: [{ x: 0, y: 0, width: 1, height: 4 }] },
    { t: "close_frame", frame_id: "frm_1" },
  ]);
  kernel.heard({ t: "ret", id: 1, ok: { frame_id: "frm_1", entry: "t:local.weather-lookup:0.5.0", title: "Weather Lookup" } });
  kernel.heard({ t: "ret", id: 2, ok: { state: "signing" } });
  assert.equal((await opened).title, "Weather Lookup");
  assert.deepEqual(await form, { state: "signing" });
});

test("what the browser is asked for goes to the kernel as it is, and what its person said comes back", async () => {
  const { kernel, posted } = ported();
  const asked = [kernel.openLink("https://a.example/"), kernel.openLink("https://b.example/"), kernel.copy("text"), kernel.download({ kind: "file", path: "data/a" }), kernel.form("share_form"), kernel.form("pair_form")];
  assert.deepEqual(posted, [
    { t: "host", id: 1, act: "open_link", arg: "https://a.example/" },
    { t: "host", id: 2, act: "open_link", arg: "https://b.example/" },
    { t: "host", id: 3, act: "copy", arg: "text" },
    { t: "host", id: 4, act: "download", arg: { kind: "file", path: "data/a" } },
    { t: "host", id: 5, act: "share_form" },
    { t: "host", id: 6, act: "pair_form" },
  ]);
  for (const [at, ok] of [{ opened: {} }, { cancelled: {} }, { copied: {} }, { saved: {} }, { state: "done" }, { state: "closed" }].entries()) kernel.heard({ t: "ret", id: at + 1, ok });
  assert.deepEqual(await Promise.all(asked), [true, false, true, true, { state: "done" }, { state: "closed" }]);
});

test("a stream that fell behind is read again from what the home still holds, and one that is over is not", () => {
  const { kernel, posted } = ported();
  const heard: unknown[] = [];
  const stop = kernel.follow("thread.events", { thread: THREAD }, { item: (item, seq) => heard.push([seq, "message" in item && item.message.id]), reread: () => heard.push("reread"), end: (reason) => heard.push(reason) });
  kernel.heard({ t: "ev", id: 1, seq: "7", data: said("m7", "x") });
  kernel.heard({ t: "end", id: 1, reason: "gap" });
  // From the start: no cursor, and what was read is dropped first.
  assert.deepEqual(posted.at(-1), { t: "sub", id: 2, stream: "thread.events", args: { thread: THREAD }, credit: CREDIT });
  kernel.heard({ t: "ev", id: 1, seq: "8", data: said("late", "x") });
  kernel.heard({ t: "ev", id: 2, seq: "6", data: said("m6", "x") });
  assert.deepEqual(heard, [["7", "m7"], "reread", ["6", "m6"]]);
  // Where the home was started again it is read again as well, and nothing of the last run is asked for.
  kernel.heard({ t: "end", id: 2, reason: "activation_changed" });
  assert.deepEqual(posted.at(-1), { t: "sub", id: 3, stream: "thread.events", args: { thread: THREAD }, credit: CREDIT });
  assert.equal(heard.pop(), "reread");
  // Whoever stops reading stops the reading there is now.
  stop();
  assert.deepEqual(posted.at(-1), { t: "unsub", id: 3 });
  kernel.follow("thread.events", { thread: THREAD }, { item() {}, reread: () => heard.push("again"), end: (reason) => heard.push(reason) });
  kernel.heard({ t: "end", id: 4, reason: "revoked" });
  assert.deepEqual([heard.at(-1), posted.length], ["revoked", 5]);
});

test("the catalog has words for every operation the application may name", () => {
  let count = 0;
  for (const [name, family] of Object.entries(families)) {
    for (const op of Object.keys(family.operations)) {
      count++;
      assert.equal(op.split(".")[0], name);
      const { title, labels } = words(op as Operation);
      assert.ok(title.length > 0 && typeof labels === "object", op);
    }
  }
  assert.ok(count > 80, `${count}`);
  // What only the kernel may call is in none of them.
  for (const op of ["system.settle", "vault.put", "vault.intake", "session.end", "share.create"]) assert.equal(words(op as Operation), undefined, op);
});
