// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A thread's view with its canvas: every thread draws the one its home
// has, over the application's one way out, and what a person picks out on
// it goes with their next words.

import assert from "node:assert/strict";
import { test } from "node:test";

import { Appearance } from "../src/appearance.ts";
import type { NodeView } from "../src/canvas/types.ts";
import type { Posture } from "../src/layout.ts";
import type { Ground } from "../src/parts.ts";
import { People } from "../src/people.ts";
import { type ThreadView, threadView } from "../src/thread-view.ts";
import { OTHER_PERSON, reads } from "../../kernel/test/stub-roster.ts";
import { FakeKernel } from "./home.ts";
import { type Page, happens, page, settle } from "./page.ts";

/** What a thread's page asks of the list above it, where nothing is asked. */
const update = async () => {};

type Json = Record<string, any>;
const THREAD = "thr_01a09fee-045b-770b-b745-a62792bb8798";
const SHARED = THREAD.replace("thr_", "sth_");
const FACE = `sha256:${"ab".repeat(32)}`;

/** A button somebody's Aqua drew, as a home tells it. */
const approve: NodeView = { node: "approve", order: 0, name: "Approve", rect: { x: 0, y: 0, w: 160, h: 40 }, is: { button: { label: "Approve" } }, made: 2, changed: 3, by: { person: OTHER_PERSON, through: "aqua" }, face: FACE };

/** What a thread's view stands on, over a home whose canvas holds `nodes`. */
async function ground(nodes: NodeView[], posture: Posture = "desk", more: Record<string, unknown> = {}) {
  page();
  const answers: Record<string, unknown> = { "canvas.read": { canvas: { revision: 3, nodes, assets: [] } }, "message.send": ({ thread }: Json) => ({ sent: { message: "m9", seq: 9, thread: thread ?? THREAD } }), ...more };
  const kernel = new FakeKernel(new Proxy(answers, { get: (held, op: string) => (op in held ? held[op] : (args: Json) => reads(op, args)) }));
  const people = new People(kernel.as);
  await people.know();
  await people.refresh();
  kernel.calls.length = 0;
  const made: Ground = { kernel: kernel.as, people, answers() {}, appearance: new Appearance(kernel.as), asks: { open() {}, copy() {} }, go() {}, called: "Home", writes: async () => undefined, secures() {}, handed: () => undefined, posture: () => posture, bar: true, elsewhere: () => undefined };
  /** The window is made as wide as a desk's, or as narrow as a hand's. */
  const resized = (to: Posture) => {
    posture = to;
    happens("resize");
  };
  return { ground: made, kernel, resized };
}
async function shown(view: ThreadView): Promise<Page> {
  for (let turn = 0; turn < 6; turn++) await settle();
  return view.element as unknown as Page;
}
const streams = (kernel: FakeKernel, how: "sub" | "unsub") => kernel.calls.filter(([op]) => op.startsWith(`${how} canvas.`)).map(([op, { thread }]) => [op.slice(how.length + 1), thread]);
const says = async (made: Page, words: string) => {
  const composer = made.tagged("textarea")[0] as Page;
  composer.value = words;
  composer.dispatch("input");
  made.button("Send").click();
  for (let turn = 0; turn < 6; turn++) await settle();
};

test("a shared thread draws its canvas beside what is said, and asking one's own Aqua about a control opens the composer on words to it alone, with what was asked about", async () => {
  const { ground: on, kernel } = await ground([approve]);
  const made = await shown(threadView(on, { title: "Plans", known() {}, changed() {}, update }, SHARED));
  // It is read of its home, followed from the revision its first page had, and this screen is one of those on it.
  assert.deepEqual([kernel.asked("canvas.read"), streams(kernel, "sub")], [[{ thread: SHARED }], [["canvas.presence", SHARED], ["canvas.changes", SHARED]]]);
  const board = made.classed("board")[0] as Page;
  assert.equal(board.hidden, false);
  // Who drew it and who sees it stand outside what the node itself says.
  const strip = board.classed("cv-strip")[0] as Page;
  assert.match(strip.textContent, /^Drawn by .+’s Aqua/);
  assert.match(strip.textContent, /Seen by everyone here/);
  assert.equal(board.classed("cv-content").some((content) => /Drawn by|Seen by/.test(content.textContent)), false);

  const aside = made.tagged("input").find((input) => input.getAttribute("type") === "checkbox" && input.parentElement?.classList.contains("aside")) as Page;
  const readers = () => made.classed("readers")[0]?.textContent;
  assert.equal(readers(), "Everyone in this thread reads this");
  assert.match(aside.parentElement?.textContent ?? "", /Ask my Aqua alone/);
  aside.checked = true;
  aside.dispatch("change");
  assert.equal(readers(), "Only you and your Aqua read this");
  aside.checked = false;
  aside.dispatch("change");
  assert.equal(readers(), "Everyone in this thread reads this");
  const points = made.classed("pointing")[0] as Page;
  const panes = made.classed("panes")[0] as Page;
  assert.deepEqual([aside.checked, points.hidden], [false, true]);
  const toggle = made.button("Hide messages");
  toggle.click();
  assert.equal(toggle.getAttribute("aria-expanded"), "false");
  assert.equal(panes.hasAttribute("data-canvas-wide"), true);
  assert.equal(made.button("Show messages"), toggle);
  board.button("Ask my Aqua").click();
  assert.equal(toggle.getAttribute("aria-expanded"), "true");
  assert.equal(panes.hasAttribute("data-canvas-wide"), false);
  assert.equal(document.activeElement, made.tagged("textarea")[0]);
  // Nothing is sent by it: the words are the person's to write.
  assert.deepEqual([aside.checked, points.hidden, kernel.asked("message.send"), kernel.asked("canvas.act")], [true, false, [], []]);
  assert.match(points.textContent, /^Pointing · 1 Canvas item/);
  assert.equal(readers(), "Only you and your Aqua read this");
  await says(made, "Should I approve this?");
  assert.deepEqual(kernel.asked("message.send"), [{ body: "Should I approve this?", thread: SHARED, aside: true, pointing: { revision: 3, nodes: ["approve"] } }]);
  // What is said next is said to everyone again.
  assert.equal(aside.checked, false);
  assert.equal(readers(), "Everyone in this thread reads this");
});

test("a click on the tick of a shared thread leaves the keyboard in the message, and a key's press of it leaves the keyboard at the tick", async () => {
  const { ground: on } = await ground([]);
  const made = await shown(threadView(on, { title: "Plans", known() {}, changed() {}, update }, SHARED));
  const aside = made.tagged("input").find((input) => input.getAttribute("type") === "checkbox" && input.parentElement?.classList.contains("aside")) as Page;
  const words = made.tagged("textarea")[0] as Page;
  // Some browsers give the tick the keyboard as it is clicked, and only once the click is over.
  const over = () => new Promise((resolve) => setTimeout(resolve, 5));
  const presses = async (detail: number) => {
    aside.checked = !aside.checked;
    aside.dispatch("change");
    aside.dispatch("click", { detail });
    aside.focus();
    await over();
  };
  words.value = "Half a thought";
  words.dispatch("input");
  // By a hand, on and off: what is typed next is the message, which is as it was, and its first space takes no tick away.
  for (const reads of ["Only you and your Aqua read this", "Everyone in this thread reads this"]) {
    await presses(1);
    assert.deepEqual([document.activeElement === (words as unknown), words.value, made.classed("readers")[0]?.textContent], [true, "Half a thought", reads]);
  }
  // By a key: whoever came to it by the keyboard stays, and goes on by Tab.
  await presses(0);
  assert.deepEqual([document.activeElement === (aside as unknown), aside.checked, made.classed("readers")[0]?.textContent], [true, true, "Only you and your Aqua read this"]);
  // Send takes nothing once it was pressed: a hand that pressed it has the keyboard in the message, and a key that did stays.
  const send = made.tagged("button").find(({ textContent }) => textContent === "Send") as Page;
  for (const [detail, stays] of [[1, false], [0, true]] as const) {
    words.value = "More";
    words.dispatch("input");
    send.focus();
    send.dispatch("click", { detail });
    await over();
    assert.equal(document.activeElement === (send as unknown), stays, `Send, ${detail}`);
    if (!stays) assert.equal(document.activeElement, words);
  }
});

test("at the tick itself a key that writes goes to the message, and Space, Tab, the arrows and Escape stay the tick's own", async () => {
  const { ground: on } = await ground([]);
  const made = await shown(threadView(on, { title: "Plans", known() {}, changed() {}, update }, SHARED));
  const aside = made.tagged("input").find((input) => input.getAttribute("type") === "checkbox" && input.parentElement?.classList.contains("aside")) as Page;
  const words = made.tagged("textarea")[0] as Page;
  const none = { ctrlKey: false, altKey: false, metaKey: false, isComposing: false, getModifierState: () => false };
  /** Whether the message has the keyboard once `key` was pressed at the tick. */
  const goes = (key: string, more: object = {}) => {
    aside.focus();
    aside.dispatch("keydown", { key, ...none, ...more });
    return document.activeElement === (words as unknown);
  };
  // A letter, a figure or a sign is written: the message takes the keyboard before it is, and so has it. A capital is one too.
  for (const key of ["h", "H", "7", "?", "é", "好"]) assert.equal(goes(key), true, key);
  // One that a third level of the keyboard writes, where that is Ctrl and Alt together, is written as any.
  assert.equal(goes("@", { ctrlKey: true, altKey: true, getModifierState: (name: string) => name === "AltGraph" }), true);
  // Space turns the tick. What moves or leaves writes nothing, and is the tick's own.
  for (const key of [" ", "Tab", "ArrowDown", "ArrowLeft", "Escape", "Enter", "Shift", "F5", "Backspace", "Dead", "Process"]) assert.equal(goes(key), false, key);
  // Nor does a letter that is a command, or one of something being put together.
  for (const more of [{ ctrlKey: true }, { altKey: true }, { metaKey: true }, { isComposing: true }]) assert.equal(goes("a", more), false, JSON.stringify(more));
});

test("who reads the next message is said as that changes, once for each change, and not as the thread opens or at a key", async () => {
  const { ground: on } = await ground([]);
  const made = await shown(threadView(on, { title: "Plans", known() {}, changed() {}, update }, SHARED));
  const aside = made.tagged("input").find((input) => input.getAttribute("type") === "checkbox" && input.parentElement?.classList.contains("aside")) as Page;
  const words = made.tagged("textarea")[0] as Page;
  const told = (made.classed("composer")[0] as Page).classed("unseen").find((one) => one.getAttribute("role") === "status") as Page;
  const line = () => made.classed("readers")[0]?.textContent;
  // The line stands there as the thread opens, and is the field's own description: nothing is said of what did not change.
  assert.deepEqual([line(), told.textContent], ["Everyone in this thread reads this", ""]);
  const ticks = (is: boolean) => {
    aside.checked = is;
    aside.dispatch("change");
  };
  ticks(true);
  assert.deepEqual([line(), told.textContent], ["Only you and your Aqua read this", "Only you and your Aqua read this"]);
  // What is written changes nothing of who reads, and says nothing.
  const said: string[] = [];
  const types = (text: string) => {
    words.value = text;
    words.dispatch("input");
    said.push(told.textContent);
  };
  for (const text of ["W", "Wh", "Who is"]) types(text);
  assert.deepEqual(said, Array(3).fill("Only you and your Aqua read this"));
  // Sent, it went to their Aqua alone, and the next one is for everyone again: whoever does not see the line hears so.
  made.button("Send").click();
  for (let turn = 0; turn < 6; turn++) await settle();
  assert.deepEqual([aside.checked, line(), told.textContent], [false, "Everyone in this thread reads this", "Everyone in this thread reads this"]);
});

test("Stop hands the keyboard to the message after a click by a mouse, and leaves it as it was after a finger or a key", async () => {
  const { ground: on, kernel } = await ground([], "desk", { "thread.stop": { stopped: { turn: "t" } } });
  const made = await shown(threadView(on, { known() {}, changed() {}, update }, THREAD));
  const [words, stop] = [made.tagged("textarea")[0] as Page, made.tagged("button").find(({ textContent }) => textContent === "Stop") as Page];
  const over = () => new Promise((resolve) => setTimeout(resolve, 5));
  // Whoever stops an answer on a phone wants to read it: the keyboard on the screen would come up with the message box, and cover it.
  for (const [by, detail, takes] of [["mouse", 1, true], ["touch", 1, false], ["pen", 1, true], ["mouse", 0, false]] as const) {
    stop.focus();
    stop.dispatch("pointerdown", { pointerType: by });
    stop.dispatch("click", { detail });
    await over();
    assert.equal(document.activeElement === (words as unknown), takes, `${by}, ${detail}`);
    if (!takes) assert.equal(document.activeElement, stop, `${by}, ${detail}`);
  }
  assert.equal(kernel.asked("thread.stop").length, 4);
});

test("the canvas has the whole of the room while its messages are hidden, and the way back to them stands in its bar and tells what they say", async () => {
  const { ground: on, kernel } = await ground([approve]);
  const made = await shown(threadView(on, { known() {}, changed() {}, update }, THREAD));
  const panes = made.classed("panes")[0] as Page;
  const bar = made.classed("cv-bar")[0] as Page;
  const toggle = made.button("Hide messages");
  const news = () => [toggle.getAttribute("data-news"), toggle.described];
  const tells = (data: Json, seq: number) => kernel.says(THREAD, data, seq);
  tells({ message: { id: "m1", at: 1, author: { aqua: OTHER_PERSON }, body: "Read while in sight." } }, 1);
  assert.equal(toggle.parentElement, made.classed("pane-tools")[0]);
  assert.deepEqual(news(), [null, null]);
  toggle.click();
  assert.deepEqual([bar.children[0], document.activeElement, panes.hasAttribute("data-canvas-wide")], [toggle, toggle, true]);
  assert.deepEqual(news(), [null, null], "what was read before is no news");
  tells({ turn: { id: "turn_1", state: "working" } }, 2);
  assert.deepEqual(news(), ["working", "Your Aqua is working"]);
  tells({ turn: { id: "turn_1", state: "waiting" } }, 3);
  assert.deepEqual(news(), ["waiting", "Your Aqua is waiting for your answer"]);
  tells({ message: { id: "m2", at: 2, author: { aqua: OTHER_PERSON }, body: "Said out of sight." } }, 4);
  tells({ turn: { id: "turn_1", state: "answered" } }, 5);
  assert.deepEqual(news(), ["new", "New messages"]);
  toggle.click();
  assert.deepEqual([toggle.parentElement, document.activeElement, news()], [made.classed("pane-tools")[0], toggle, [null, null]]);
});

test("that a thread's tiles are followed no more is said over its messages, and over the canvas while the messages are out of sight", async () => {
  const says = "This CYFR stopped sending the tiles in this thread. Read it again.Try again";
  for (const posture of ["desk", "hand"] as const) {
    const { ground: on, kernel } = await ground([approve], posture);
    const made = await shown(threadView(on, { known() {}, changed() {}, update }, THREAD));
    const [talk, banner] = [made.classed("talk")[0], made.classed("cv-banner")[0]] as [Page, Page];
    const said = () => [talk, banner].map((over) => over.textContent.includes(says));
    assert.deepEqual(said(), [false, false]);
    kernel.stops(`tiles.changes ${THREAD}`, "ended");
    assert.deepEqual(said(), [true, false], posture);
    made.button(posture === "desk" ? "Hide messages" : "On the canvas").click();
    assert.deepEqual(said(), [false, true], posture);
    banner.button("Try again").click();
    assert.deepEqual(said(), [false, false], posture);
    kernel.stops(`tiles.changes ${THREAD}`, "ended");
    made.button(posture === "desk" ? "Show messages" : "Messages").click();
    assert.deepEqual(said(), [true, false], posture);
  }
});

test("a window made narrower or wider brings what is said of a thread's stopped tiles to where its person sees them, whether they stopped before that or after", async () => {
  const says = "This CYFR stopped sending the tiles in this thread. Read it again.Try again";
  for (const stops of ["before", "after"] as const) {
    const { ground: on, kernel, resized } = await ground([approve]);
    const made = await shown(threadView(on, { known() {}, changed() {}, update }, THREAD));
    const [talk, banner] = [made.classed("talk")[0], made.classed("cv-banner")[0]] as [Page, Page];
    const said = () => [talk, banner].map((over) => over.textContent.includes(says));
    const stop = () => kernel.stops(`tiles.changes ${THREAD}`, "ended");
    // The messages are hidden on a desk. In a hand they are what is shown, until its person turns to the canvas.
    made.button("Hide messages").click();
    if (stops === "before") stop();
    assert.deepEqual(said(), [false, stops === "before"]);
    resized("hand");
    if (stops === "after") stop();
    assert.deepEqual(said(), [true, false], stops);
    resized("desk");
    assert.deepEqual(said(), [false, true], stops);
    // The canvas alone in a hand has the messages beside it again on a desk that shows them.
    made.button("Show messages").click();
    resized("hand");
    made.button("On the canvas").click();
    assert.deepEqual(said(), [false, true], stops);
    resized("desk");
    assert.deepEqual(said(), [true, false], stops);
    talk.button("Try again").click();
    assert.deepEqual(said(), [false, false], stops);
  }
});

test("a window made narrow shows the messages where its person is at anything there, also where the browser took the keyboard from it before it said that the window is narrow", async () => {
  const { ground: on, resized } = await ground([approve]);
  const made = await shown(threadView(on, { known() {}, changed() {}, update }, THREAD));
  const [panes, talk, board] = ["panes", "talk", "board"].map((name) => made.classed(name)[0]) as [Page, Page, Page];
  const box = talk.tagged("textarea").find((one) => one.getAttribute("aria-label") === "Message") as Page;
  const note = board.tagged("textarea")[0] as Page;
  /** On the canvas of a narrow window, and then at `at` of a wide one. */
  const goes = (at: Page) => {
    resized("hand");
    made.button("On the canvas").click();
    resized("desk");
    at.focus();
  };
  const stands = () => [panes.getAttribute("data-shows"), document.activeElement as unknown];
  for (const [at, shows] of [[box, "talk"], [made.button("Attach files"), "talk"], [note, "board"], [made.button("Fit"), "board"]] as const) {
    goes(at);
    resized("hand");
    assert.deepEqual([stands()[0], stands()[1] === (at as unknown)], [shows, true], at.says);
  }
  goes(box);
  talk.hidden = true;
  box.dispatch("focusout");
  Object.assign(document, { activeElement: document.body });
  resized("hand");
  talk.hidden = false;
  assert.deepEqual([stands()[0], stands()[1] === (box as unknown)], ["talk", true]);
  // Whoever left it by themselves is at nothing there.
  goes(box);
  box.dispatch("focusout");
  Object.assign(document, { activeElement: document.body });
  resized("hand");
  assert.deepEqual([stands()[0], stands()[1] === (document.body as unknown)], ["board", true]);
});

test("messages that a narrower window brings into sight are no news, and those said once a wider one hides them are", async () => {
  const { ground: on, kernel, resized } = await ground([approve]);
  const made = await shown(threadView(on, { known() {}, changed() {}, update }, THREAD));
  const news = () => [made.button("Show messages"), made.button("Messages")].map((way) => way.getAttribute("data-news"));
  const tells = (id: string, seq: number) => kernel.says(THREAD, { message: { id, at: seq, author: { aqua: OTHER_PERSON }, body: "Said." } }, seq);
  made.button("Hide messages").click();
  tells("m1", 1);
  assert.deepEqual(news(), ["new", "new"]);
  resized("hand");
  assert.deepEqual(news(), [null, null]);
  resized("desk");
  assert.deepEqual(news(), [null, null]);
  tells("m2", 2);
  assert.deepEqual(news(), ["new", "new"]);
});

test("the panel is laid over the canvas or beside it as its person last chose, and the next thread that opens stands the same", async () => {
  const { ground: on } = await ground([approve]);
  const open = () => shown(threadView(on, { known() {}, changed() {}, update }, THREAD));
  const stands = (made: Page) => [(made.classed("panes")[0] as Page).hasAttribute("data-pinned"), made.button("Keep beside the canvas").getAttribute("aria-pressed")];
  const first = await open();
  assert.deepEqual(stands(first), [true, "true"]);
  first.button("Keep beside the canvas").click();
  assert.deepEqual(stands(first), [false, "false"]);
  const second = await open();
  assert.deepEqual(stands(second), [false, "false"]);
  second.button("Keep beside the canvas").click();
  assert.deepEqual(stands(second), [true, "true"]);
});

test("the outline is out of the way until it is asked for, takes the keyboard as it opens, and gives it back by Escape", async () => {
  const { ground: on } = await ground([approve]);
  const made = await shown(threadView(on, { known() {}, changed() {}, update }, THREAD));
  const board = made.classed("board")[0] as Page;
  const toggle = board.button("Outline");
  const list = board.querySelector(".cv-outline ul");
  const stands = () => [board.hasAttribute("data-outlined"), toggle.getAttribute("aria-expanded"), document.activeElement];
  assert.equal(toggle.parentElement, board.classed("cv-bar")[0]);
  assert.deepEqual(stands().slice(0, 2), [false, "false"]);
  toggle.click();
  assert.deepEqual(stands(), [true, "true", list]);
  // The board's own Escape lets go of what is picked, and leaves the outline.
  board.dispatch("keydown", { key: "Escape", target: board.classed("cv-stage")[0] });
  assert.deepEqual(stands(), [true, "true", list]);
  board.dispatch("keydown", { key: "Escape", target: list });
  assert.deepEqual(stands(), [false, "false", toggle]);
});

test("in a person's own thread nothing offers to ask an Aqua, and what is picked out goes with the next words unless its person leaves it out", async () => {
  const { ground: on, kernel } = await ground([approve]);
  const made = await shown(threadView(on, { known() {}, changed() {}, update }, THREAD));
  const board = made.classed("board")[0] as Page;
  assert.match((board.classed("cv-strip")[0] as Page).textContent, /Seen by you and your Aqua/);
  assert.throws(() => board.button("Ask my Aqua"));

  // Every node is reached in the outline, by keyboard and by pointer alike.
  const row = () => (board.classed("cv-outline")[0] as Page).tagged("li")[0] as Page;
  assert.equal(row().textContent, "Approve, Button");
  const points = made.classed("pointing")[0] as Page;
  row().click();
  assert.equal(points.hidden, false);
  points.button("Leave it out").click();
  assert.equal(points.hidden, true);
  assert.equal((document.activeElement as unknown as Page).getAttribute("aria-label"), "Message");
  await says(made, "Never mind.");
  row().click();
  await says(made, "What does this do?");
  assert.deepEqual(kernel.asked("message.send"), [{ body: "Never mind.", thread: THREAD }, { body: "What does this do?", thread: THREAD, pointing: { revision: 3, nodes: ["approve"] } }]);
});

test("today's thread draws its canvas once it is known which thread it is, and a view that ended reads no canvas", async () => {
  const { ground: on, kernel } = await ground([approve]);
  const view = threadView(on, { known() {}, changed() {}, update });
  const made = await shown(view);
  const board = made.classed("board")[0] as Page;
  assert.deepEqual([board.hidden, (made.classed("tabs")[0] as Page).hidden, kernel.asked("canvas.read")], [true, true, []]);
  view.adopt(THREAD);
  await shown(view);
  assert.deepEqual([board.hidden, kernel.asked("canvas.read"), streams(kernel, "unsub")], [false, [{ thread: THREAD }], []]);
  view.end?.();
  assert.deepEqual(streams(kernel, "unsub").sort(), [["canvas.changes", THREAD], ["canvas.presence", THREAD]]);
});

test("in a hand what is said and the canvas take the screen in turn, and the canvas opens as one column of its nodes", async () => {
  const { ground: on } = await ground([approve], "hand");
  const made = await shown(threadView(on, { known() {}, changed() {}, update }, THREAD));
  const [panes, tabs] = [made.classed("panes")[0] as Page, made.classed("tabs")[0] as Page];
  const pressed = () => tabs.tagged("button").map((tab) => [tab.textContent, tab.getAttribute("aria-pressed")]);
  assert.deepEqual([panes.getAttribute("data-shows"), pressed()], ["talk", [["Messages", "true"], ["On the canvas", "false"]]]);
  tabs.button("On the canvas").click();
  assert.deepEqual([panes.getAttribute("data-shows"), pressed()], ["board", [["Messages", "false"], ["On the canvas", "true"]]]);
  const board = made.classed("board")[0] as Page;
  assert.deepEqual([(board.classed("cv-stack")[0] as Page).hidden, (board.classed("cv-stage")[0] as Page).hidden], [false, true]);
  assert.equal((board.classed("cv-stack")[0] as Page).classed("cv-button").length, 1);
});

test("an answer to words that were on their way changes nothing of the words to come: asked of one's own Aqua meanwhile, they go to it alone, with what was asked about", async () => {
  // The first words wait for their answer for as long as the test holds it.
  const waits: ((sent: Json) => void)[] = [];
  const send = ({ thread }: Json) => new Promise((resolve) => waits.push(() => resolve({ sent: { message: `m${waits.length}`, seq: 9, thread } })));
  const { ground: on, kernel } = await ground([approve], "desk", { "message.send": send });
  const made = await shown(threadView(on, { title: "Plans", known() {}, changed() {}, update }, SHARED));
  const aside = made.tagged("input").find((input) => input.parentElement?.classList.contains("aside")) as Page;
  const points = made.classed("pointing")[0] as Page;
  await says(made, "Good morning, everyone.");
  assert.deepEqual([kernel.asked("message.send"), waits.length], [[{ body: "Good morning, everyone.", thread: SHARED }], 1]);

  // While they are on their way, the person asks their own Aqua about a control.
  (made.classed("board")[0] as Page).button("Ask my Aqua").click();
  assert.deepEqual([aside.checked, points.hidden], [true, false]);
  // The earlier words are answered: that is of them, and of nothing the person chose since.
  waits[0]?.({});
  for (let turn = 0; turn < 6; turn++) await settle();
  assert.deepEqual([aside.checked, points.hidden], [true, false]);
  await says(made, "Should I approve this?");
  assert.deepEqual(kernel.asked("message.send")[1], { body: "Should I approve this?", thread: SHARED, aside: true, pointing: { revision: 3, nodes: ["approve"] } });
  waits[1]?.({});
  for (let turn = 0; turn < 6; turn++) await settle();
  // Once these are answered, with nothing chosen since, the next are for everyone again, with nothing of the canvas.
  assert.deepEqual([aside.checked, points.hidden], [false, true]);

  // The same holds of a choice the person makes by the box itself.
  await says(made, "One more thing.");
  aside.checked = true;
  aside.dispatch("change");
  waits[2]?.({});
  for (let turn = 0; turn < 6; turn++) await settle();
  assert.equal(aside.checked, true);
});

test("what was picked out goes with the words it was picked for, once: sent, it goes with no later ones until something is picked again", async () => {
  const { ground: on, kernel } = await ground([approve]);
  const made = await shown(threadView(on, { known() {}, changed() {}, update }, THREAD));
  const row = () => ((made.classed("board")[0] as Page).classed("cv-outline")[0] as Page).tagged("li")[0] as Page;
  const points = made.classed("pointing")[0] as Page;
  row().click();
  await says(made, "What does this do?");
  assert.equal(points.hidden, true);
  await says(made, "And another thing.");
  assert.deepEqual(kernel.asked("message.send"), [{ body: "What does this do?", thread: THREAD, pointing: { revision: 3, nodes: ["approve"] } }, { body: "And another thing.", thread: THREAD }]);
});

test("nothing that is on the canvas no more goes with anybody's words: a reading that begins again, and a node that is removed, take what was picked out of the composer", async () => {
  const { ground: on, kernel } = await ground([approve]);
  const made = await shown(threadView(on, { title: "Plans", known() {}, changed() {}, update }, SHARED));
  const board = made.classed("board")[0] as Page;
  const points = made.classed("pointing")[0] as Page;
  const row = () => (board.classed("cv-outline")[0] as Page).tagged("li")[0] as Page;

  // Picked from the outline, then the home says to read the canvas again.
  row().click();
  assert.equal(points.hidden, false);
  kernel.tells("canvas.changes", { reread: true });
  await shown(threadView(on, { known() {}, changed() {}, update }));
  assert.equal(points.hidden, true);
  await says(made, "After the reading began again.");
  assert.deepEqual(kernel.asked("message.send").at(-1), { body: "After the reading began again.", thread: SHARED });

  // Asked about, then the control is removed before the words are sent.
  board.button("Ask my Aqua").click();
  assert.equal(points.hidden, false);
  kernel.tells("canvas.changes", { batch: { revision: 4, by: approve.by, at: 1, nodes: [], gone: [{ node: "approve", at: 4 }], assets: [] } });
  await settle();
  assert.equal(points.hidden, true);
  await says(made, "About what is gone.");
  assert.deepEqual(kernel.asked("message.send").at(-1), { body: "About what is gone.", thread: SHARED, aside: true });

  // Another node under the same name is another node: what was picked of the one before goes with nothing.
  kernel.tells("canvas.changes", { batch: { revision: 5, by: approve.by, at: 1, nodes: [{ ...approve, made: 5, changed: 5 }], gone: [], assets: [] } });
  await settle();
  row().click();
  assert.equal(points.hidden, false);
  kernel.tells("canvas.changes", { batch: { revision: 7, by: approve.by, at: 1, nodes: [{ ...approve, made: 7, changed: 7 }], gone: [{ node: "approve", at: 6 }], assets: [] } });
  await settle();
  assert.equal(points.hidden, true);
});

test("what leaves the canvas takes away from what goes with the next words, and puts nothing there: left out or sent, what was picked stays out when one of it is removed", async () => {
  const note = (node: string, x: number): NodeView => ({ node, order: 1, rect: { x, y: 80, w: 100, h: 60 }, is: { note: { text: node } }, made: 2, changed: 2, by: approve.by });
  const gone = (node: string, at: number) => ({ batch: { revision: at, by: approve.by, at: 1, nodes: [], gone: [{ node, at }], assets: [] } });
  for (const how of ["left out", "sent", "kept"] as const) {
    const { ground: on, kernel } = await ground([approve, note("a", 0), note("b", 200)]);
    const made = await shown(threadView(on, { known() {}, changed() {}, update }, THREAD));
    const board = made.classed("board")[0] as Page;
    const points = made.classed("pointing")[0] as Page;
    // Two notes are picked out, the second with the first.
    const pick = (node: string, shiftKey: boolean) => (board.classed("cv-stage")[0] as Page).dispatch("pointerdown", { target: board.all.find((one) => one.getAttribute("data-node") === node)?.classed("cv-content")[0], shiftKey, pointerId: 1, pointerType: "mouse", button: 0, clientX: 0, clientY: 0 });
    pick("a", false);
    pick("b", true);
    assert.match(points.textContent, /2 Canvas items/);
    if (how === "left out") points.button("Leave it out").click();
    if (how === "sent") await says(made, "About these two.");
    kernel.calls.length = 0;
    // One of the two is removed by somebody else.
    kernel.tells("canvas.changes", gone("a", 4));
    await settle();
    if (how === "kept") assert.match(points.textContent, /1 Canvas item/);
    else assert.equal(points.hidden, true);
    await says(made, "And then.");
    assert.deepEqual(kernel.asked("message.send"), [how === "kept" ? { body: "And then.", thread: THREAD, pointing: { revision: 3, nodes: ["b"] } } : { body: "And then.", thread: THREAD }], how);
  }
});

test("what the home takes out of what was picked while words are on their way is no new choice: once they are answered, nothing of it goes with the next", async () => {
  const note = (node: string, x: number): NodeView => ({ node, order: 1, rect: { x, y: 80, w: 100, h: 60 }, is: { note: { text: node } }, made: 2, changed: 2, by: approve.by });
  const waits: (() => void)[] = [];
  const send = ({ thread }: Json) => new Promise((resolve) => waits.push(() => resolve({ sent: { message: "m1", seq: 9, thread } })));
  const { ground: on, kernel } = await ground([approve, note("a", 0), note("b", 200)], "desk", { "message.send": send });
  const made = await shown(threadView(on, { known() {}, changed() {}, update }, THREAD));
  const board = made.classed("board")[0] as Page;
  const points = made.classed("pointing")[0] as Page;
  const pick = (node: string, shiftKey: boolean) => (board.classed("cv-stage")[0] as Page).dispatch("pointerdown", { target: board.all.find((one) => one.getAttribute("data-node") === node)?.classed("cv-content")[0], shiftKey, pointerId: 1, pointerType: "mouse", button: 0, clientX: 0, clientY: 0 });
  pick("a", false);
  pick("b", true);
  await says(made, "About these two.");
  assert.deepEqual(kernel.asked("message.send"), [{ body: "About these two.", thread: THREAD, pointing: { revision: 3, nodes: ["b", "a"] } }]);
  // What was picked went with those words, and is no part of the next. One of the two is removed by somebody else before they are answered.
  kernel.tells("canvas.changes", { batch: { revision: 4, by: approve.by, at: 1, nodes: [], gone: [{ node: "a", at: 4 }], assets: [] } });
  await settle();
  assert.equal(points.hidden, true);
  // The answer comes: what was sent with those words goes with no later ones.
  waits[0]?.();
  for (let turn = 0; turn < 6; turn++) await settle();
  assert.equal(points.hidden, true);
  await says(made, "And then.");
  assert.deepEqual(kernel.asked("message.send")[1], { body: "And then.", thread: THREAD });
});

test("opening a shared thread out of reach does not ask for seats until it reconnects", async () => {
  const { ground: on, kernel } = await ground([]);
  const view = threadView(on, { title: "Plans", known() {}, changed() {}, update }, SHARED, false);
  const made = await shown(view);
  assert.deepEqual(kernel.asked("shared_thread.people"), []);
  assert.deepEqual(made.classed("trouble").map((alert) => alert.textContent).filter(Boolean), []);
  view.reach(true, false);
  await shown(view);
  assert.deepEqual(kernel.asked("shared_thread.people"), [{ thread: SHARED }]);
  view.reach(false, false);
  view.reach(true, false);
  await shown(view);
  assert.equal(kernel.asked("shared_thread.people").length, 2);
});
