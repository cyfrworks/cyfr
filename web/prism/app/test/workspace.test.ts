// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The workspace over the browser transport: its pages, thread panes, and
// what it shows as its home changes.

import assert from "node:assert/strict";
import { checkedCall } from "../../test/checked-calls.ts";
import { test } from "node:test";

import { type Home, portTransport } from "../src/bridge.ts";
import type { Ground } from "../src/parts.ts";
import { People } from "../src/people.ts";
import { Threads } from "../src/threads.ts";
import { workspace } from "../src/workspace.ts";
import { ME, OTHER_PERSON, reads } from "../../kernel/test/stub-roster.ts";
import { FakeKernel, refusal } from "./home.ts";
import { later } from "./canvas.ts";
import { type Page, happens, page, settle } from "./page.ts";

type Json = Record<string, any>;
const THREAD = "thr_01a09fee-045b-770b-b745-a62792bb8798";
const SHARED = THREAD.replace("thr_", "sth_");
const day = Math.floor(Date.now() / 86_400_000);

/** The workspace in a window `width` wide, over a kernel that answers as the stub's roster does. */
async function opened(width = 1200, answers: Record<string, unknown> = {}, draft?: string) {
  const body = page();
  Object.assign(globalThis, { innerWidth: width, ResizeObserver: class { observe() {} disconnect() {} } });
  const posted: Json[] = [];
  const threads = [{ id: THREAD, kind: "daily", day, title: "", archived: false, at: 1 }, { id: THREAD.replace("8798", "8799"), kind: "workspace", title: "Move the blog", archived: false, at: 1 }, { id: THREAD.replace("8798", "8797"), kind: "crew", member: "Ada", title: "Words", archived: false, at: 1 }];
  let epoch = 1;
  let keptDraft = draft;
  const port = {
    onmessage: null as ((event: MessageEvent) => void) | null,
    start() {},
    postMessage({ epoch: sentUnder, msg }: Json) {
      assert.equal(sentUnder, epoch);
      posted.push(msg);
      queueMicrotask(() => void answer(sentUnder, msg));
    },
  };
  const tells = (data: Json) => port.onmessage?.({ data } as MessageEvent);
  const says = (msg: Json) => tells({ epoch, msg });
  const home = (state: Home["state"], more: { epoch?: number; draft?: string; activation?: string } = {}) => {
    epoch = more.epoch ?? epoch;
    tells({ t: "home", home: { origin: "https://home.example", name: "Home", epoch, activation: more.activation ?? "act_1", state }, draft: more.draft });
  };
  const defaults: Record<string, unknown> = {
    "thread.list": { threads: { threads } },
    "shared_thread.create": { created: { thread: SHARED } },
    "shared_thread.list": { threads: { threads: [], more: false } },
    "canvas.read": { canvas: { revision: 0, nodes: [], assets: [] } },
  };
  async function answer(under: number, { t, id, op, args, draft, thread, blob }: Json): Promise<void> {
    if (t === "host") return says({ t: "ret", id, ok: { state: "closed" } });
    if (t === "draft") keptDraft = draft;
    if (t === "asset") {
      const why = checkedCall("canvas.asset", { thread, blob });
      const refusal = why
        ? { class: "invalid_argument", reason: "malformed_arguments", message: why, stage: "shaped" }
        : { class: "not_found", reason: "not_found", message: "There is no such asset here.", stage: "handler" };
      return tells({ epoch: under, msg: { t: "ret", id, refusal } });
    }
    if (t !== "op") return;
    const why = checkedCall(op, args);
    if (why) return tells({ epoch: under, msg: { t: "ret", id, refusal: { class: "invalid_argument", reason: "malformed_arguments", message: why, stage: "shaped" } } });
    const held = op in answers ? await answers[op] : defaults[op] ?? reads(op, args);
    const msg = held ? { t: "ret", id, ok: held } : { t: "ret", id, refusal: { class: "not_found", reason: "x", message: `No ${op}.`, stage: "known" } };
    tells({ epoch: under, msg });
  }
  workspace(portTransport(port));
  home("live", draft === undefined ? {} : { draft });
  const turns = async () => {
    for (let turn = 0; turn < 8; turn++) await settle();
  };
  await turns();
  const asked = (op: string) => posted.filter((message) => message.op === op).map(({ args }) => args);
  const reading = () => posted.filter(({ t }) => t === "sub").map(({ id, stream, args }) => ({ id, stream, args }));
  const heading = () => body.classed("page")[0]?.tagged("h1")[0]?.textContent;
  const press = async (label: string, within: Page = body) => (within.button(label).click(), turns());
  return { body, says, tells, home, posted, asked, reading, heading, press, turns, draft: () => keptDraft };
}

test("it opens on today's thread, which it finds in the list and reads from the start of what is held", async () => {
  const { body, heading, reading, posted, asked } = await opened();
  assert.equal(heading(), "Today");
  // The thread is read, and its canvas with it: who is on it at once, and what changes on it once its first page is in.
  assert.deepEqual(reading().map(({ stream, args }) => [stream, args]), [["cards.changes", { thread: THREAD }], ["canvas.presence", { thread: THREAD }], ["thread.events", { thread: THREAD }], ["canvas.changes", { thread: THREAD }]]);
  assert.deepEqual(asked("canvas.read"), [{ thread: THREAD }]);
  assert.equal(posted.find(({ stream }) => stream === "thread.events")?.cursor, undefined);
  const list = body.classed("threads")[0] as Page;
  assert.deepEqual(list.tagged("button").slice(0, 3).map(({ textContent }) => textContent), ["Today", "Move the blog", "Words (Ada)"]);
  // One athanor and no roles: there is nothing to switch and nobody above another.
  assert.ok(list.tagged("h2").some(({ textContent }) => textContent === "Your threads"));
  assert.doesNotMatch(body.textContent, /switch|workspace|role|owner|member/i);
});

test("nothing is drawn as anybody's until the home says who its person is: that it did not is shown, and it is asked again once in reach or when the person asks", async () => {
  const answers: Record<string, unknown> = { "athanor.get": undefined };
  const { body, heading, home, asked, turns, press } = await opened(1200, answers);
  const [main, strip] = [body.classed("page")[0] as Page, body.classed("strip")[0] as Page];
  assert.equal(heading(), undefined);
  assert.equal(main.classed("trouble")[0]?.textContent, "No athanor.get.");
  // Nothing in the strip is pressed for nobody: no thread is begun, and none read.
  assert.equal(strip.inert, true);
  assert.deepEqual([asked("athanor.get").length, asked("thread.list"), asked("shared_thread.list")], [1, [], []]);
  home("lost");
  home("live");
  await turns();
  assert.deepEqual([asked("athanor.get").length, heading()], [2, undefined]);
  delete answers["athanor.get"];
  await press("Try again", main);
  assert.deepEqual([asked("athanor.get").length, heading(), strip.inert], [3, "Today", false]);
  assert.doesNotMatch(main.textContent, /No athanor\.get|did not say who you are/);
});

test("the workspace opens once, when it is known who is there: names that come after change no page and lose nothing typed", async () => {
  let comes!: (roster: Json) => void;
  const roster = new Promise<Json>((resolve) => (comes = resolve));
  const { body, press, heading, turns } = await opened(1200, { "shared_thread.everyone": roster });
  assert.equal(heading(), "Today");
  await press("Move the blog");
  const typed = body.tagged("textarea")[0] as Page;
  typed.value = "half a thought";
  comes({ everyone: { people: [{ person: "usr_01a09fee-045b-770b-b745-a62792bb8790", name: "bob" }], more: false } });
  await turns();
  assert.deepEqual([heading(), body.tagged("textarea")[0], typed.value], ["Move the blog", typed, "half a thought"]);
});

test("each page is a press away, and what one read is read no more once another is shown", async () => {
  const { body, heading, press, posted } = await opened();
  for (const [label, title] of [["Entries", "Entries"], ["Automation", "Automation"], ["Files", "Files"], ["Settings", "Credentials"], ["Threads", "Today"], ["Move the blog", "Move the blog"]] as const) {
    await press(label);
    assert.equal(heading(), title);
  }
  const current = body.tagged("button").filter((made) => made.getAttribute("aria-current") === "page").map(({ textContent }) => textContent);
  // The strip has the threads over the pages.
  assert.deepEqual(current, ["Move the blog", "Threads"]);
  // Only the current thread and its canvas still have open readings.
  const open = new Map(posted.filter(({ t }) => t === "sub").map(({ id, stream, args }) => [id, [stream, args.thread]]));
  for (const { id } of posted.filter(({ t }) => t === "unsub")) open.delete(id);
  const shown = THREAD.replace("8798", "8799");
  assert.deepEqual([...open.values()].sort(), [["canvas.changes", shown], ["canvas.presence", shown], ["cards.changes", shown], ["thread.events", shown]]);
});

test("that a card is open is said, with how many wait, and nothing of what it says", async () => {
  const { body, tells } = await opened();
  const asking = body.classed("asking")[0] as Page;
  assert.equal(asking.hidden, true);
  tells({ t: "sys_state", open: true, waiting: 0 });
  assert.deepEqual([asking.hidden, asking.textContent], [false, "A CYFR panel is open."]);
  tells({ t: "sys_state", open: true, waiting: 1, title: "Send your key?" });
  assert.deepEqual([asking.hidden, asking.textContent], [false, "Your CYFR is asking you something."]);
  tells({ t: "sys_state", open: true, waiting: 2, title: "Send your key?" });
  assert.deepEqual([asking.hidden, asking.textContent], [false, "Your CYFR is asking you something. 2 cards waiting."]);
  tells({ t: "sys_state", open: false, waiting: 0 });
  assert.equal(asking.hidden, true);
});

test("the declarative canvas goes read-only when the host says the home is lost and recovers when it is live", async () => {
  const { body, home, says, reading, turns, asked } = await opened();
  const canvas = body.classed("cv")[0] as Page;
  const status = body.classed("home-status")[0] as Page;
  assert.equal(body.classed("home-name")[0]?.textContent, "Home");
  const banner = () => canvas.classed("cv-standing")[0]?.textContent;
  const readonly = () => canvas.classList.contains("cv-readonly");
  assert.deepEqual([status.textContent, readonly(), banner()], ["Live", false, ""]);
  assert.equal(status.getAttribute("title"), "Live · Home");
  home("lost");
  // It may be of the very same version: what does not fit is said, and no version.
  home("mismatch");
  assert.equal(status.textContent, "Not compatible");
  home("lost");
  assert.deepEqual([status.textContent, readonly(), banner()], ["Out of reach", true, "Out of reach. What you see is as it was."]);
  home("live");
  assert.deepEqual([readonly(), banner(), asked("canvas.read").length], [false, "", 1]);

  const changes = reading().find(({ stream }) => stream === "canvas.changes");
  says({ t: "end", id: changes?.id, reason: "session" });
  assert.equal(readonly(), true);
  home("locked");
  assert.equal(status.textContent, "Locked");
  home("live");
  await turns();
  assert.deepEqual([readonly(), banner(), asked("canvas.read").length], [false, "", 2]);
});

test("thread.events is subscribed again when a session reconnects", async () => {
  const { body, home, reading, says, turns } = await opened();
  const stream = () => reading().filter(({ stream }) => stream === "thread.events").at(-1)?.id;
  const first = stream();
  const message = (id: number | undefined, body: string) => says({ t: "ev", id, seq: "1", data: { message: { at: 1, author: { aqua: "per_1" }, body, id: "m1" } } });
  message(first, "earlier answer");
  assert.match(body.textContent, /earlier answer/);
  says({ t: "end", id: first, reason: "session" });
  home("lost");
  home("live", { epoch: 2 });
  await turns();
  assert.notEqual(stream(), first);
  message(stream(), "answer after reconnect");
  assert.match(body.textContent, /answer after reconnect/);
  assert.doesNotMatch(body.textContent, /earlier answer/);
});

test("activation changes restart thread.events once when the new home is live", async () => {
  const { home, reading, posted, says, turns } = await opened();
  const first = reading().find(({ stream }) => stream === "thread.events")?.id;
  assert.ok(first);
  const from = posted.length;
  home("lost");
  says({ t: "end", id: first, reason: "activation_changed" });
  await turns();
  assert.equal(reading().filter(({ stream }) => stream === "thread.events").length, 1);

  home("live", { activation: "act_2" });
  await turns();
  const ids = reading().filter(({ stream }) => stream === "thread.events").map(({ id }) => id);
  assert.equal(ids.length, 2);
  assert.deepEqual(posted.slice(from).filter(({ id }) => ids.includes(id)).map(({ t, id }) => [t, id]), [["sub", ids[1]]]);
});

test("the files page and composer both ask the host to pick local files", async () => {
  const { body, posted, press } = await opened();
  await press("Attach files");
  await press("Files");
  await press("Put files here");
  assert.equal(body.tagged("input").some((input) => input.getAttribute("type") === "file"), false);
  assert.deepEqual(posted.filter(({ act }) => act === "pick").map(({ t, arg }) => ({ t, arg })), [
    { t: "host", arg: { accept: [], many: true } },
    { t: "host", arg: { accept: [], many: true } },
  ]);
});

/** What the host holds: today's words, or those of the threads they are written in. */
const held = (...of: [thread: string, text: string, aside?: boolean][]) => JSON.stringify(of.map(([thread, text, aside = false]) => [thread, text, aside]));

test("the composer restores the host draft, writes edits and clears a sent draft", async () => {
  const answers = { "message.send": { sent: { message: "m1", seq: 1, thread: THREAD } } };
  const { body, home, posted, press, asked } = await opened(1200, answers, held([THREAD, "from the host"]));
  const composer = body.classed("composer")[0]?.tagged("textarea")[0] as Page;
  assert.equal(composer.value, "from the host");
  composer.value = "a longer draft";
  composer.dispatch("input");
  const drafts = () => posted.filter(({ t }) => t === "draft").map(({ draft }) => draft);
  assert.deepEqual(drafts(), [held([THREAD, "a longer draft"])]);
  home("live", { draft: held([THREAD, "an old draft"]) });
  assert.equal(composer.value, "a longer draft");
  await press("Send");
  assert.deepEqual([composer.value, drafts().at(-1), asked("message.send")], ["", "", [{ thread: THREAD, body: "a longer draft" }]]);
});

test("an acknowledgement clears the sent draft after the composer was closed", async () => {
  const ack = later<unknown>();
  const openedHere = await opened(1200, { "message.send": ack.promise });
  const draft = openedHere.body.classed("composer")[0]?.tagged("textarea")[0] as Page;
  draft.value = "already sent";
  draft.dispatch("input");
  await openedHere.press("Send");
  await openedHere.press("Files");
  assert.equal(openedHere.heading(), "Files");
  assert.deepEqual([openedHere.draft(), openedHere.asked("message.send")], [held([THREAD, "already sent"]), [{ thread: THREAD, body: "already sent" }]]);

  ack.resolve({ sent: { message: "m1", seq: 1, thread: THREAD } });
  await openedHere.turns();
  assert.equal(openedHere.draft(), "");
  const reopened = await opened(1200, {}, openedHere.draft());
  assert.equal(reopened.body.classed("composer")[0]?.tagged("textarea")[0]?.value, "");
});

test("an earlier acknowledgement preserves the draft written in a newer composer", async () => {
  const ack = later<unknown>();
  const openedHere = await opened(1200, { "message.send": ack.promise });
  const type = (text: string) => {
    const draft = openedHere.body.classed("composer")[0]?.tagged("textarea")[0] as Page;
    draft.value = text;
    draft.dispatch("input");
  };
  type("first message");
  await openedHere.press("Send");
  await openedHere.press("Files");
  await openedHere.press("Threads");
  type("written after sending");
  ack.resolve({ sent: { message: "m1", seq: 1, thread: THREAD } });
  await openedHere.turns();
  assert.equal(openedHere.draft(), held([THREAD, "written after sending"]));
  const reopened = await opened(1200, {}, openedHere.draft());
  assert.equal(reopened.body.classed("composer")[0]?.tagged("textarea")[0]?.value, "written after sending");
});

test("what is typed in a thread and not sent is there when its person comes back to it, and nowhere else, also once the page was loaded again", async () => {
  const garden = { thread: SHARED, kind: "group", title: "Garden", seated: 1, others: [], archived: false, aqua_listens: true };
  const blog = THREAD.replace("8798", "8799");
  const answers = { "shared_thread.list": { threads: { threads: [garden], more: false } }, "shared_thread.people": { people: { people: [ME], more: false } }, "shared_thread.remove": { unseated: { thread: SHARED, person: ME, open: false } }, "message.send": { sent: { message: "m1", seq: 1, thread: THREAD } } };
  const { body, press, draft, asked } = await opened(1200, answers);
  const composer = (of = body) => of.classed("composer")[0] as Page;
  const words = (of = body) => composer(of).tagged("textarea")[0] as Page;
  const alone = (of = body) => composer(of).tagged("input")[0] as Page & { checked: boolean };
  const type = (text: string) => ((words().value = text), words().dispatch("input"));
  type("for today");
  await press("Garden");
  assert.deepEqual([words().value, alone().checked], ["", false]);
  type("what do you make of Bob?");
  alone().checked = true;
  alone().dispatch("change");
  await press("Move the blog");
  assert.equal(words().value, "");
  type("the old posts");
  await press("Files");
  // Whom the words were for comes back with them: nothing that was meant for one's own Aqua is said to everyone.
  await press("Garden");
  assert.deepEqual([words().value, alone().checked, words().getAttribute("placeholder")], ["what do you make of Bob?", true, "Ask your Aqua privately"]);
  await press("Move the blog");
  assert.equal(words().value, "the old posts");
  assert.equal(draft(), held([THREAD, "for today"], [SHARED, "what do you make of Bob?", true], [blog, "the old posts"]));

  const again = await opened(1200, answers, draft());
  assert.equal(words(again.body).value, "for today");
  await again.press("Garden");
  assert.deepEqual([words(again.body).value, alone(again.body).checked], ["what do you make of Bob?", true]);
  // Sent, it is over there alone. In a thread that was left nothing is kept.
  await again.press("Send");
  assert.deepEqual([again.asked("message.send"), again.draft()], [[{ thread: SHARED, body: "what do you make of Bob?", aside: true }], held([THREAD, "for today"], [blog, "the old posts"])]);
  words(again.body).value = "bye";
  words(again.body).dispatch("input");
  const manage = again.body.classed("manage")[0] as Page;
  await again.press("Leave", manage);
  await again.press("Leave: press again", manage);
  assert.deepEqual([again.heading(), again.draft()], ["Today", held([THREAD, "for today"], [blog, "the old posts"])]);
  assert.deepEqual(asked("message.send"), []);
});

/** A shared thread two people sit in, and the parts of its composer. */
const garden = { thread: SHARED, kind: "group", title: "Garden", seated: 2, others: [OTHER_PERSON], archived: false, aqua_listens: false };
const inGarden = (): Record<string, unknown> => ({ "shared_thread.list": { threads: { threads: [garden], more: false } }, "shared_thread.people": { people: { people: [ME, OTHER_PERSON], more: false } } });
function composer({ body, turns }: Awaited<ReturnType<typeof opened>>) {
  const box = () => body.classed("composer")[0] as Page;
  const words = () => box().tagged("textarea")[0] as Page;
  const alone = () => box().tagged("input")[0] as Page & { checked: boolean };
  return {
    words,
    alone,
    type: (text: string) => ((words().value = text), words().dispatch("input")),
    aside: (is: boolean) => ((alone().checked = is), alone().dispatch("change")),
    stands: () => [words().value, alone()?.checked],
    /** Those that did not go, as they are shown. */
    unsent: () => (box().classed("unsent")[0] as Page).children.map((one) => (one as Page).textContent),
    open: async (title: string) => (body.classed("thread-link").find((link) => link.classed("thread-title")[0]?.textContent === title)?.click(), turns()),
  };
}

test("a message to one's own Aqua alone that did not go never lends its words to one for everyone, and what is written after one was sent has a mark of its own", async () => {
  const [first, second] = [later<unknown>(), later<unknown>()];
  const answers = { ...inGarden(), "message.send": first.promise };
  const at = await opened(1200, answers);
  const { words, type, aside, stands, unsent, open } = composer(at);
  await open("Garden");
  aside(true);
  type("what do you make of Bob?");
  await at.press("Send");
  // The box is clear, and for everyone, as it says.
  assert.deepEqual([stands(), words().getAttribute("placeholder"), at.body.button("Send").disabled], [["", false], "Say something to everyone here", true]);
  type("The hedge is cut.");
  first.resolve(undefined);
  await at.turns();
  assert.deepEqual([stands(), unsent()], [["The hedge is cut.", false], ["Not sent. No message.send.For your Aqua alone: what do you make of Bob?Send againDiscard"]]);
  // It lies there still when its person comes back, and goes to whom it was for.
  await open("Move the blog");
  await open("Garden");
  answers["message.send"] = second.promise;
  await at.press("Send again");
  // What is written meanwhile is for the Aqua too, and stays so once the one before it was answered.
  type("and of Eve?");
  aside(true);
  second.resolve({ sent: { message: "m1", seq: 1, thread: THREAD } });
  await at.turns();
  assert.deepEqual([at.asked("message.send"), stands(), unsent()], [Array(2).fill({ thread: SHARED, body: "what do you make of Bob?", aside: true }), ["and of Eve?", true], []]);
});

test("a thread that is opened again before a message was answered shows that it is on its way, and what became of it", async () => {
  for (const goes of [false, true]) {
    const answered = later<unknown>();
    const at = await opened(1200, { ...inGarden(), "message.send": answered.promise });
    const { type, aside, stands, unsent, open } = composer(at);
    await open("Garden");
    aside(true);
    type("cannot send");
    await at.press("Send");
    await open("Move the blog");
    await open("Garden");
    assert.deepEqual([stands(), unsent(), at.body.button("Send").disabled], [["", false], ["On its way: cannot send"], true]);
    answered.resolve(goes ? { sent: { message: "m1", seq: 1, thread: THREAD } } : undefined);
    await at.turns();
    assert.deepEqual([stands(), unsent()], [goes ? ["", false] : ["cannot send", true], []]);
    assert.equal(at.body.classed("talk")[0]?.textContent.includes("No message.send."), !goes);
    assert.equal(at.body.classed("turn")[0]?.textContent.startsWith("Said to your Aqua alone"), goes);
  }
});

test("what was written in the thread of one day is that day's, and today's begins with nothing", async (t) => {
  const answers: Record<string, unknown> = {};
  const at = await opened(1200, answers);
  const { type, stands, open } = composer(at);
  type("for that day");
  await open("Move the blog");
  const held = at.draft();
  const next = THREAD.replace("8798", "8796");
  t.mock.method(Date, "now", () => (day + 1) * 86_400_000 + 1000);
  answers["thread.list"] = { threads: { threads: [{ id: next, kind: "daily", day: day + 1, title: "", archived: false, at: 1 }, { id: THREAD, kind: "daily", day, title: "", archived: false, at: 1 }] } };
  await at.press("Show those put away");
  await at.press("Show those in use");
  await open("Today");
  assert.equal(stands()[0], "");
  // Another application that is given what the host held has it with that day too.
  assert.equal(composer(await opened(1200, answers, held)).stands()[0], "");
});

test("what was written before the first word of a day, in no thread yet, is there the next day where none came of it", async (t) => {
  const answers: Record<string, unknown> = { "thread.list": { threads: { threads: [] } } };
  const at = await opened(1200, answers);
  composer(at).type("half a thought");
  await at.press("Files");
  t.mock.method(Date, "now", () => (day + 1) * 86_400_000 + 1000);
  await at.press("Show those put away");
  await at.press("Show those in use");
  await at.press("Threads");
  assert.equal(composer(at).stands()[0], "half a thought");
});

test("whoever sits in a thread no more, wherever they left it, has nothing they wrote there, also once they are let in again", async () => {
  const answers = inGarden();
  const at = await opened(1200, answers);
  const { words, type, aside, stands, open } = composer(at);
  await open("Garden");
  aside(true);
  type("while seated");
  assert.notEqual(at.draft(), "");
  answers["shared_thread.list"] = { threads: { threads: [], more: false } };
  at.says({ t: "end", id: at.reading().findLast(({ stream, args }) => stream === "thread.events" && args.thread === SHARED)?.id, reason: "revoked" });
  await at.turns();
  assert.deepEqual([stands(), words().disabled, at.draft()], [["", false], true, ""]);
  await open("Today");
  Object.assign(answers, inGarden());
  await at.press("Show those put away");
  await at.press("Show those in use");
  await open("Garden");
  assert.deepEqual([stands(), words().disabled], [["", false], false]);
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

test("a thread is begun with whoever is chosen by name: several who are seated as it is made, or one alone", async () => {
  const [bob, eve] = ["usr_01a09fee-045b-770b-b745-a62792bb8790", "usr_01a09fee-045b-770b-b745-a62792bb8791"];
  const paired = SHARED.replace(/.$/, "9");
  const answers: Record<string, unknown> = {
    "shared_thread.everyone": { everyone: { people: [{ person: ME, name: "me" }, { person: bob, name: "bob" }, { person: eve, name: "eve" }], more: false } },
    "shared_thread.pair": { paired: { thread: paired } },
  };
  const { body, press, heading, asked, turns } = await opened(1200, answers);
  const list = body.classed("threads")[0] as Page;
  const folded = list.classed("new-thread")[0] as Page & { open: boolean };
  folded.open = true;
  folded.dispatch("toggle");
  await turns();
  const kind = folded.tagged("select")[0] as Page;
  const chooses = (label: string) => folded.tagged("select").find((made) => made.getAttribute("aria-label") === label) as Page;
  const picks = (from: Page, value: string) => ((from.value = value), from.dispatch("change"));
  picks(kind, "shared");
  (folded.tagged("input")[0] as Page).value = "Plans";
  const seats = chooses("People to seat");
  assert.deepEqual(seats.tagged("option").map((option) => option.textContent), ["Choose one", "@bob", "@eve"]);
  for (const person of [bob, eve, eve]) picks(seats, person);
  const taken = () => (folded.classed("chosen")[0] as Page).tagged("button").map((made) => made.textContent);
  assert.deepEqual([taken(), seats.value], [["@bob ×", "@eve ×"], ""]);
  folded.button("@bob ×").click();
  assert.deepEqual(taken(), ["@eve ×"]);
  picks(seats, bob);
  await press("New thread", folded);
  assert.deepEqual([asked("shared_thread.create"), heading(), taken()], [[{ title: "Plans", people: [eve, bob] }], "Plans", []]);
  assert.ok(list.button("PlansWith @eve, @bob"));

  // With one person: nobody is asked for until someone is chosen.
  picks(kind, "pair");
  await press("New thread", folded);
  assert.deepEqual([asked("shared_thread.pair"), folded.classed("trouble")[0]?.textContent], [[], "Choose who it is with first."]);
  picks(chooses("With whom"), bob);
  answers["shared_thread.list"] = { threads: { threads: [{ thread: paired, kind: "pair", others: [bob], seated: 2, archived: true, aqua_listens: true }], more: false } };
  await press("New thread", folded);
  assert.deepEqual([asked("shared_thread.pair"), heading()], [[{ person: bob }], "@bob"]);
  // The two had one already, and it is shown as its person keeps it.
  assert.ok((body.classed("manage")[0] as Page).button("Bring back"));
  assert.doesNotMatch(list.textContent, /usr_/);
});

test("a thread someone else shared is found in the list, by its title or by who else is in it, and one that is put away among those", async () => {
  const sits = (nth: number, more: Json) => ({ thread: SHARED.replace(/.$/, String(nth)), kind: "group", seated: 1, others: [], archived: false, aqua_listens: true, ...more });
  const bob = "usr_01a09fee-045b-770b-b745-a62792bb8790";
  const threads = [sits(1, { title: "Garden" }), sits(2, { kind: "pair", seated: 2, others: [bob] }), sits(3, { title: "Attic", archived: true }), sits(4, { title: "@bob" }), sits(5, { kind: "pair", title: "Plans", seated: 2, others: [bob] }), sits(6, { title: "Week", seated: 4, others: [bob] }), sits(7, { title: "@bob", seated: 2, others: [bob] })];
  const { body, press, heading, asked } = await opened(1200, { "shared_thread.list": { threads: { threads, more: false } }, "shared_thread.everyone": { everyone: { people: [{ person: bob, name: "bob" }], more: false } } });
  const list = body.classed("threads")[0] as Page;
  const labels = () => list.tagged("button").map(({ textContent }) => textContent);
  // Whoever a pair is with is called by their name, and never by their account.
  assert.deepEqual(["Garden", "@bob", "Attic"].map((label) => labels().includes(label)), [true, true, false]);
  assert.doesNotMatch(list.textContent, /per_|usr_/);
  // A title somebody wrote is never taken for a person: a group that is titled as the pair is called is drawn as a group, and a pair with a title still says whom it is with.
  const drawn = (label: string) => list.tagged("button").filter(({ textContent }) => textContent === label).map((made) => made.getAttribute("class")).sort();
  assert.deepEqual([drawn("@bob"), drawn("PlansWith @bob")], [["thread-link", "thread-link pair"], ["thread-link pair"]]);
  // A group says who else sits there, and how many more it leaves out: two of one title are told apart.
  assert.deepEqual(drawn("WeekWith @bob and 2 more"), ["thread-link"]);
  // Also where its title is somebody's name: who sits there is said beside it all the same.
  assert.deepEqual(drawn("@bobWith @bob"), ["thread-link"]);
  assert.ok(asked("shared_thread.list").every((args) => Object.keys(args).length === 0));
  await press("Garden", list);
  assert.equal(heading(), "Garden");
  await press("Show those put away", list);
  assert.deepEqual(["@bob", "Attic"].map((label) => labels().includes(label)), [false, true]);
});

test("a thread that was put away is called by its title, brought back where it is open, and then stands among those in use", async () => {
  const own = THREAD.replace("8798", "8799");
  const attic: Json = { thread: SHARED, kind: "group", title: "Attic", seated: 1, others: [], archived: true, aqua_listens: true };
  const cellar: Json = { id: own, kind: "workspace", title: "Cellar", archived: true, at: 1 };
  const answers: Record<string, unknown> = {
    "shared_thread.list": { threads: { threads: [attic], more: false } },
    "shared_thread.update": { updated: { thread: SHARED } },
    "thread.list": { threads: { threads: [cellar] } },
    "thread.update": { updated: { thread: { ...cellar, archived: false } } },
  };
  const { body, press, heading, asked } = await opened(1200, answers);
  const list = body.classed("threads")[0] as Page;
  const labels = () => list.classed("thread-link").map(({ textContent }) => textContent);
  const manage = () => body.classed("manage")[0] as Page;
  for (const [title, op, thread] of [["Attic", "shared_thread.update", SHARED], ["Cellar", "thread.update", own]] as const) {
    await press("Show those put away", list);
    await press(title, list);
    // Whichever of the two is listed, it is there as long as it is open, and nobody is offered a title nobody gave it.
    if (title === "Attic") await press("Show those in use", list);
    assert.ok(labels().includes(title));
    assert.ok(labels().every((label) => !label.startsWith("Shared thread")));
    await press(title, list);
    assert.deepEqual([heading(), manage().tagged("input")[0]?.value], [title, title]);
    assert.throws(() => manage().button("Put away"));
    attic.archived = cellar.archived = false;
    await press("Bring back", manage());
    assert.deepEqual([asked(op), heading()], [[{ thread, archived: false }], title]);
    assert.ok(list.button("Show those put away"));
    await press("Today", list);
    assert.ok(labels().includes(title));
    // Put away again, it is in the list no more, and today's thread is open.
    await press(title, list);
    attic.archived = cellar.archived = true;
    answers["thread.list"] = { threads: { threads: [] } };
    await press("Put away", manage());
    assert.deepEqual([asked(op).at(-1), heading(), labels()], [{ thread, archived: true }, "Today", ["Today"]]);
    answers["thread.list"] = { threads: { threads: [cellar] } };
  }
});

test("a second press while a thread is being brought back asks for nothing, and leaves its person in it", async () => {
  const answered = later<unknown>();
  const attic = { thread: SHARED, kind: "group", title: "Attic", seated: 1, others: [], archived: true, aqua_listens: false };
  const { body, press, heading, asked, turns } = await opened(1200, { "shared_thread.list": { threads: { threads: [attic], more: false } }, "shared_thread.update": answered.promise });
  const list = body.classed("threads")[0] as Page;
  await press("Show those put away", list);
  await press("Attic", list);
  const manage = body.classed("manage")[0] as Page;
  const back = manage.button("Bring back");
  back.click();
  back.click();
  await turns();
  assert.deepEqual([back.disabled, back.textContent], [true, "Bring back"]);
  attic.archived = false;
  answered.resolve({ updated: { thread: SHARED } });
  await turns();
  assert.deepEqual([asked("shared_thread.update"), heading(), back.textContent, back.disabled], [[{ thread: SHARED, archived: false }], "Attic", "Put away", false]);
});

test("a change is told to whichever page of the thread is open once it is answered, and takes nobody away from where they went meanwhile", async () => {
  const answered = later<unknown>();
  const attic = { thread: SHARED, kind: "group", title: "Attic", seated: 1, others: [], archived: true, aqua_listens: false };
  const answers: Record<string, unknown> = { "shared_thread.list": { threads: { threads: [attic], more: false } }, "shared_thread.update": answered.promise };
  const { body, press, heading, asked, turns } = await opened(1200, answers);
  const list = body.classed("threads")[0] as Page;
  const manage = () => body.classed("manage")[0] as Page;
  const away = () => manage().tagged("button").find(({ textContent }) => textContent === "Put away" || textContent === "Bring back") as Page;
  await press("Show those put away", list);
  await press("Attic", list);
  await press("Bring back", manage());
  await press("Today", list);
  await press("Attic", list);
  // Its page is another one, and says that the same change is on its way.
  assert.deepEqual([away().textContent, away().disabled], ["Bring back", true]);
  attic.archived = false;
  answered.resolve({ updated: { thread: SHARED } });
  await turns();
  assert.deepEqual([heading(), away().textContent, away().disabled, asked("shared_thread.update").length], ["Attic", "Put away", false, 1]);

  const slow = later<unknown>();
  answers["shared_thread.update"] = slow.promise;
  await press("Put away", manage());
  await press("Files");
  attic.archived = true;
  slow.resolve({ updated: { thread: SHARED } });
  await turns();
  assert.equal(heading(), "Files");
});

test("whether one's Aqua listens in a shared thread is one box that shows how it stands at the home, whichever page of the thread asked, and a change that was refused is not shown as made", async () => {
  const [on, off] = [later<unknown>(), later<unknown>()];
  const answers: Record<string, unknown> = { ...inGarden(), "shared_thread.update": on.promise };
  const at = await opened(1200, answers);
  const { open } = composer(at);
  const box = () => (at.body.classed("manage")[0] as Page).tagged("input").find((made) => made.getAttribute("type") === "checkbox") as Page & { checked: boolean };
  const press = async () => {
    box().checked = !box().checked;
    box().dispatch("change");
    await at.turns();
  };
  const stands = () => [box().checked, box().disabled];
  await open("Garden");
  assert.deepEqual(stands(), [false, false]);
  await press();
  assert.deepEqual(stands(), [false, true]);
  // Its person leaves and comes back before the home answers: the box of that page is told.
  await open("Today");
  await open("Garden");
  assert.deepEqual(stands(), [false, true]);
  answers["shared_thread.list"] = { threads: { threads: [{ ...garden, aqua_listens: true }], more: false } };
  on.resolve({ updated: { thread: SHARED } });
  await at.turns();
  assert.deepEqual([stands(), at.asked("shared_thread.update")], [[true, false], [{ thread: SHARED, aqua_listens: true }]]);
  answers["shared_thread.update"] = off.promise;
  await press();
  off.resolve(undefined);
  await at.turns();
  assert.deepEqual([stands(), (at.body.classed("manage")[0] as Page).classed("trouble")[0]?.textContent], [[true, false], "No shared_thread.update."]);
});

test("whether one's Aqua listens is not said where it is not known", async () => {
  const listed = later<unknown>();
  const at = await opened(1200, { ...inGarden(), "shared_thread.list": listed.promise, "shared_thread.create": { created: { thread: SHARED } }, "shared_thread.pair": { paired: { thread: SHARED } }, "shared_thread.everyone": { everyone: { people: [{ person: ME, name: "me" }, { person: OTHER_PERSON, name: "bob" }], more: false } } });
  const folded = at.body.classed("new-thread")[0] as Page & { open: boolean };
  folded.open = true;
  folded.dispatch("toggle");
  await at.turns();
  const [kind, whom] = [folded.tagged("select")[0], folded.tagged("select").find((made) => made.getAttribute("aria-label") === "With whom")] as [Page, Page];
  kind.value = "pair";
  kind.dispatch("change");
  whom.value = OTHER_PERSON;
  whom.dispatch("change");
  await at.press("New thread", folded);
  const label = () => (at.body.classed("manage")[0] as Page).tagged("label").find(({ textContent }) => textContent.startsWith("Your Aqua listens here"));
  assert.equal(label()?.hidden, true);
  listed.resolve({ threads: { threads: [{ ...garden, kind: "pair", aqua_listens: true }], more: false } });
  await at.turns();
  assert.deepEqual([label()?.hidden, (label()?.tagged("input")[0] as Page & { checked: boolean }).checked], [false, true]);
});

test("a thread that was opened before the list was read says its title and how it stands once it is, and keeps what somebody types as its title", async () => {
  const bob = "usr_01a09fee-045b-770b-b745-a62792bb8790";
  const attic = { thread: SHARED, kind: "pair", title: "Attic", seated: 2, others: [bob], archived: true, aqua_listens: false };
  const answers: Record<string, unknown> = {
    "shared_thread.pair": { paired: { thread: SHARED } },
    "shared_thread.everyone": { everyone: { people: [{ person: ME, name: "me" }, { person: bob, name: "bob" }], more: false } },
    "shared_thread.update": { updated: { thread: SHARED } },
  };
  for (const typed of [undefined, "Loft"]) {
    const listed = later<unknown>();
    const { body, press, heading, turns, asked } = await opened(1200, { ...answers, "shared_thread.list": listed.promise });
    const folded = body.classed("new-thread")[0] as Page & { open: boolean };
    folded.open = true;
    folded.dispatch("toggle");
    await turns();
    const [kind, whom] = [folded.tagged("select")[0], folded.tagged("select").find((made) => made.getAttribute("aria-label") === "With whom")] as [Page, Page];
    kind.value = "pair";
    kind.dispatch("change");
    whom.value = bob;
    whom.dispatch("change");
    await press("New thread", folded);
    const manage = body.classed("manage")[0] as Page;
    const title = manage.tagged("input")[0] as Page;
    const button = () => manage.tagged("button").find(({ textContent }) => textContent === "Put away" || textContent === "Bring back") as Page;
    // Whether it is put away is not known: nothing can be asked of that yet.
    assert.deepEqual([heading(), title.value, button().disabled], ["@bob", "", true]);
    if (typed !== undefined) title.value = typed;
    // The list is turned meanwhile, and read anew for that: what the first reading would have said is not lost with it.
    if (typed !== undefined) await press("Show those put away", body.classed("threads")[0] as Page);
    listed.resolve({ threads: { threads: [attic], more: false } });
    await turns();
    assert.deepEqual([heading(), title.value, button().textContent, button().disabled], ["Attic", typed ?? "Attic", "Bring back", false]);
    assert.deepEqual(asked("shared_thread.update"), []);
  }
});

test("a shared thread that is open and not read yet is in the list with no part of its id, and is called by its title once it was read", async () => {
  page();
  const sits = { thread: SHARED, kind: "group", title: "Attic", seated: 1, others: [], archived: true, aqua_listens: true };
  const kernel = new FakeKernel({ "thread.list": { threads: { threads: [] } }, "shared_thread.list": { threads: { threads: [sits], more: false } } });
  const threads = new Threads({ kernel: kernel.as, people: new People(kernel.as), go() {} } as unknown as Ground, () => {});
  const links = () => (threads.element as unknown as Page).classed("thread-link").map(({ textContent }) => textContent);
  threads.show({ page: "thread", thread: SHARED });
  assert.deepEqual(links(), ["Today", "Shared thread"]);
  await threads.read();
  assert.deepEqual(links(), ["Today", "Attic"]);
  // It was put away: with another open it is not among those in use.
  threads.show({ page: "thread" });
  assert.deepEqual(links(), ["Today"]);
});

test("a person's own threads are listed though those they share cannot be read", async () => {
  const { body } = await opened(1200, { "shared_thread.list": undefined });
  const list = body.classed("threads")[0] as Page;
  assert.ok(list.button("Move the blog"));
  assert.equal(list.classed("trouble")[0]?.textContent, "No shared_thread.list.");
});

test("the drawer and canvas pane are local and send no frame or layout messages", async () => {
  const { body, press, posted, heading } = await opened(400);
  const list = body.classed("threads")[0] as Page;
  const main = body.classed("page")[0];
  assert.ok(main);
  const rail = body.classed("rail")[0] as Page;
  const drawer = body.button("All threads");
  await press("All threads");
  assert.equal(list.classList.contains("open"), true);
  assert.equal(drawer.getAttribute("aria-expanded"), "true");
  assert.equal(main.inert, true);
  assert.equal(rail.inert, false);
  assert.equal(document.activeElement, list.button("Today"));
  happens("keydown", { key: "Escape" });
  assert.equal(list.classList.contains("open"), false);
  assert.equal(drawer.getAttribute("aria-expanded"), "false");
  assert.equal(main.inert, false);
  assert.equal(document.activeElement, drawer);
  await press("All threads");
  (body.classed("drawer-shade")[0] as Page).click();
  assert.equal(document.activeElement, drawer);
  await press("All threads");
  await press("Entries", rail);
  assert.equal(heading(), "Entries");
  assert.equal(list.classList.contains("open"), false);
  assert.equal(document.activeElement, main);
  await press("Threads", rail);
  const panes = body.classed("panes")[0] as Page;
  await press("On the canvas");
  assert.equal(panes.getAttribute("data-shows"), "board");
  await press("Messages");
  assert.equal(panes.getAttribute("data-shows"), "talk");
  await press("Move the blog");
  assert.ok(body.classed("cv").length);
  assert.deepEqual(posted.filter(({ t, op, stream }) => /(?:^|_)frame(?:_|$)/.test(t) || /^(frame|layout)\./.test(op ?? stream ?? "")), []);
  assert.equal(body.tagged("button").some(({ textContent }) => textContent === "Canvas" || textContent === "Open Weather Lookup"), false);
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
  assert.deepEqual([heading(), (body.classed("threads")[0] as Page).classed("trouble")[0]?.textContent, reading().length], ["Today", "No thread.list.", 0]);
  const composer = body.tagged("textarea")[0] as Page;
  composer.value = "hello";
  composer.dispatch("input");
  await press("Send");
  assert.deepEqual([asked("message.send"), reading().find(({ stream }) => stream === "thread.events")?.args], [[{ body: "hello" }], { thread: THREAD }]);
});

test("an unread thread makes no claim about history, and a newly created thread is known empty while live", async () => {
  const listRead = later<unknown>();
  const { body, home, turns, press, reading, says } = await opened(400, { "thread.list": listRead.promise });
  const empty = () => body.classed("message-empty").find((status) => status.textContent.startsWith("No messages yet"));
  assert.equal(empty()?.hidden, true);
  assert.match(body.classed("message-empty").at(-1)?.textContent ?? "", /Messages appear here/);
  home("lost");
  assert.equal(empty()?.hidden, true);
  assert.match(body.classed("message-empty").at(-1)?.textContent ?? "", /out of reach/);
  home("live");
  listRead.resolve({ threads: { threads: [{ id: THREAD, kind: "daily", day, title: "", archived: false, at: 1 }] } });
  await turns();
  assert.equal(empty()?.hidden, true);

  const list = body.classed("threads")[0] as Page;
  const [kind] = list.tagged("select") as [Page];
  kind.value = "shared";
  (list.tagged("input")[0] as Page).value = "Plans";
  await press("New thread", list);
  assert.equal(empty()?.hidden, false);
  home("lost");
  assert.equal(empty()?.hidden, true);
  home("live");
  assert.equal(empty()?.hidden, false);
  const stream = reading().findLast(({ stream }) => stream === "thread.events");
  says({ t: "ev", id: stream?.id, seq: "1", data: { message: { id: "m1", body: "Hello", author: { person: "peer" } } } });
  await turns();
  assert.equal(empty()?.hidden, true);
  assert.match(body.classed("said")[0]?.textContent ?? "", /Hello/);
});
