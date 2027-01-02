// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import { type Operation, families, words } from "../src/catalog.ts";
import { keepsFocus } from "../src/dom.ts";
import { CREDIT, Kernel, Refused, saysNothing } from "../src/kernel.ts";
import type { Class, Stage } from "../../shared/src/port.ts";
import { Page, comesToFront, isTaken, page } from "./page.ts";

type Json = Record<string, any>;

/** The application's client over a kernel that says what a test scripts. */
function ported() {
  page();
  const posted: Json[] = [];
  const told: Json[] = [];
  let hear: (message: unknown) => void = () => {};
  const kernel = new Kernel({
    post: ({ msg }) => void posted.push(msg),
    listen: (listen) => { hear = listen; },
  }, { sysState: (open, waiting) => void told.push({ open, waiting }) });
  hear({ t: "home", home: { origin: "https://home.example", name: "Home", epoch: 1, activation: "act_1", state: "live" } });
  const heard = (msg: Json) => hear({ epoch: 1, msg });
  return { kernel, posted, told, heard, hear };
}

const THREAD = "thr_01a09fee-045b-770b-b745-a62792bb8798";
const said = (id: string, body: string) => ({ message: { at: 1, author: { aqua: "per_1" }, body, id } });
const settle = () => new Promise<void>((resolve) => setImmediate(resolve));

test("a call is asked once with a key of its own, and answered or refused", async () => {
  const { kernel, posted, heard } = ported();
  const sent = kernel.call("message.send", { body: "hi" });
  const stopped = kernel.call("thread.stop", { thread: THREAD });
  const [first, second] = posted as [Json, Json];
  assert.deepEqual({ ...first, idem: "k" }, { t: "op", id: 1, op: "message.send", args: { body: "hi" }, idem: "k" });
  assert.match(first.idem, /^[0-9a-f-]{36}$/);
  assert.notEqual(first.idem, second.idem);

  heard({ t: "ret", id: 2, refusal: { class: "forbidden", reason: "kernel_only", message: "Only your CYFR's own screen may do that.", stage: "surface" } });
  heard({ t: "ret", id: 1, ok: { sent: { message: "m", seq: 3, thread: THREAD } } });
  heard({ t: "ret", id: 1, ok: "twice" });
  assert.deepEqual(await sent, { sent: { message: "m", seq: 3, thread: THREAD } });
  await assert.rejects(stopped, (why: unknown) => why instanceof Refused && why.refusal.reason === "kernel_only" && why.message.startsWith("Only your"));
});

test("a stream is read against credit that is granted again as it is spent", () => {
  const { kernel, posted, heard } = ported();
  const items: unknown[] = [];
  const ended: string[] = [];
  const close = kernel.sub("thread.events", { thread: THREAD }, { item: (item) => items.push(item), end: (reason) => ended.push(reason) }, "7");
  assert.deepEqual(posted, [{ t: "sub", id: 1, stream: "thread.events", args: { thread: THREAD }, credit: CREDIT, cursor: "7" }]);

  for (let seq = 8; seq < 8 + CREDIT; seq++) heard({ t: "ev", id: 1, seq: String(seq), data: said(`m${seq}`, "x") });
  assert.equal(items.length, CREDIT);
  assert.deepEqual(posted.slice(1), [
    { t: "credit", id: 1, n: CREDIT / 2 },
    { t: "credit", id: 1, n: CREDIT / 2 },
  ]);
  heard({ t: "ev", id: 2, seq: "1", data: {} });

  close();
  close();
  heard({ t: "ev", id: 1, seq: "99", data: {} });
  assert.deepEqual([posted.at(-1), items.length, ended], [{ t: "unsub", id: 1 }, CREDIT, []]);

  kernel.sub("thread.events", { thread: THREAD }, { item() {}, end: (reason) => ended.push(reason) });
  heard({ t: "end", id: 2, reason: "gap" });
  assert.deepEqual(ended, ["gap"]);
});

test("the application is told that a card is open and asks for a host form", async () => {
  const { kernel, posted, told, heard, hear } = ported();
  hear({ t: "sys_state", open: true, waiting: 2, title: "never told" });
  hear("nothing");
  assert.deepEqual(told, [{ open: true, waiting: 2 }]);

  const form = kernel.form("secret_form");
  assert.deepEqual(posted, [{ t: "host", id: 1, act: "secret_form" }]);
  heard({ t: "ret", id: 1, ok: { state: "signing" } });
  assert.deepEqual(await form, { state: "signing" });
});

test("whoever waits for a card hears that it is over once fewer wait, or nothing is asked any more, and hears it once", async () => {
  const { kernel, hear } = ported();
  const over: string[] = [];
  const waits = (who: string) => kernel.asksNow(() => void over.push(who));
  const state = (open: boolean, waiting: number) => hear({ t: "sys_state", open, waiting });
  assert.equal(waits("nobody"), false);
  // The form stands there still as it says that a card is asked for it, and one was set aside before.
  state(true, 1);
  assert.equal(waits("first"), true);
  state(true, 2);
  state(true, 2);
  assert.deepEqual(over, []);
  // It is signed: what it was for is at work, and that is said.
  state(true, 1);
  assert.deepEqual(over, ["first"]);
  waits("second");
  state(false, 1);
  state(false, 0);
  assert.deepEqual(over, ["first", "second"]);
});

test("what the browser is asked for goes to the kernel as it is, and what its person said comes back", async () => {
  const { kernel, posted, heard } = ported();
  const asked = [kernel.openLink("https://a.example/"), kernel.openLink("https://b.example/"), kernel.copy("text"), kernel.download({ kind: "file", path: "data/a" }), kernel.form("share_form"), kernel.form("pair_form"), kernel.replace("ent_1")];
  assert.deepEqual(posted, [
    { t: "host", id: 1, act: "open_link", arg: "https://a.example/" },
    { t: "host", id: 2, act: "open_link", arg: "https://b.example/" },
    { t: "host", id: 3, act: "copy", arg: "text" },
    { t: "host", id: 4, act: "download", arg: { kind: "file", path: "data/a" } },
    { t: "host", id: 5, act: "share_form" },
    { t: "host", id: 6, act: "pair_form" },
    { t: "host", id: 7, act: "secret_form", arg: "ent_1" },
  ]);
  for (const [at, ok] of [{ opened: {} }, { cancelled: {} }, { copied: {} }, { saved: {} }, { state: "done" }, { state: "closed" }, { state: "signing" }].entries()) heard({ t: "ret", id: at + 1, ok });
  assert.deepEqual(await Promise.all(asked), [true, false, true, true, { state: "done" }, { state: "closed" }, { state: "signing" }]);
});

test("a stream that fell behind is read again from what the home still holds, and one that is over is not", () => {
  const { kernel, posted, heard } = ported();
  const items: unknown[] = [];
  const stop = kernel.follow("thread.events", { thread: THREAD }, { item: (item, seq) => items.push([seq, "message" in item && item.message.id]), reread: () => items.push("reread"), end: (reason) => items.push(reason) });
  heard({ t: "ev", id: 1, seq: "7", data: said("m7", "x") });
  heard({ t: "end", id: 1, reason: "gap" });
  // From the start: no cursor, and what was read is dropped first.
  assert.deepEqual(posted.at(-1), { t: "sub", id: 2, stream: "thread.events", args: { thread: THREAD }, credit: CREDIT });
  heard({ t: "ev", id: 1, seq: "8", data: said("late", "x") });
  heard({ t: "ev", id: 2, seq: "6", data: said("m6", "x") });
  assert.deepEqual(items, [["7", "m7"], "reread", ["6", "m6"]]);
  // Where the home was started again it is read again as well, and nothing of the last run is asked for.
  heard({ t: "end", id: 2, reason: "activation_changed" });
  assert.deepEqual(posted.at(-1), { t: "sub", id: 3, stream: "thread.events", args: { thread: THREAD }, credit: CREDIT });
  assert.equal(items.pop(), "reread");
  // Whoever stops reading stops the reading there is now.
  stop();
  assert.deepEqual(posted.at(-1), { t: "unsub", id: 3 });
  kernel.follow("thread.events", { thread: THREAD }, { item() {}, reread: () => items.push("again"), end: (reason) => items.push(reason) });
  heard({ t: "end", id: 4, reason: "revoked" });
  assert.deepEqual([items.at(-1), posted.length], ["revoked", 5]);
});

test("a stream that ends with its session is read again in the next one, and what was read stays until then", () => {
  const { kernel, posted, hear } = ported();
  const items: string[] = [];
  const follows = (more?: { resumes: false }) => kernel.follow("thread.events", { thread: THREAD }, { item() {}, reread: () => items.push("reread"), end: (reason) => items.push(reason) }, more);
  const subs = () => posted.filter(({ t }) => t === "sub").map(({ id }) => id);
  const home = (state: string, epoch: number) => hear({ t: "home", home: { origin: "https://home.example", name: "Home", epoch, activation: "act_1", state } });
  const ends = (id: number, epoch: number) => hear({ epoch, msg: { t: "end", id, reason: "session" } });
  const stop = follows();
  ends(1, 1);
  home("locked", 1);
  assert.deepEqual([items, subs()], [[], [1]]);
  // One that is asked for meanwhile waits as well: there is no session to read it in.
  const stopOther = follows();
  hear({ epoch: 1, msg: { t: "ret", id: 2, refusal: { class: "stale", reason: "epoch_over", message: "The session this was asked in is over.", stage: "surface" } } });
  assert.deepEqual([items, subs()], [[], [1, 2]]);
  home("live", 2);
  assert.deepEqual([items, subs()], [["reread", "reread"], [1, 2, 3, 4]]);
  // Once, and not again as the home says more of itself.
  home("live", 2);
  assert.equal(subs().length, 4);
  // Whoever stopped reading by then does not begin again.
  ends(3, 2);
  stop();
  // The other reads on, and its host says nothing of it as the session ends: it is stopped too, or it would be read again as one the host never took.
  stopOther();
  home("live", 3);
  assert.equal(subs().length, 4);
  // One that begins again by itself is told.
  follows({ resumes: false });
  ends(5, 3);
  home("live", 4);
  assert.deepEqual([items.at(-1), subs().length], ["session", 5]);
});

test("what was asked in the instant a session ended, and its host never took, is answered once the next session is told of: nothing waits for nothing", async () => {
  const { kernel, posted, heard, hear } = ported();
  const home = (epoch: number, state = "live") => hear({ t: "home", home: { origin: "https://home.example", name: "Home", epoch, activation: "act_1", state } });
  const refused = (asked: Promise<unknown>) => asked.then(() => undefined, (error: Refused) => [error.refusal.class, error.refusal.reason]);
  const taken = kernel.call("thread.stop", { thread: THREAD });
  const late = kernel.call("message.send", { body: "hi" });
  const ended: string[] = [];
  kernel.sub("thread.events", { thread: THREAD }, { item() {}, end: (reason) => ended.push(reason) });
  const let_go = kernel.sub("thread.events", { thread: THREAD }, { item() {}, end: (reason) => ended.push(`let go, and ${reason}`) });
  let_go();
  // A host answers what it took before it tells of the next session. The rest was on its way there, and is dropped unanswered.
  heard({ t: "ret", id: 1, refusal: { class: "uncertain", reason: "uncertain", message: "Your CYFR's answer was lost: this may or may not have been done.", stage: "surface" } });
  home(2, "lost");
  assert.deepEqual([await refused(taken), await refused(late), ended], [["uncertain", "uncertain"], ["stale", "epoch_over"], ["epoch_over"]]);
  // What is asked in the new session is of that one, however often its home is told of.
  const next = kernel.call("message.send", { body: "hi" });
  home(2);
  home(2, "lost");
  hear({ epoch: 2, msg: { t: "ret", id: posted.at(-1)?.id, ok: { sent: { message: "m1", seq: 1, thread: THREAD } } } });
  assert.deepEqual(await next, { sent: { message: "m1", seq: 1, thread: THREAD } });
  // Answered once: the session after that has nothing of it to end.
  home(3);
  assert.deepEqual(ended, ["epoch_over"]);
});

test("which refusals say nothing of a call is the home's own table: a class of trouble, wherever it met the call before its owner had it", () => {
  const { classes, stages, trouble } = JSON.parse(readFileSync(new URL("../../../../contracts/vectors/rejection.json", import.meta.url), "utf8")) as { classes: Class[]; stages: Stage[]; trouble: { class: Class; says_nothing: boolean }[] };
  assert.deepEqual(trouble.map((of) => of.class), classes);
  for (const { class: kind, says_nothing: isTrouble } of trouble) {
    for (const stage of stages) assert.equal(saysNothing({ class: kind, stage }), isTrouble && stage !== "handler", `${kind} at ${stage}`);
  }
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

test("what had the keyboard as the kernel's bar asked has it again once the page does, and takes it from nothing that has it by then", async () => {
  const { kernel, heard } = ported();
  keepsFocus();
  const [field, other] = [new Page("textarea"), new Page("input")];
  document.body.append(...([field, other] as unknown as Node[]));
  const has = () => (document.activeElement as unknown as Page).tagName;
  const moment = () => new Promise<void>((resolve) => setTimeout(resolve, 1));
  let id = 0;
  /** The bar asks: it has the keyboard. */
  const asks = (run: () => Promise<unknown>) => {
    field.focus();
    const answer = run().catch(() => {});
    id++;
    isTaken();
    return answer;
  };
  const answers = async (answer: Promise<unknown>, ok: Json) => {
    heard({ t: "ret", id, ok });
    await answer;
    await moment();
  };
  const each: [run: () => Promise<unknown>, ok: Json][] = [
    [() => kernel.copy("text"), { copied: {} }],
    [() => kernel.openLink("https://a.example/"), { cancelled: {} }],
    [() => kernel.pick({ accept: [], many: false }), { picked: [] }],
    [() => kernel.download({ kind: "file", path: "data/a" }), { saved: {} }],
  ];
  for (const [run, ok] of each) {
    await answers(asks(run), ok);
    // The page has not the focus yet, as under a card that came over the question: nothing is taken.
    assert.equal(has(), "body");
    comesToFront(true);
    assert.equal(has(), "textarea");
  }
  // The page has it already as the answer comes.
  const early = asks(() => kernel.copy("text"));
  comesToFront(true);
  await answers(early, { copied: {} });
  assert.equal(has(), "textarea");
  // Its person went elsewhere on the page meanwhile.
  for (const isBack of [false, true]) {
    const late = asks(() => kernel.copy("text"));
    comesToFront(true);
    other.focus();
    // And from there to the bar, to answer it.
    if (isBack) isTaken();
    await answers(late, { copied: {} });
    comesToFront(true);
    assert.equal(has(), "input");
  }
  // The button that asked is held back until its answer.
  const held = asks(() => kernel.copy("text").finally(() => void (field.disabled = false)));
  field.disabled = true;
  field.focus = () => void (field.disabled || Page.prototype.focus.call(field));
  comesToFront(true);
  await answers(held, { copied: {} });
  assert.equal(has(), "textarea");
});
