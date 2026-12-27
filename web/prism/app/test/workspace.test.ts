// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The workspace over a port of the kernel's: what it asks for as it opens,
// where its pages are, and what a tincture's verbs lead to.

import assert from "node:assert/strict";
import { test } from "node:test";

import type { Ground } from "../src/parts.ts";
import { People } from "../src/people.ts";
import { Threads } from "../src/threads.ts";
import { workspace } from "../src/workspace.ts";
import { reads } from "../../kernel/test/stub-roster.ts";
import { FakeKernel, refusal } from "./home.ts";
import { type Page, page, settle } from "./page.ts";

type Json = Record<string, any>;
const THREAD = "thr_01a09fee-045b-770b-b745-a62792bb8798";
const SHARED = THREAD.replace("thr_", "sth_");
const day = Math.floor(Date.now() / 86_400_000);

/** The workspace in a window `width` wide, over a kernel that answers as the stub's roster does. */
async function opened(width = 1200, answers: Record<string, unknown> = {}) {
  const body = page();
  const listeners = new Map<string, (event: Json) => void>();
  Object.assign(globalThis, { innerWidth: width, ResizeObserver: class { observe() {} disconnect() {} }, addEventListener: (type: string, run: (event: Json) => void) => void listeners.set(type, run) });
  const posted: Json[] = [];
  const threads = [{ id: THREAD, kind: "daily", day, title: "", archived: false, at: 1 }, { id: THREAD.replace("8798", "8799"), kind: "workspace", title: "Move the blog", archived: false, at: 1 }, { id: THREAD.replace("8798", "8797"), kind: "crew", member: "Ada", title: "Words", archived: false, at: 1 }];
  const port = { onmessage: (_: { data: Json }) => {}, postMessage: (message: Json) => void (posted.push(message), queueMicrotask(() => answer(message))) };
  const says = (data: Json) => port.onmessage({ data });
  let frames = 0;
  function answer({ t, id, op, args, entry }: Json): void {
    if (t === "open_frame") return says({ t: "ret", id, ok: { frame_id: `frm_${++frames}`, entry, title: "Title" } });
    if (t === "host") return says({ t: "ret", id, ok: { state: "closed" } });
    if (t !== "op") return;
    const held = op in answers ? answers[op] : { "thread.list": { threads: { threads } }, "layout.put": { written: { revision: 1 } }, "shared_thread.create": { created: { thread: SHARED } }, "shared_thread.list": { threads: { threads: [], more: false } } }[op as string] ?? reads(op, args);
    says(held ? { t: "ret", id, ok: held } : { t: "ret", id, refusal: { class: "not_found", reason: "x", message: `No ${op}.`, stage: "known" } });
  }
  workspace(port as unknown as MessagePort);
  const turns = async () => {
    for (let turn = 0; turn < 8; turn++) await settle();
  };
  await turns();
  const asked = (op: string) => posted.filter((message) => message.op === op).map(({ args }) => args);
  const reading = () => posted.filter(({ t }) => t === "sub").map(({ id, stream, args }) => ({ id, stream, args }));
  const heading = () => body.classed("page")[0]?.tagged("h1")[0]?.textContent;
  const press = async (label: string, within: Page = body) => (within.button(label).click(), turns());
  return { body, says, posted, asked, reading, heading, press, turns, listeners };
}

test("it opens on today's thread, which it finds in the list and reads from the start of what is held", async () => {
  const { body, heading, reading, posted, asked } = await opened();
  assert.equal(heading(), "Today");
  // The thread is read, and its canvas with it: who is on it at once, and what changes on it once its first page is in.
  assert.deepEqual(reading().map(({ stream, args }) => [stream, args]), [["layout.changes", {}], ["canvas.presence", { thread: THREAD }], ["thread.events", { thread: THREAD }]]);
  assert.deepEqual(asked("canvas.read"), [{ thread: THREAD }]);
  assert.equal(posted.some(({ cursor }) => cursor !== undefined), false);
  const list = body.classed("threads")[0] as Page;
  assert.deepEqual(list.tagged("button").slice(0, 3).map(({ textContent }) => textContent), ["Today", "Move the blog", "Words (Ada)"]);
  // One athanor and no roles: there is nothing to switch and nobody above another.
  assert.doesNotMatch(body.textContent, /switch|workspace|role|owner|member/i);
});

test("each page is a press away, and what one read is read no more once another is shown", async () => {
  const { body, heading, press, posted } = await opened();
  for (const [label, title] of [["Entries", "Entries"], ["Automation", "Automation"], ["Files", "Files"], ["Settings", "Credentials"], ["Threads", "Today"], ["Move the blog", "Move the blog"]] as const) {
    await press(label);
    assert.equal(heading(), title);
  }
  const current = body.tagged("button").filter((made) => made.getAttribute("aria-current") === "page").map(({ textContent }) => textContent);
  assert.deepEqual(current, ["Threads", "Move the blog"]);
  // The layout, the thread that is shown and its canvas are read, and nothing else: no canvas of a thread that was left.
  const open = new Map(posted.filter(({ t }) => t === "sub").map(({ id, stream, args }) => [id, [stream, args.thread]]));
  for (const { id } of posted.filter(({ t }) => t === "unsub")) open.delete(id);
  const shown = THREAD.replace("8798", "8799");
  assert.deepEqual([...open.values()].sort(), [["canvas.presence", shown], ["layout.changes", undefined], ["thread.events", shown]]);
});

test("that a card is open is said, with how many wait, and nothing of what it says", async () => {
  const { body, says } = await opened();
  const asking = body.classed("asking")[0] as Page;
  assert.equal(asking.hidden, true);
  says({ t: "sys_state", open: true, waiting: 2, title: "Send your key?" });
  assert.deepEqual([asking.hidden, asking.textContent], [false, "Your CYFR is asking you something. 2 more wait."]);
  says({ t: "sys_state", open: false, waiting: 0 });
  assert.equal(asking.hidden, true);
});

test("what a tincture asks for leads where it says: another tincture, a thread's canvas, a page or a file", async () => {
  const { says, press, heading, posted, turns, body } = await opened();
  await press("Open Weather Lookup");
  const verb = async (name: string, args: Json) => (says({ t: "frame_verb", frame_id: "frm_1", verb: name, args }), turns());
  const frames = () => posted.filter(({ t }) => t === "open_frame").map(({ entry, binding, subject }) => [entry, binding, subject]);
  assert.deepEqual(frames(), [["t:local.weather-lookup", "tincture", undefined]]);
  await verb("open", { ref: "t:local.board:1.0.0" });
  const run = { kind: "run", id: SHARED.replace("sth_", "run_") };
  await verb("open", { ref: "t:local.board:1.0.0", subject: run });
  const shared = { kind: "thread", id: SHARED };
  await verb("open", { ref: "t:local.canvas", subject: shared });
  assert.deepEqual(frames().slice(1), [["t:local.board", "tincture", undefined], ["t:local.board", "tincture", run], ["t:local.canvas", { shared: SHARED }, shared]]);
  await verb("settings", { page: "vault" });
  assert.equal(heading(), "Credentials");
  // The board was opened anew on its subject, and the canvas ended with its page. The tinctures beside it did not.
  assert.deepEqual(posted.filter(({ t }) => t === "close_frame").map(({ frame_id }) => frame_id), ["frm_2", "frm_4"]);
  await verb("show", { file: "notes.md" });
  assert.equal(heading(), "notes.md");
  assert.deepEqual(body.classed("app").length, 2);
});

test("a thread's canvas is the one the layout names, drawn in the page, with the way back to its messages", async () => {
  const { press, posted, heading, says, reading, turns } = await opened();
  says({ t: "ev", id: reading()[0]?.id, seq: "1", data: { revision: 1, document: { version: 4, daily: "t:local.today", workspace: "t:local.work", postures: {} } } });
  await turns();
  await press("Canvas");
  assert.deepEqual(posted.filter(({ t }) => t === "open_frame").map(({ entry, binding }) => [entry, binding]), [["t:local.today", { thread: THREAD }]]);
  assert.equal(heading(), "Title");
  await press("Messages");
  assert.deepEqual([heading(), posted.filter(({ t }) => t === "close_frame").length], ["Today", 1]);
});

test("a shared thread that is begun here stands in the one list, beside a person's own", async () => {
  const { body, press, heading, asked } = await opened();
  const list = body.classed("threads")[0] as Page;
  const [kind] = list.tagged("select") as [Page];
  kind.value = "shared";
  (list.tagged("input")[0] as Page).value = "Plans";
  await press("New thread", list);
  assert.deepEqual([asked("shared_thread.create"), heading()], [[{ title: "Plans" }], "Plans"]);
  assert.ok(list.button("Plans").getAttribute("aria-current"));
  assert.ok(list.button("Move the blog"));
});

test("a thread someone else shared is found in the list, by its title or by who else is in it, and one that is put away among those", async () => {
  const sits = (nth: number, more: Json) => ({ thread: SHARED.replace(/.$/, String(nth)), kind: "group", archived: false, aqua_listens: true, ...more });
  const threads = [sits(1, { title: "Garden" }), sits(2, { kind: "pair", with: { person: "usr_01a09fee-045b-770b-b745-a62792bb8790", account: "bob.example" } }), sits(3, { title: "Attic", archived: true })];
  const { body, press, heading, asked } = await opened(1200, { "shared_thread.list": { threads: { threads, more: false } } });
  const list = body.classed("threads")[0] as Page;
  const labels = () => list.tagged("button").map(({ textContent }) => textContent);
  assert.deepEqual(["Garden", "bob.example", "Attic"].map((label) => labels().includes(label)), [true, true, false]);
  assert.ok(asked("shared_thread.list").every((args) => Object.keys(args).length === 0));
  await press("Garden", list);
  assert.equal(heading(), "Garden");
  await press("Show those put away", list);
  assert.deepEqual(["bob.example", "Attic"].map((label) => labels().includes(label)), [false, true]);
});

test("a person's own threads are listed though those they share cannot be read", async () => {
  const { body } = await opened(1200, { "shared_thread.list": undefined });
  const list = body.classed("threads")[0] as Page;
  assert.ok(list.button("Move the blog"));
  assert.equal(list.classed("trouble")[0]?.textContent, "No shared_thread.list.");
});

test("in a hand the list of threads lies over the page while it is wanted, and hides the frame it covers", async () => {
  const { body, press, posted, listeners } = await opened(400);
  const list = body.classed("threads")[0] as Page;
  list.rect = { x: 0, y: 0, width: 300, height: 700 };
  await press("Canvas");
  (body.classed("slot")[0] as Page).rect = { x: 0, y: 0, width: 400, height: 700 };
  await press("All threads");
  const placed = () => posted.filter(({ t }) => t === "place_frame").at(-1);
  assert.deepEqual([list.classList.contains("open"), placed()?.visible, placed()?.covered, placed()?.posture], [true, false, [{ x: 0, y: 0, width: 300, height: 700 }], "hand"]);
  listeners.get("keydown")?.({ key: "Escape" });
  assert.deepEqual([list.classList.contains("open"), placed()?.visible, placed()?.covered], [false, true, []]);
});

test("a screen that turns out to be a desk draws what a desk has open, and one of the same posture opens nothing anew", async () => {
  // A frame has no width until it is laid out, and the layout may be there before.
  const { body, says, reading, posted, turns, listeners } = await opened(0);
  const placed = [{ tincture: "t:local.board", placement: "tile", side: "right", share: 4000, order: 0, minimised: false }];
  says({ t: "ev", id: reading()[0]?.id, seq: "1", data: { revision: 1, document: { version: 4, daily: "t:local.canvas", workspace: "t:local.canvas", postures: { desk: { tinctures: placed } } } } });
  await turns();
  const opens = () => posted.filter(({ t }) => t === "open_frame").map(({ entry }) => entry);
  assert.deepEqual([opens(), body.classed("app").length], [[], 0]);
  const resize = async (innerWidth: number) => (Object.assign(globalThis, { innerWidth }), listeners.get("resize")?.({}), turns());
  await resize(1280);
  await resize(1000);
  assert.deepEqual([opens(), body.classed("app").length], [["t:local.board"], 1]);
  // In a hand, what only the desk has is on no screen.
  await resize(400);
  assert.deepEqual([body.classed("app").length, posted.filter(({ t }) => t === "close_frame").length], [0, 1]);
});

test("the shared threads of a list that was read again since say nothing over the later one, nor does its own refusal", async () => {
  for (const late of ["shared_thread.list", "thread.list"]) {
    const waits: ((refusal: Error) => void)[] = [];
    page();
    const kernel = new FakeKernel({ "thread.list": { threads: { threads: [] } }, "shared_thread.list": { threads: { threads: [], more: false } } });
    const settled = kernel.answers[late];
    kernel.answers[late] = () => new Promise((_, no) => void waits.push(no));
    const threads = new Threads({ kernel: kernel.as, people: new People(kernel.as) } as unknown as Ground, () => {});
    const first = threads.read();
    kernel.answers[late] = settled;
    await threads.read();
    waits[0]?.(refusal("busy", "Busy."));
    await first;
    assert.equal((threads.element as unknown as Page).classed("trouble")[0]?.textContent, "", late);
  }
});

test("a home that lists no threads leaves today's to be said in, and says what it could not read", async () => {
  const { body, asked, heading, reading, press } = await opened(1200, { "thread.list": undefined, "message.send": { sent: { message: "m", seq: 1, thread: THREAD } } });
  assert.deepEqual([heading(), (body.classed("threads")[0] as Page).classed("trouble")[0]?.textContent, reading().length], ["Today", "No thread.list.", 1]);
  (body.tagged("textarea")[0] as Page).value = "hello";
  await press("Send");
  assert.deepEqual([asked("message.send"), reading().at(-1)?.args], [[{ body: "hello" }], { thread: THREAD }]);
});
