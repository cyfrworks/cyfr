// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The canvas host: what stands beside the page and in it, against a kernel
// that opens, places and ends frames as the real one does.

import assert from "node:assert/strict";
import { test } from "node:test";

import { Desk } from "../src/desk.ts";
import type { Wanted } from "../src/frames.ts";
import { opened, placedIn } from "../src/layout.ts";
import { FakeKernel, refusal } from "./home.ts";
import { Page, page, settle } from "./page.ts";

const A = "t:local.a";
const B = "t:local.b";
const THREAD = "thr_01a09fee-045b-770b-b745-a62792bb8798";

function desk(answers: Record<string, unknown> = {}, width = 1200) {
  page();
  Object.assign(globalThis, { innerWidth: width });
  let revision = 0;
  const kernel = new FakeKernel({ "layout.put": () => ({ written: { revision: ++revision } }), ...answers });
  const [stage, main] = [new Page("div"), new Page("main")];
  Object.assign(stage, { clientWidth: width, clientHeight: 800, rect: { x: 0, y: 0, width, height: 800 } });
  const wanted: Wanted[] = [];
  const made = new Desk(kernel.as, stage as unknown as HTMLElement, main as unknown as HTMLElement, (verb) => void wanted.push(verb));
  const pane = made.pane as unknown as Page;
  /** Gives every slot the place its section was put at. */
  const measure = () => {
    for (const section of pane.classed("app")) {
      const at = (side: string) => Number.parseInt(section.style[side] ?? "0", 10);
      section.rect = { x: at("left"), y: at("top"), width: at("width"), height: at("height") };
      const slot = section.classed("slot")[0] as Page;
      slot.rect = { ...section.rect, y: section.rect.y + 40, height: section.rect.height - 40 };
    }
    made.place();
  };
  const placed = (frame: string) => kernel.frames.filter(([what, id]) => what === "place" && id === frame).at(-1)?.[2] as { rect: object; visible: boolean; posture: string; covered: object[] };
  return { kernel, made, main, pane, wanted, measure, placed, shelf: made.shelf as unknown as Page };
}
const verb = (frame_id: string, verb: string, args: object = {}) => ({ frame_id, verb, args }) as never;

test("a tincture opens once in a frame of the kernel's, is put where its slot is, and is closed with it", async () => {
  const { kernel, made, main, pane, measure, placed } = desk();
  assert.equal(pane.hidden, true);
  made.open(`${A}:0.5.0`);
  made.open(A);
  await settle();
  assert.deepEqual(kernel.frames.filter(([what]) => what === "open"), [["open", A, "tincture"]]);
  measure();
  assert.deepEqual([pane.hidden, pane.tagged("strong")[0]?.textContent, main.style.width], [false, `Title of ${A}`, "720px"]);
  assert.deepEqual(placed("frm_1"), { rect: { x: 720, y: 40, width: 480, height: 760 }, visible: true, posture: "desk", covered: [] });
  // Said once: the same place is not said again.
  const said = kernel.frames.length;
  made.place();
  assert.equal(kernel.frames.length, said);
  pane.button("Close").click();
  await settle();
  assert.deepEqual([kernel.frames.at(-1), pane.hidden, pane.children, main.style.width], [["close", "frm_1"], true, [], "1200px"]);
  assert.deepEqual(placedIn(made.layout.document, "desk"), []);
});

test("a tincture asked for on a subject opens on it, and anew on another", async () => {
  const { kernel, made, pane } = desk();
  const [lisbon, porto] = [{ kind: "file", id: "lisbon.png" }, { kind: "file", id: "porto.png" }] as const;
  const opens = () => kernel.frames.filter(([what]) => what !== "place").splice(0);
  made.open(A, lisbon);
  await settle();
  // Asked for on the same, or on nothing, it is brought back as it is.
  made.open(`${A}:0.5.0`, { ...lisbon });
  made.open(A);
  await settle();
  assert.deepEqual(opens(), [["open", A, "tincture", lisbon]]);
  made.open(A, porto);
  await settle();
  assert.deepEqual(opens().slice(1), [["close", "frm_1"], ["open", A, "tincture", porto]]);
  assert.equal(pane.classed("app").length, 1);
  // Closed, it has no subject left.
  made.close(A);
  await settle();
  made.open(A);
  await settle();
  assert.deepEqual(opens().slice(3), [["close", "frm_2"], ["open", A, "tincture"]]);
});

test("what a desk has open on a subject is open on it again when the screen is a desk again", async () => {
  const { kernel, made } = desk();
  const subject = { kind: "file", id: "lisbon.png" } as const;
  made.open(A, subject);
  await settle();
  for (const innerWidth of [400, 1200]) {
    Object.assign(globalThis, { innerWidth });
    made.resized();
    await settle();
  }
  assert.deepEqual(kernel.frames.filter(([what]) => what !== "place"), [["open", A, "tincture", subject], ["close", "frm_1"], ["open", A, "tincture", subject]]);
});

test("a frame's verbs do what they say, each to its own frame", async () => {
  const { made, pane, wanted } = desk();
  made.open(A);
  await settle();
  made.heard(verb("frm_1", "title", { title: "<b>Mine" }));
  made.heard(verb("frm_9", "title", { title: "Another's" }));
  assert.equal(pane.tagged("strong")[0]?.textContent, "<b>Mine");
  assert.equal(made.frames.get(A)?.ready, false);
  made.heard(verb("frm_1", "ready"));
  assert.equal(made.frames.get(A)?.ready, true);
  for (const [name, args] of [["open", { ref: B }], ["settings", { page: "executions" }], ["show", { file: "notes.md" }]] as const) made.heard(verb("frm_1", name, args));
  made.heard(verb("frm_9", "show", { file: "x" }));
  assert.deepEqual(wanted.map(({ verb, args }) => [verb, args]), [["open", { ref: B }], ["settings", { page: "executions" }], ["show", { file: "notes.md" }]]);
});

test("a frame that ended by itself is put out of sight, a press from being back, and nothing is asked of it", async () => {
  const { kernel, made, pane, shelf } = desk();
  made.open(A);
  await settle();
  made.heard(verb("frm_1", "close"));
  await settle();
  assert.deepEqual([pane.hidden, kernel.frames.some(([what]) => what === "close"), shelf.hidden], [true, false, false]);
  assert.equal(placedIn(made.layout.document, "desk")[0]?.minimised, true);
  shelf.button(A).click();
  await settle();
  assert.deepEqual([kernel.frames.filter(([what]) => what === "open").length, pane.hidden, shelf.hidden], [2, false, true]);
});

test("a tincture out of sight keeps its frame, which is told it is not seen", async () => {
  const { kernel, made, pane, measure, placed, shelf } = desk();
  made.open(A);
  await settle();
  measure();
  pane.button("Out of sight").click();
  await settle();
  assert.deepEqual([placed("frm_1").visible, kernel.frames.some(([what]) => what === "close")], [false, false]);
  shelf.button(`Title of ${A}`).click();
  await settle();
  measure();
  assert.equal(placed("frm_1").visible, true);
  assert.equal(kernel.frames.filter(([what]) => what === "open").length, 1);
});

test("what of the application's lies over a frame hides it, and says which part of it", async () => {
  const { made, measure, placed } = desk();
  made.open(A);
  await settle();
  measure();
  const drawer = new Page("nav");
  drawer.rect = { x: 0, y: 0, width: 800, height: 800 };
  made.cover(drawer as unknown as HTMLElement);
  assert.deepEqual([placed("frm_1").visible, placed("frm_1").covered], [false, [{ x: 0, y: 0, width: 80, height: 760 }]]);
  made.cover(undefined);
  assert.deepEqual([placed("frm_1").visible, placed("frm_1").covered], [true, []]);
});

test("a thread's canvas is opened on the thread, the person's own or a shared one, and ends with its page", async () => {
  for (const binding of [{ thread: THREAD }, { shared: THREAD.replace("thr_", "sth_") }]) {
    const { kernel, made, placed } = desk();
    const at = new Page("div");
    at.rect = { x: 10, y: 60, width: 900, height: 700 };
    let told = 0;
    const end = made.canvas("t:local.canvas", binding, at as unknown as HTMLElement, () => told++);
    await settle();
    assert.deepEqual(kernel.frames[0], ["open", "t:local.canvas", binding]);
    assert.equal(made.held(at as unknown as HTMLElement)?.state, "open");
    assert.deepEqual(placed("frm_1"), { rect: at.rect, visible: true, posture: "desk", covered: [] });
    assert.ok(told > 0);
    end();
    assert.deepEqual(kernel.frames.at(-1), ["close", "frm_1"]);
    // It names a thread, and stands in no layout.
    assert.deepEqual([kernel.asked("layout.put"), made.held(at as unknown as HTMLElement)], [[], undefined]);
  }
});

test("a frame the home does not open says why in its place, and is asked for again when its person says so", async () => {
  const { kernel, made, pane } = desk({ "frame.open": refusal("no_canvas", "This CYFR draws no thread yet.", "unavailable") });
  const at = new Page("div");
  made.canvas("t:local.canvas", { thread: THREAD }, at as unknown as HTMLElement, () => {});
  await settle();
  assert.equal(made.held(at as unknown as HTMLElement)?.trouble, "This CYFR draws no thread yet.");
  made.open(A);
  await settle();
  const trouble = pane.classed("trouble")[0] as Page;
  assert.deepEqual([trouble.hidden, trouble.textContent], [false, "This CYFR draws no thread yet. Try again"]);
  delete kernel.answers["frame.open"];
  pane.button("Try again").click();
  await settle();
  assert.deepEqual([(pane.classed("trouble")[0] as Page).hidden, made.frames.get(A)?.state], [true, "open"]);
});

test("a tincture closed before it was open is closed once it is", async () => {
  const { kernel, made } = desk();
  made.open(A);
  made.close(A);
  await settle();
  assert.deepEqual(kernel.frames, [["open", A, "tincture"], ["close", "frm_1"]]);
});

test("a screen held in a hand has an arrangement of its own, one tincture at a time", async () => {
  const { made, main, pane, measure, placed, shelf } = desk({}, 400);
  made.open(A);
  await settle();
  made.open(B);
  await settle();
  measure();
  assert.equal(main.hidden, true);
  assert.deepEqual([placed("frm_1").visible, placed("frm_2").visible, placed("frm_2").posture], [false, true, "hand"]);
  assert.deepEqual(pane.classed("app").map((section) => section.hidden), [true, false]);
  assert.equal(shelf.textContent, `Title of ${A}`);
  assert.deepEqual([placedIn(made.layout.document, "desk"), placedIn(made.layout.document, "hand").length], [[], 2]);
});

test("a window is moved and sized by its edges, and the home hears of it once it is let go", async () => {
  const { kernel, made, pane, measure } = desk();
  await made.layout.change((document) => opened(document, "desk", A));
  await settle();
  pane.button("In a window").click();
  await settle();
  measure();
  const puts = kernel.asked("layout.put").length;
  const [bar, corner] = [pane.tagged("header")[0] as Page, pane.classed("corner")[0] as Page];
  bar.dispatch("pointerdown", { clientX: 400, clientY: 130, pointerId: 1 });
  bar.dispatch("pointermove", { clientX: 520, clientY: 130 });
  assert.equal((pane.classed("app")[0] as Page).style.left, "420px");
  assert.equal(kernel.asked("layout.put").length, puts);
  bar.dispatch("pointerup");
  await settle();
  measure();
  assert.equal(kernel.asked("layout.put").length, puts + 1);
  const geometry = () => (placedIn(made.layout.document, "desk")[0] as unknown as { geometry: object }).geometry;
  assert.deepEqual(geometry(), { x: 3500, y: 1500, w: 5000, h: 6000 });
  corner.dispatch("pointerdown", { clientX: 1000, clientY: 600, pointerId: 1 });
  corner.dispatch("pointermove", { clientX: 5000, clientY: 520 });
  corner.dispatch("pointerup");
  assert.deepEqual(geometry(), { x: 3500, y: 1500, w: 10_000, h: 5000 });
});
