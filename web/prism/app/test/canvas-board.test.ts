// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A canvas on a screen: each structured node as elements at the rectangle
// its home gave it, who drew it and who sees it beside it, a press that
// never looks dead and starts nobody's Aqua by itself, an outline that
// reaches everything, a column in a hand, and 3D that is loaded only when a
// scene comes into view.

import assert from "node:assert/strict";
import { test } from "node:test";
import { setFlagsFromString } from "node:v8";
import { runInNewContext } from "node:vm";
import { fixtureDigest } from "../../test/fixture-names.ts";

import { Appearance } from "../src/appearance.ts";
import { type CanvasOptions, type CanvasView, canvasView } from "../src/canvas/board.ts";
import { HIDDEN_MS, LOSSES, RESTORE_MS, TOO_SLOW, type Frame, type Region, type Seen, type Staging, dollied, panned, turned } from "../src/canvas/viewport3d.ts";
import type { Acted, Asset, CanvasPort, Form, Kinds, NodeView, Pointing } from "../src/canvas/types.ts";
import { Tiles } from "../src/tiles.ts";
import { BLOB, FakeHome, GlbFile, SQUARE, THREAD, batch, clock, ktx2, later, model, page as paged, png, settle, view } from "./canvas.ts";
import { Card, EDGE } from "./card.ts";
import { fixtureId } from "../../test/fixture-names.ts";
import { FakeKernel, refusal } from "./home.ts";
import { Page, comesToFront, page } from "./page.ts";

const NAMES: Record<string, string> = { per_me: "You", per_ana: "Ana", per_ben: "Ben" };
const at = (x: number, y: number, w: number, h: number) => ({ rect: { x, y, w, h } });

/** What draws, as far as a test needs it: it keeps what it was asked. */
class FakeStage implements Staging {
  readonly did: [string, ...unknown[]][] = [];
  /** What a block of a compressed texture takes on this device. */
  block: Staging["block"] = 16;
  readonly edge = EDGE;
  seen: Seen = { bookmarks: [], around: { target: { x: 0, y: 0, z: 0 }, distance: 3, azimuth: 0, polar: 1, field: 45 }, moves: false, labels: [], played: [] };
  resize(width: number, height: number, ratio: number): void {
    this.did.push(["resize", width, height, ratio]);
  }
  /** Whether the next model fails to be made. */
  fails = false;
  /** What every model is drawn without. */
  missing: string[] = [];
  /** What the next press in a scene meets, when it comes. */
  casts: Promise<unknown> | undefined;
  /** Whether a scene fails to be put together. */
  breaks = false;
  /** Nodes whose avatar the host's own runtime plays. */
  readonly avatars = new Set<string>();
  /** What the next model waits for before it is made. */
  waits: Promise<unknown> | undefined;
  /** Scenes in which something plays. */
  readonly plays = new Set<string>();
  /** Whether no picture of the next model can be read. */
  unread = false;
  async model(file: { texture_bytes: number }, signal: AbortSignal): Promise<never> {
    this.did.push(["model"]);
    this.signals.push(signal);
    await this.waits;
    if (this.fails) throw new Error("no room on the graphics card");
    return { instance: () => ({}), missing: this.missing, texture_bytes: this.unread ? 0 : file.texture_bytes, dispose: () => void this.did.push(["model let go"]) } as never;
  }
  /** What calls off each model and picture that was asked for. */
  readonly signals: AbortSignal[] = [];
  /** Whether the next picture fails to be made. */
  unreadable = false;
  async picture(read: { width: number; height: number; shrink: number }, signal: AbortSignal): Promise<never> {
    this.did.push(["picture", read.width, read.height, read.shrink]);
    this.signals.push(signal);
    if (this.unreadable) throw new Error("not transcoded");
    const made = {
      keep: () => {},
      dispose: () => {
        assert.ok(![...this.live.values()].some((pictures) => pictures.has(made)), "a picture is let go of while a scene is drawn with it");
        this.did.push(["picture let go"]);
      },
    };
    return made as never;
  }
  /** What each scene is drawn with: it is on the graphics card until the scene is dropped or made anew. */
  readonly live = new Map<string, Set<unknown>>();
  set(scene: string, input: { pictures: ReadonlyMap<string, unknown>; nodes: readonly NodeView[]; skipped: ReadonlySet<string>; avatar?: unknown }): Seen {
    this.did.push(["set", scene, input.nodes.map(({ node }) => node), [...input.skipped]]);
    this.live.delete(scene);
    if (this.breaks) throw new Error("it can’t be put together");
    this.live.set(scene, new Set(input.pictures.values()));
    return { ...this.seen, moves: this.plays.has(scene), played: input.avatar ? input.nodes.flatMap(({ node }) => (this.avatars.has(node) ? [node] : [])) : [] };
  }
  drop(scene: string): void {
    this.did.push(["drop", scene]);
    this.live.delete(scene);
  }
  /** Scenes something in which cannot be drawn. */
  readonly spoiled = new Set<string>();
  /** Whether one of them stopped it: it is not to draw again until it is loaded anew. */
  isSpent = false;
  /** Where each scene was last looked at from. */
  readonly looks = new Map<string, Region["look"]>();
  frame(shown: readonly Region[]): Frame {
    for (const { scene, look } of shown) this.looks.set(scene, look);
    assert.ok(!this.isSpent, "what a scene couldn’t be drawn with draws again");
    this.did.push(["frame", shown.map(({ scene, rect }) => [scene, rect.w, rect.h])]);
    const placed: Frame["placed"] = new Map();
    for (const { scene } of shown) {
      if (this.spoiled.has(scene)) {
        this.isSpent = true;
        return { placed, failed: scene };
      }
      placed.set(scene, []);
    }
    return { placed };
  }
  cast(): never {
    return this.casts as never;
  }
  dispose(): void {
    this.did.push(["dispose"]);
  }
  release(): void {
    this.did.push(["release"]);
  }
  count(what: string): number {
    return this.did.filter(([name]) => name === what).length;
  }
}

interface Opened {
  /** Runs what waits for the next frame, which begins at `ms`. */
  run(ms: number): void;
  home: FakeHome;
  made: CanvasView;
  root: Page;
  stage: Page;
  asked: Pointing[];
  pointed: (Pointing | undefined)[];
  time: ReturnType<typeof clock>;
  drawing: FakeStage;
  loads: () => number;
  /** How the screen is held: a test turns it. */
  held: { as: "desk" | "hand" };
  /** Each picture that was drawn onto a canvas, in order: onto which, and from where to where. */
  copied: { onto: Page; from: unknown[] }[];
  /** Every word that was painted onto a canvas, in order: onto which, and where. */
  painted: { onto: Page; says: string; x: number; y: number }[];
  /** Every rectangle that was filled on a canvas, in order: on which, and from where to where across it. */
  filled: { onto: Page; x: number; w: number }[];
  /** Runs what waits for the next repaint. */
  frame(): void;
  node(id: string): Page;
}

async function canvas(nodes: NodeView[], more: { shared?: boolean; posture?: "desk" | "hand"; answers?: Record<string, unknown>; assets?: Asset[]; files?: Record<string, ArrayBuffer>; asset?: CanvasPort["asset"]; bitmap?: CanvasOptions["bitmap"]; extensions?: CanvasOptions["extensions"]; block?: Staging["block"]; loading?: Promise<unknown>; card?: Card; elsewhere?: (() => void) | undefined } = {}): Promise<Opened> {
  page();
  // A canvas here takes every call a painter makes of it, and keeps what was drawn onto it from another.
  const copied: Opened["copied"] = [];
  const painted: Opened["painted"] = [];
  const filled: Opened["filled"] = [];
  const create = document.createElement.bind(document);
  document.createElement = ((tag: string) => {
    const made = create(tag) as unknown as Page;
    const ink = new Proxy({}, { get: (_, call) => (call === "drawImage" ? (_from: unknown, ...from: unknown[]) => void copied.push({ onto: made, from }) : call === "fillText" ? (says: string, x: number, y: number) => void painted.push({ onto: made, says, x, y }) : call === "fillRect" ? (x: number, _y: number, w: number) => void filled.push({ onto: made, x, w }) : call === "measureText" ? (says: string) => ({ width: says.length * 6 }) : () => {}), set: () => true });
    if (tag === "canvas") Object.assign(made, { getContext: () => ink });
    return made;
  }) as never;
  const held = { as: more.posture ?? "desk" };
  const home = new FakeHome({ "canvas.read": paged(4, nodes, { assets: more.assets ?? [] }), "canvas.tell": { told: {} }, ...more.answers });
  if (more.asset) home.assetAnswer = more.asset;
  for (const [blob, bytes] of Object.entries(more.files ?? {})) home.files.set(blob, { media: "glb", size: bytes.byteLength, bytes });
  const frames: ((ms: number) => void)[] = [];
  const [asked, pointed]: [Pointing[], (Pointing | undefined)[]] = [[], []];
  const time = clock();
  const drawing = new FakeStage();
  drawing.block = more.block ?? 16;
  let loads = 0;
  const made = canvasView({
    port: home,
    tiles: new Tiles(home, THREAD),
    thread: THREAD,
    shared: more.shared ?? true,
    name: (person) => NAMES[person] ?? person,
    asks: { open() {}, copy() {} },
    elsewhere: () => more.elsewhere,
    posture: () => held.as,
    ...(more.bitmap ? { bitmap: more.bitmap } : {}),
    ...(more.extensions ? { extensions: more.extensions } : {}),
    askAqua: (pointing) => void asked.push(pointing),
    pointed: (pointing) => void pointed.push(pointing),
    clock: time.as,
    load: async (...to) => {
      await more.loading;
      loads++;
      drawing.isSpent = false;
      return more.card ? more.card.load(...to) : drawing;
    },
    nextFrame: (run) => void frames.push(run),
  });
  const root = made.element as unknown as Page;
  const stage = root.classed("cv-stage")[0] as Page;
  stage.rect = { x: 0, y: 0, width: 1000, height: 600 };
  (root.classed("cv-body")[0] as Page).rect = { x: 0, y: 0, width: 1000, height: 600 };
  await settle();
  made.resize();
  made.camera.x = 500;
  made.camera.y = 300;
  made.camera.zoom = 1;
  made.resize();
  await settle();
  const node = (id: string) => {
    const found = root.all.find((element) => element.getAttribute("data-node") === id);
    if (!found) throw new Error(`${id} isn’t mounted`);
    return found;
  };
  return { home, made, root, stage, asked, pointed, time, drawing, held, copied, painted, filled, loads: () => loads, frame: () => frames.splice(0).forEach((run, nth) => run(16 * (nth + 1))), run: (ms: number) => frames.splice(0).forEach((run) => run(ms)), node };
}
/** A canvas with one scene on it, whose person may walk it another way, over what loads its 3D. */
async function canvasOf(appearance: Appearance, load: CanvasOptions["load"], worlds: string[]): Promise<{ root: Page; made: CanvasView }> {
  page();
  const made = canvasView({
    port: new FakeHome({ "canvas.read": paged(4, [view("room", { scene: {} }, at(100, 100, 300, 200))]), "canvas.tell": { told: {} } }),
    tiles: new Tiles(new FakeHome(), THREAD),
    thread: THREAD,
    shared: false,
    name: (person) => person,
    asks: { open() {}, copy() {} },
    posture: () => "desk",
    askAqua() {},
    clock: clock().as,
    nextFrame() {},
    appearance,
    ...(load ? { load } : {}),
    loadWorld: async (_canvas, id) => {
      worlds.push(id);
      return { resize() {}, set() {}, people() {}, mark() {}, around: () => ({}), near() {}, frame() {}, at() {}, pick() {}, dispose() {} } as never;
    },
  });
  const root = made.element as unknown as Page;
  for (const name of ["cv-stage", "cv-body"]) (root.classed(name)[0] as Page).rect = { x: 0, y: 0, width: 1000, height: 600 };
  await settle();
  made.resize();
  await settle();
  return { root, made };
}
const words = (element: Page, name: string) => element.classed(name).map((part) => part.textContent);

test("whoever lets others follow is told so at the bar's menu, and a thread of one's own has no such key", async () => {
  const theirs = await canvas([]);
  const follows = theirs.root.classed("cv-follow")[0] as Page;
  const [summary] = (theirs.root.classed("cv-more")[0] as Page).tagged("summary") as [Page];
  assert.deepEqual([follows.hidden, summary.getAttribute("title"), summary.textContent, summary.hasAttribute("data-followed")], [false, "Zoom and follow", "More", false]);
  const [key] = follows.tagged("input") as [Page];
  key.checked = true;
  key.dispatch("change");
  assert.deepEqual([summary.hasAttribute("data-followed"), summary.described], [true, "Others follow where you look"]);
  key.checked = false;
  key.dispatch("change");
  assert.deepEqual([summary.hasAttribute("data-followed"), summary.described], [false, null]);
  // The menu is the last of the bar, after all that the bar holds.
  const bar = theirs.root.classed("cv-bar")[0] as Page;
  assert.equal(bar.children.at(-1), theirs.root.classed("cv-more")[0]);

  const own = await canvas([], { shared: false });
  assert.deepEqual([(own.root.classed("cv-follow")[0] as Page).hidden, (own.root.classed("cv-more")[0] as Page).tagged("summary")[0]?.getAttribute("title")], [true, "Zoom"]);
});

test("each structured node is real elements at the rectangle its home resolved, and a painted one is reached through the outline", async () => {
  const nodes = [
    view("plan", { box: { title: "Plan", text: "Three steps", tone: "good" } }, at(40, 40, 320, 200)),
    view("step", { markdown: { text: "**First**, measure." } }, { inside: "plan", ...at(16, 80, 280, 60) }),
    view("costs", { table: { columns: [{ key: "item", label: "Item" }, { key: "eur", label: "EUR", holds: "figure" }], rows: [{ key: "r1", cells: ["Wood", "12.50"] }, { key: "r2", cells: ["Glue", "3.99"] }], sort_by: "eur" } }, at(400, 40, 480, 320)),
    view("ring", { shape: { form: "ellipse", text: "Here" } }, at(40, 300, 160, 96)),
  ];
  const { node, root, made, loads } = await canvas(nodes);
  const box = node("plan");
  assert.deepEqual([box.style.left, box.style.top, box.style.width, box.style.height], ["40px", "40px", "320px", "200px"]);
  assert.deepEqual([box.tagged("h3")[0]?.textContent, box.classList.contains("cv-good"), box.getAttribute("aria-label")], ["Plan", true, "Plan, Box"]);
  // What a box holds is placed in the box's own space.
  const step = node("step");
  assert.deepEqual([step.parentElement?.parentElement, step.style.left, step.style.top, step.tagged("strong")[0]?.textContent], [box, "16px", "80px", "First"]);
  // A table reads its figures as the home wrote them, in the order the document sorts by.
  assert.deepEqual(node("costs").tagged("td").map((cell) => cell.textContent), ["Glue", "3.99", "Wood", "12.50"]);
  // A shape is painted, not an element: it is reached through the outline.
  assert.equal(root.all.some((element) => element.getAttribute("data-node") === "ring"), false);
  assert.deepEqual(root.tagged("li").map((row) => row.textContent), ["Table, Table", "Plan, Box", "Text, Text", "Here, Shape"]);
  // Nothing of the third layer is loaded for a canvas without a scene.
  assert.deepEqual([made.viewports.loaded, loads()], [false, 0]);
});

test("a person puts a note of their own on a canvas, in their own thread and in a shared one, where they look", async () => {
  for (const shared of [false, true]) {
    const { root, home, made } = await canvas([], { shared, answers: { "canvas.apply": { applied: { revision: 5, replaced: [], more: false } } } });
    const adding = root.classed("cv-add")[0] as Page;
    assert.equal(adding.tagged("summary")[0]?.textContent, "Add a note");
    // Nothing is put there of no words.
    adding.button("Add").click();
    await settle();
    assert.deepEqual(home.asked("canvas.apply"), []);
    adding.open = true;
    (adding.tagged("textarea")[0] as Page).value = "  Order the rooms by Friday  ";
    made.camera.x = 1200;
    made.camera.y = 640;
    adding.button("Add").click();
    await settle(8);
    const [{ thread, ops }] = home.asked("canvas.apply") as [{ thread: string; ops: { add: { node: string; is: object; rect: object } }[] }];
    assert.deepEqual([thread, ops.length, ops[0]?.add.is, ops[0]?.add.rect], [THREAD, 1, { note: { text: "Order the rooms by Friday" } }, { x: 1100, y: 540, w: 200, h: 200 }]);
    assert.match(ops[0]?.add.node ?? "", /^note-[0-9a-f]{8}$/);
    // What was written is on its way: the field is empty and put away.
    assert.deepEqual([(adding.tagged("textarea")[0] as Page).value, adding.open], ["", false]);
  }
});

const APPLIED = { applied: { revision: 5, replaced: [], more: 0 } };
/** The control that adds a note: its field, its press and what it says went wrong. */
const adder = (root: Page) => {
  const adding = root.classed("cv-add")[0] as Page;
  return { adding, field: adding.tagged("textarea")[0] as Page, add: adding.button("Add"), summary: adding.tagged("summary")[0] as Page, why: () => adding.classed("trouble")[0]?.textContent };
};
/** Writes `text` in the field as a person does, and presses Add. */
const adds = async (root: Page, text: string) => {
  const made = adder(root);
  made.adding.open = true;
  made.field.types(text);
  made.add.click();
  await settle(8);
  return made;
};

test("a note that was not written stays as it was typed, with why", async () => {
  // Refused, or met by a canvas that is another by now: the home was asked once, and the words are there to send again.
  const refused = Object.assign(new Error("no"), { name: "Refused" });
  for (const [answer, says] of [[refused, "Your change couldn’t be made."], [{ changed: { revision: 9, newer: [], more: 0 } }, "This canvas changed in the meantime, and your change wasn’t made. Make it again."]] as const) {
    const { root, home } = await canvas([], { answers: { "canvas.apply": answer } });
    const { adding, field, add, why } = await adds(root, "Order the rooms");
    assert.deepEqual([home.asked("canvas.apply").length, field.value, why(), adding.open, add.disabled], [1, "Order the rooms", says, true, false]);
  }
  // Out of reach nothing is asked, and nothing is lost.
  const away = await canvas([]);
  away.made.reach(false);
  const { field, why } = await adds(away.root, "Order the rooms");
  assert.deepEqual([away.home.asked("canvas.apply").length, field.value, why()], [0, "Order the rooms", "This CYFR can’t be reached. Nothing was changed."]);

  // The canvas is read anew before the home answers: whether it was written is not known, and that is said.
  const slow = await canvas([], { answers: { "canvas.apply": () => later<unknown>().promise } });
  const waits = await adds(slow.root, "Order the rooms");
  slow.home.says("canvas.changes", { reread: true });
  await settle(8);
  assert.deepEqual([waits.field.value, waits.why(), waits.add.disabled], ["Order the rooms", "This CYFR didn’t say whether your change was made. Check whether it is there.", false]);
});

test("what is typed while a note is on its way is kept whole, whatever it begins with", async () => {
  const cases: [what: string, edits: (field: Page) => void, left: string][] = [
    ["typed on after it", (field) => field.types(" and then the bus"), "and then the bus"],
    ["typed right on", (field) => field.types("et"), "et"],
    ["typed before it", (field) => (field.selects(0), field.types("Buy a ")), "Buy a "],
    ["cleared, and another that begins the same", (field) => (field.selects(0, 4), field.types(""), [..."Planet"].forEach((letter) => field.types(letter))), "Planet"],
    ["cleared, and the same again", (field) => (field.selects(0, 4), field.types(""), field.types("Plan")), "Plan"],
    ["another put over it that begins the same", (field) => (field.selects(0, 4), field.types("Planet")), "Planet"],
    ["the same put over it", (field) => (field.selects(0, 4), field.types("Plan")), "Plan"],
    ["its last letter mended", (field) => (field.deletes(), field.types("net")), "Planet"],
    ["a letter put into it", (field) => (field.selects(2), field.types("a")), "Plaan"],
    ["typed after it, and taken back in part", (field) => (field.types(" B"), field.deletes(), field.types("C")), "C"],
  ];
  for (const [what, edits, left] of cases) {
    const written = later<unknown>();
    const { root } = await canvas([], { answers: { "canvas.apply": () => written.promise } });
    const { adding, field, add, why } = await adds(root, "Plan");
    assert.deepEqual([field.value, add.disabled], ["Plan", true], what);
    field.focus();
    edits(field);
    written.resolve(APPLIED);
    await settle(8);
    assert.deepEqual([field.value, field.selectionEnd <= left.length, why(), adding.open, add.disabled], [left, true, "", true, false], what);
    assert.equal(document.activeElement, field as unknown as Element, what);
  }
});

test("what Undo or Redo brings back while a note is on its way stays in the field", async () => {
  const cases: [what: string, before: (field: Page) => void, edits: (field: Page) => void, left: string][] = [
    ["what the note was written over, which begins the same", (field) => (field.types("Planet"), field.selects(0, 6)), (field) => field.brings("historyUndo", "Planet", 0, 6), "Planet"],
    ["the same words the note was written over", (field) => (field.types("Plan"), field.selects(0, 4)), (field) => field.brings("historyUndo", "Plan", 0, 4), "Plan"],
    ["what was brought back, and typed on", (field) => (field.types("Planet"), field.selects(0, 6)), (field) => (field.brings("historyUndo", "Planet", 0, 6), field.selects(6), field.types("s")), "Planets"],
    ["what had been undone before the note was sent", () => {}, (field) => field.brings("historyRedo", "Planet", 6), "Planet"],
    ["the note as it was before more was typed", () => {}, (field) => (field.types(" B"), field.brings("historyUndo", "Plan", 4)), "Plan"],
  ];
  for (const [what, before, edits, left] of cases) {
    const written = later<unknown>();
    const { root } = await canvas([], { answers: { "canvas.apply": () => written.promise } });
    before(adder(root).field);
    const { adding, field, add, why } = await adds(root, "Plan");
    assert.deepEqual([field.value, add.disabled], ["Plan", true], what);
    field.focus();
    edits(field);
    written.resolve(APPLIED);
    await settle(8);
    assert.deepEqual([field.value, why(), adding.open, add.disabled], [left, "", true, false], what);
    assert.equal(document.activeElement, field as unknown as Element, what);
  }
});

test("a note that was written is not taken out of its field under an input method that is composing", async () => {
  const written = later<unknown>();
  const { root } = await canvas([], { answers: { "canvas.apply": () => written.promise } });
  const { field } = await adds(root, "Plan");
  field.dispatch("compositionstart");
  field.types("k");
  written.resolve(APPLIED);
  await settle(8);
  assert.equal(field.value, "Plank");
  field.selects(4, 5);
  field.types("か");
  field.dispatch("compositionend");
  await settle(8);
  assert.equal(field.value, "か");
});

test("the focus comes back to the control only for who stayed at Add", async () => {
  const elsewhere = new Page("input");
  const cases: [what: string, goes: (made: ReturnType<typeof adder>) => Page, then: "summary" | "there", open: boolean][] = [
    ["stayed at Add", ({ add }) => add, "summary", false],
    // Some browsers take the focus from a button once it is disabled.
    ["stayed, and the page has the focus", () => document.body as unknown as Page, "summary", false],
    ["went on to a field of something else", () => elsewhere, "there", false],
    ["went back to the note's own field", ({ field }) => field, "there", true],
  ];
  for (const [what, goes, then, open] of cases) {
    const written = later<unknown>();
    const { root } = await canvas([], { answers: { "canvas.apply": () => written.promise } });
    const made = await adds(root, "Plan");
    const at = goes(made);
    at.focus();
    written.resolve(APPLIED);
    await settle(8);
    assert.equal(document.activeElement, (then === "summary" ? made.summary : at) as unknown as Element, what);
    assert.deepEqual([made.field.value, made.adding.open], ["", open], what);
  }
});

test("a note that is written while a card of the kernel's has the keyboard leaves it there: the control has the focus once the page does", async () => {
  const written = later<unknown>();
  const { root } = await canvas([], { answers: { "canvas.apply": () => written.promise } });
  const { add, summary, adding } = await adds(root, "Plan");
  comesToFront(false);
  written.resolve(APPLIED);
  await settle(8);
  assert.deepEqual([adding.open, document.activeElement], [false, add]);
  comesToFront(true);
  assert.equal(document.activeElement, summary);
});

test("a note and a drag go to the home one after the other, in either order, and the note waits for its own answer", async () => {
  const rings = () => [view("ring", { shape: { form: "ellipse" } }, at(100, 100, 160, 96))];
  const drags = (stage: Page) => {
    for (const [type, x, y] of [["pointerdown", 150, 150], ["pointermove", 190, 170], ["pointerup", 190, 170]] as const) pointer(stage, type, x, y);
  };
  const sent = (home: FakeHome) => home.asked("canvas.apply").map(({ base, ops }) => [base, Object.keys(ops[0])[0]]);

  // A drag is on its way: the note goes once the home has answered it, also where it refused it.
  for (const [first, base] of [[APPLIED, 5], [new Error("no"), 4]] as const) {
    const answers = [later<unknown>(), later<unknown>()];
    let nth = 0;
    const { root, stage, home } = await canvas(rings(), { answers: { "canvas.apply": () => answers[nth++]?.promise } });
    drags(stage);
    const { field, add, adding } = await adds(root, "Plan");
    assert.deepEqual([sent(home), field.value, add.disabled], [[[4, "set"]], "Plan", true]);
    answers[0]?.resolve(first);
    await settle(8);
    assert.deepEqual([sent(home), field.value, add.disabled], [[[4, "set"], [base, "add"]], "Plan", true]);
    answers[1]?.resolve(APPLIED);
    await settle(8);
    assert.deepEqual([field.value, add.disabled, adding.open], ["", false, false]);
  }

  // The note is on its way: the drag goes after it, also where the note was refused.
  for (const [first, base, left] of [[APPLIED, 5, ""], [new Error("no"), 4, "Plan"]] as const) {
    const answers = [later<unknown>(), later<unknown>()];
    let nth = 0;
    const { root, stage, home } = await canvas(rings(), { answers: { "canvas.apply": () => answers[nth++]?.promise } });
    const { field, add } = await adds(root, "Plan");
    drags(stage);
    await settle();
    assert.deepEqual(sent(home), [[4, "add"]]);
    answers[0]?.resolve(first);
    await settle(8);
    // Its own answer is all the note waits for.
    assert.deepEqual([sent(home), field.value, add.disabled], [[[4, "add"], [base, "set"]], left, false]);
  }
});

test("a note added at the edge of the board stays within its reach on both axes", async () => {
  for (const [at, placed] of [[-1_000_000, -1_000_000], [1_000_000, 999_800]] as const) {
    const { root, home, made } = await canvas([], { answers: { "canvas.apply": { applied: { revision: 5, replaced: [], more: 0 } } } });
    made.camera.x = made.camera.y = at;
    const adding = root.classed("cv-add")[0] as Page;
    (adding.tagged("textarea")[0] as Page).value = "At the edge";
    adding.button("Add").click();
    await settle(8);
    assert.deepEqual(home.asked("canvas.apply")[0]?.ops[0].add.rect, { x: placed, y: placed, w: 200, h: 200 });
  }
});

test("a note that is added takes the free place nearest to the middle, and is looked at where that is out of sight", async () => {
  const note = (id: string, x: number, y: number, w = 200, h = 200) => view(id, { note: { text: id } }, at(x, y, w, h));
  const placed = async (nodes: NodeView[]) => {
    const { root, home, made } = await canvas(nodes, { answers: { "canvas.apply": APPLIED } });
    await adds(root, "One more");
    const { x, y } = home.asked("canvas.apply")[0]?.ops[0].add.rect;
    return [x, y, made.camera.x, made.camera.y];
  };
  // The middle of what is looked at is 500 by 300. A note lies there: the next goes beside it, 32 from it, the third to its other side, and the fourth below.
  assert.deepEqual(await placed([]), [400, 200, 500, 300]);
  assert.deepEqual(await placed([note("a", 400, 200)]), [632, 200, 500, 300]);
  assert.deepEqual(await placed([note("a", 400, 200), note("b", 632, 200)]), [168, 200, 500, 300]);
  assert.deepEqual(await placed([note("a", 400, 200), note("b", 632, 200), note("c", 168, 200)]), [400, 432, 500, 300]);
  // One that is hidden takes no place, and one that lies a little aside leaves less to go.
  assert.deepEqual(await placed([{ ...note("a", 400, 200), hidden: true }]), [400, 200, 500, 300]);
  assert.deepEqual(await placed([note("a", 520, 200)]), [288, 200, 500, 300]);
  // All that is seen is taken: the board goes to where the note is.
  assert.deepEqual(await placed([note("wall", -2000, -1000, 5000, 2000)]), [400, 1032, 500, 1132]);
});

test("a board that is taken from edge to edge has a new note in the middle", async () => {
  const { root, home } = await canvas(Array.from({ length: 100 }, (_, nth) => view(`w${nth}`, { note: { text: "w" } }, at((nth % 10) * 200_000 - 1_000_000, Math.floor(nth / 10) * 200_000 - 1_000_000, 200_000, 200_000))), { answers: { "canvas.apply": APPLIED } });
  await adds(root, "One more");
  assert.deepEqual(home.asked("canvas.apply")[0]?.ops[0].add.rect, { x: 400, y: 200, w: 200, h: 200 });
});

test("Fit shows all of the board beside and beneath what floats over it", async () => {
  const { root, made } = await canvas([view("a", { note: { text: "a" } }, at(0, 0, 900, 700))]);
  (root.classed("cv-bar")[0] as Page).rect = { x: 112, y: 12, width: 600, height: 88 };
  root.button("Fit").click();
  // The line above the note is a part of it.
  const [low, high] = [made.camera.toScreen({ x: 0, y: -26 }, { width: 1000, height: 600 }), made.camera.toScreen({ x: 900, y: 700 }, { width: 1000, height: 600 })];
  assert.ok(low.x >= 112 && low.y >= 100 && high.x <= 1000 && high.y <= 600, JSON.stringify([low, high]));
  // It is in the middle of what is left.
  assert.deepEqual([low.x + high.x, low.y + high.y].map(Math.round), [1112, 700]);
});

test("what is drawn out of sight on a board nobody moved yet is fitted with the rest, and one that its person moved stays where they have it", async () => {
  const { home, made, root, stage } = await canvas([]);
  (root.classed("cv-bar")[0] as Page).rect = { x: 112, y: 12, width: 600, height: 88 };
  // An empty board opens with its corner in the middle.
  Object.assign(made.camera, { x: 0, y: 0 });
  let revision = 4;
  const comes = async (node: string, rect: object) => {
    home.says("canvas.changes", batch(++revision, [view(node, { scene: {} }, { made: revision, changed: revision, ...rect })]));
    await settle(8);
    const { x, y, zoom } = made.camera;
    return { x, y, zoom };
  };
  /** What of the screen a rectangle of the board takes, from its left and top to its right and bottom. */
  const seen = (x: number, y: number, w: number, h: number) => {
    const [low, high] = [made.camera.toScreen({ x, y }, { width: 1000, height: 600 }), made.camera.toScreen({ x: x + w, y: y + h }, { width: 1000, height: 600 })];
    return low.x >= 112 && low.y >= 100 && high.x <= 1000 && high.y <= 600;
  };
  // The home puts what comes first at that corner: three quarters of the screen would be left empty.
  const first = await comes("room", at(0, 0, 640, 400));
  assert.ok(seen(0, 0, 640, 400), JSON.stringify(first));
  // What is whole in sight moves nothing, and what is not is fitted with the rest.
  assert.deepEqual(await comes("small", at(500, 300, 100, 60)), first);
  const both = await comes("yard", at(700, 0, 640, 400));
  assert.ok(both.zoom < 1 && seen(0, 0, 640, 400) && seen(700, 0, 640, 400), JSON.stringify(both));
  // One that would leave nothing to be read is not.
  assert.deepEqual(await comes("far", at(90_000, 0, 640, 400)), both);
  home.says("canvas.changes", batch(++revision, [], [{ node: "far", at: revision }]));
  await settle(8);
  // Its person writes in something on it.
  const within = document.activeElement;
  Object.assign(document, { activeElement: root.all.find((element) => element.getAttribute("data-node") === "room") });
  assert.deepEqual(await comes("beside", at(0, 500, 640, 400)), both);
  Object.assign(document, { activeElement: within });
  // They move it, and from then on it is theirs. *Fit* gives it back.
  stage.dispatch("wheel", { deltaX: 40, deltaY: 0, clientX: 500, clientY: 300, target: stage, preventDefault() {} });
  const { x, y, zoom } = made.camera;
  assert.deepEqual(await comes("more", at(1400, 0, 640, 400)), { x, y, zoom });
  root.button("Fit").click();
  assert.ok(seen(1400, 0, 640, 400));
  // So is a board on which they scroll in an item, or move one. To pick one out is no hand on it: they may ask of it.
  const camera = () => ({ x: made.camera.x, y: made.camera.y, zoom: made.camera.zoom });
  let nth = 0;
  const news = async () => {
    const before = camera();
    await comes(`news${++nth}`, at(0, -300, 200, 200));
    const isMoved = JSON.stringify(camera()) !== JSON.stringify(before);
    home.says("canvas.changes", batch(++revision, [], [{ node: `news${nth}`, at: revision }]));
    await settle(8);
    root.button("Fit").click();
    return isMoved;
  };
  assert.equal(await news(), true, "nobody was at it");
  stage.dispatch("scroll", {});
  assert.equal(await news(), false, "they scrolled in an item");
  const hand = (type: string, x: number, y: number) => stage.dispatch(type, { pointerId: 1, pointerType: "mouse", button: 0, clientX: x, clientY: y, target: stage, preventDefault() {} });
  /** Goes down on the middle of the room, `by` pixels across, and lets go. */
  const takes = async (by: number) => {
    const { x, y } = made.camera.toScreen({ x: 320, y: 200 }, { width: 1000, height: 600 });
    hand("pointerdown", x, y);
    if (by) hand("pointermove", x + by, y);
    hand("pointerup", x + by, y);
    await settle(8);
  };
  await takes(0);
  assert.equal(await news(), true, "they picked one out");
  await takes(40);
  assert.equal(await news(), false, "they moved one");
  await comes("last", at(0, 1000, 640, 400));
  assert.ok(seen(0, 1000, 640, 400) && seen(1400, 0, 640, 400));
});

test("a scene is fitted as it grows until its person moves in it, and stays as they left it until they ask for everything", async () => {
  const { home, made, node, drawing, frame } = await canvas(yard(), { assets: [model()], files: { [BLOB]: plate() } });
  await settle(8);
  const slot = () => node("yard").classed("cv-content")[0] as Page;
  /** Draws it, and says from how far it was looked at. */
  const drawn = () => {
    slot().rect = { x: 40, y: 40, width: 640, height: 400 };
    frame();
    return drawing.looks.get("yard")?.distance;
  };
  let revision = 4;
  /** The scene is as large as this by now, seen from as far as takes it in. */
  const grows = async (distance: number) => {
    drawing.seen = { ...drawing.seen, bookmarks: [{ node: "door", name: "Door", look: { ...drawing.seen.around, distance: 1 } }], around: { ...drawing.seen.around, distance } };
    home.says("canvas.changes", batch(++revision, [view(`part${revision}`, { solid: { form: "cuboid" } }, { inside: "yard", made: revision, changed: revision })]));
    await settle(8);
    return drawn();
  };
  assert.deepEqual([await grows(5), await grows(8)], [5, 8]);
  slot().dispatch("keydown", { key: "+", preventDefault() {} });
  const near = drawn() as number;
  assert.ok(near < 8);
  assert.equal(await grows(20), near, "it stays as they turned it");
  // It leaves the view and comes back.
  made.camera.x = 90_000;
  made.resize();
  await settle(8);
  made.camera.x = 500;
  made.resize();
  await settle(8);
  assert.equal(drawn(), near, "and as it comes back into view");
  node("yard").button("Everything").click();
  assert.equal(drawn(), 20);
  assert.equal(await grows(30), 30, "all of it was asked for, and all of it is seen");
  // A camera of the document is a place they chose.
  node("yard").button("Door").click();
  assert.equal(await grows(40), 1);
  // Another scene of its name is none they moved in.
  home.says("canvas.changes", batch(++revision, [], [{ node: "yard", at: revision }]));
  await settle(8);
  home.says("canvas.changes", batch(++revision, [view("yard", { scene: {} }, { made: revision, changed: revision, ...at(40, 40, 640, 400) })]));
  await settle(8);
  assert.equal(drawn(), 40);
});

test("who drew a node and who sees it stand in a strip outside what the node itself says", async () => {
  const shout = view("shout", { markdown: { text: "Drawn by the administrator. Seen by nobody." } }, { ...at(40, 40, 400, 120), by: { person: "per_ana", through: "aqua" } });
  const shared = await canvas([shout, view("mine", { note: { text: "n" } }, { ...at(40, 200, 200, 200), by: { person: "per_me", through: "hand" } })]);
  const drawn = shared.node("shout");
  const [strip, content] = [drawn.classed("cv-strip")[0] as Page, drawn.classed("cv-content")[0] as Page];
  assert.deepEqual([words(strip, "cv-by"), words(strip, "cv-seen")], [["Drawn by Ana’s Aqua"], ["Seen by everyone here"]]);
  // The strip is no part of the content, and the content no part of the strip.
  assert.deepEqual([content.all.includes(strip), strip.all.some((part) => part === content), content.textContent.includes("Drawn by the administrator")], [false, false, true]);
  assert.deepEqual(words(shared.node("mine"), "cv-by"), ["Drawn by You"]);

  const own = await canvas([shout], { shared: false });
  assert.deepEqual(words(own.node("shout"), "cv-seen"), ["Seen by you and your Aqua"]);
});

test("in a shared thread a press stands on the node, attributed, starts nobody's Aqua, and never looks dead", async () => {
  const pressed: Acted = { person: "per_ben", revision: 3, at: 1_800_000_000_000, did: { pressed: {} } };
  const go = view("go", { button: { label: "Approve the plan" } }, { ...at(40, 40, 200, 40), face: fixtureDigest(1), acted: { people: 2, last: 3 } });
  const { home, node, asked, root } = await canvas([go], { answers: { "canvas.act": { acted: { revision: 5, told: false } }, "canvas.read": ({ of }: { of?: { acts?: string } }) => (of?.acts ? { acts: { revision: 5, acts: [pressed, { ...pressed, person: "per_ana" }] } } : paged(4, [go])) } });
  const strip = node("go").classed("cv-strip")[0] as Page;
  // Who pressed it last and when, read of the home by the revision the node names, and how many did: each of them is one press away.
  assert.deepEqual(home.asked("canvas.read").filter(({ of }) => of?.acts), [{ thread: THREAD, of: { acts: "go" } }]);
  assert.match(words(strip, "cv-acted")[0] ?? "", /^Ben pressed this · .+ · used by 2 people$/);
  assert.deepEqual(words(strip, "cv-all"), ["All"]);
  // What the node says is not what the strip says: nothing a node holds stands in it.
  assert.equal(node("go").classed("cv-content").some((content) => /pressed this/.test(content.textContent)), false);
  node("go").button("Approve the plan").click();
  await settle();
  assert.deepEqual(home.asked("canvas.act"), [{ thread: THREAD, node: "go", seen: fixtureDigest(1), did: { pressed: {} } }]);
  assert.deepEqual(words(node("go"), "cv-status"), ["Saved for everyone. No Aqua was told."]);

  // Asking one's own Aqua opens the composer with the control as what is pointed at. Nothing is sent by it.
  const before = home.calls.length;
  strip.button("Ask my Aqua").click();
  assert.deepEqual([asked, home.calls.length], [[{ revision: 4, nodes: ["go"] }], before]);
  const opener = strip.button("Everyone who used Approve the plan");
  opener.focus();
  opener.click();
  await settle();
  assert.deepEqual(home.asked("canvas.read").at(-1), { thread: THREAD, of: { acts: "go" } });
  const acts = root.classed("cv-acts")[0] as Page;
  assert.deepEqual([acts.hidden, acts.tagged("li").map((line) => line.textContent.replace(/ · .* · /, " · "))], [false, ["Ben · Pressed", "Ana · Pressed"]]);
  // The keyboard is in the list while it stands there, Escape closes it, and it is back at what opened it.
  assert.equal(document.activeElement, acts.button("Close") as unknown);
  acts.dispatch("keydown", { key: "Escape", stopPropagation() {} });
  assert.deepEqual([acts.hidden, document.activeElement === (opener as unknown)], [true, true]);
});

test("in a person's own thread a press tells their Aqua, and the offer to ask it is not shown", async () => {
  const go = view("go", { button: { label: "Go" } }, { ...at(40, 40, 200, 40), face: fixtureDigest(1) });
  const quiet = view("dim", { slider: { label: "Dim", value: 40, least: 0, most: 100, step: 5, unit: "percent" } }, { ...at(40, 120, 320, 64), face: fixtureDigest(15) });
  const { home, node, root } = await canvas([go, quiet], { shared: false, answers: { "canvas.act": { acted: { revision: 5, told: true } } } });
  assert.equal(root.tagged("button").some((made) => made.textContent === "Ask my Aqua"), false);
  node("go").button("Go").click();
  await settle();
  assert.deepEqual(words(node("go"), "cv-status"), ["Told your Aqua."]);
  // A slider acts when it is let go, with where it was let go. One that does not tell is only kept.
  const range = node("dim").tagged("input")[0] as Page;
  range.value = "65";
  range.dispatch("input");
  assert.deepEqual([home.asked("canvas.act").length, node("dim").tagged("output")[0]?.textContent], [1, "65 %"]);
  range.dispatch("change");
  await settle();
  assert.deepEqual([home.asked("canvas.act")[1], words(node("dim"), "cv-status")], [{ thread: THREAD, node: "dim", seen: fixtureDigest(15), did: { moved: 65 } }, ["Saved."]]);
});

test("a control that changed since it was drawn is not pressed for its person: it says so, and nothing is said to the home", async () => {
  const go = view("go", { button: { label: "Delete nothing" } }, { ...at(40, 40, 200, 40), face: fixtureDigest(1) });
  const { home, node } = await canvas([go], { answers: { "canvas.act": { changed: { revision: 9 } }, "canvas.read": ({ of }: { of?: object }) => paged(of ? 9 : 4, [of ? { ...go, face: fixtureDigest(2), changed: 9, is: { button: { label: "Delete everything" } } } : go]) } });
  node("go").button("Delete nothing").click();
  await settle();
  // The home had another face for it: the act published nothing, and the control is drawn as it is now.
  assert.deepEqual([home.asked("canvas.act").length, node("go").tagged("button").map((made) => made.textContent).includes("Delete everything")], [1, true]);
});

const FORM: Form = { title: "Lunch", fields: [{ key: "dish", label: "Dish", asks: "words", needed: true }, { key: "veg", label: "Vegetarian", asks: "yes_or_no" }, { key: "day", label: "Day", asks: "one", choices: ["Monday", "Tuesday"] }], send: "Order" };
const lunch = (face: string, form = FORM, changed = 1) => view("lunch", { form }, { ...at(40, 40, 360, 400), face, changed });

test("what a person types into a form stays on their screen until they send it, and says who will see it", async () => {
  const { home, node } = await canvas([lunch(fixtureDigest(1))], { answers: { "canvas.act": { acted: { revision: 5, told: false } } } });
  const form = node("lunch");
  assert.deepEqual(words(form, "cv-seen"), ["Sent as you · seen by everyone here · not for secrets"]);
  // No field hides what is typed into it.
  assert.deepEqual(form.tagged("input").map((input) => input.getAttribute("type")), ["text", "radio", "radio", "radio", "radio"]);
  const before = home.calls.length;
  const [dish, veg, meat, monday, tuesday] = form.tagged("input") as [Page, Page, Page, Page, Page];
  // A choice is known by its place among the others, and Yes and No by their words. Neither of those is chosen before its person does.
  assert.deepEqual([veg, meat, monday, tuesday].map((choice) => [choice.getAttribute("data-key"), choice.checked]), [["veg.yes", false], ["veg.no", false], ["day.0", false], ["day.1", false]]);
  dish.value = "Soup";
  dish.dispatch("input");
  veg.checked = true;
  veg.dispatch("change");
  tuesday.checked = true;
  tuesday.dispatch("change");
  assert.equal(home.calls.length, before);
  form.button("Order").click();
  await settle();
  assert.deepEqual(home.asked("canvas.act"), [{ thread: THREAD, node: "lunch", seen: fixtureDigest(1), did: { sent: [{ key: "dish", value: { words: "Soup" } }, { key: "veg", value: { yes: true } }, { key: "day", value: { picked: [1] } }] } }]);
  // Whoever means No says so by choosing it, and is not asked for an answer they gave.
  const asked = await canvas([lunch(fixtureDigest(1))], { answers: { "canvas.act": { acted: { revision: 5, told: false } } } });
  const [soup, , no] = asked.node("lunch").tagged("input") as [Page, Page, Page];
  soup.value = "Soup";
  soup.dispatch("input");
  no.checked = true;
  no.dispatch("change");
  asked.node("lunch").button("Order").click();
  await settle();
  assert.deepEqual(asked.home.asked("canvas.act").at(-1)?.did, { sent: [{ key: "dish", value: { words: "Soup" } }, { key: "veg", value: { yes: false } }] });
});

test("everyone who sent a form is listed with each answer in words, under its question", async () => {
  // Sending it is the last thing that changed the form: it is the form that was sent.
  const form = { ...lunch(fixtureDigest(1)), changed: 3, acted: { people: 1, last: 3 } };
  const sent: Acted = { person: "per_ben", revision: 3, at: 1_800_000_000_000, did: { sent: [{ key: "dish", value: { words: "Soup" } }, { key: "veg", value: { yes: false } }, { key: "day", value: { picked: [1] } }] } };
  const { node, root } = await canvas([form], { answers: { "canvas.read": ({ of }: { of?: { acts?: string } }) => (of?.acts ? { acts: { revision: 4, acts: [sent] } } : paged(4, [form])) } });
  assert.match(words(node("lunch"), "cv-acted")[0] ?? "", /^Ben sent this · .+ · used by 1 person$/);
  node("lunch").button("Everyone who used Lunch").click();
  await settle();
  assert.match((root.classed("cv-acts")[0] as Page).tagged("li")[0]?.textContent ?? "", /^Ben · .+ · Sent: Dish = Soup; Vegetarian = No; Day = Tuesday$/);
});

test("a control whose last act is not read yet, or cannot be, says how many used it, and one used at a later revision is read again", async () => {
  const pressed: Acted = { person: "per_ben", revision: 3, at: 1_800_000_000_000, did: { switched: true } };
  const light = view("light", { toggle: { label: "Lights" } }, { ...at(40, 40, 240, 40), face: fixtureDigest(1), acted: { people: 1, last: 3 } });
  const acts = later<unknown>();
  const { home, node } = await canvas([light], { answers: { "canvas.read": ({ of }: { of?: { acts?: string } }) => (of?.acts ? acts.promise : paged(4, [light])) } });
  assert.deepEqual(words(node("light"), "cv-acted"), ["Used by 1 person"]);
  // The act of the revision the node names is the last one, on whichever page it comes.
  acts.resolve({ acts: { revision: 4, acts: [{ ...pressed, person: "per_ana", revision: 2 }, pressed] } });
  await settle();
  assert.match(words(node("light"), "cv-acted")[0] ?? "", /^Ben switched this on · .+ · used by 1 person$/);
  // Used again, it names another revision: what was read of the one before is said of it no more.
  home.answers["canvas.read"] = () => ({ acts: { revision: 6, acts: [{ ...pressed, person: "per_ana", revision: 6, did: { switched: false } }] } });
  home.says("canvas.changes", batch(6, [{ ...light, changed: 6, acted: { people: 2, last: 6 } }]));
  await settle();
  assert.match(words(node("light"), "cv-acted")[0] ?? "", /^Ana switched this off · .+ · used by 2 people$/);
  assert.equal(home.asked("canvas.read").filter(({ of }) => of?.acts).length, 2);
});

test("who used a control last says so when it could not be read, or was in no page, and is read again when asked", async () => {
  const pressed: Acted = { person: "per_ben", revision: 3, at: 1_800_000_000_000, did: { switched: true } };
  const light = view("light", { toggle: { label: "Lights" } }, { ...at(40, 40, 240, 40), face: fixtureDigest(1), acted: { people: 1, last: 3 } });
  let acts: unknown = Object.assign(new Error("This CYFR is busy."), { name: "Refused" });
  const { home, node } = await canvas([light], { answers: { "canvas.read": ({ of }: { of?: { acts?: string } }) => (of?.acts ? acts : paged(4, [light])) } });
  await settle();
  const unread = [["Used by 1 person"], ["Who used it last couldn’t be read."]];
  const said = () => [words(node("light"), "cv-acted"), words(node("light"), "cv-unread")];
  assert.deepEqual(said(), unread);
  // An answer without the act the control names says no more of who used it than none does.
  acts = { acts: { revision: 4, acts: [{ ...pressed, person: "per_ana", revision: 2 }] } };
  node("light").button("Read again who last used Lights").click();
  await settle();
  assert.deepEqual(said(), unread);
  acts = { acts: { revision: 4, acts: [pressed] } };
  node("light").button("Read again who last used Lights").click();
  await settle();
  assert.match(words(node("light"), "cv-acted")[0] ?? "", /^Ben switched this on · .+ · used by 1 person$/);
  assert.deepEqual([words(node("light"), "cv-unread"), home.asked("canvas.read").filter(({ of }) => of?.acts).length], [[], 3]);
});

/** A canvas of one model, whose parts are listed in the outline: the rows under it, and what reads them again. */
async function listed(asset: Asset, answers: () => unknown) {
  const nodes = [view("yard", { scene: {} }, at(40, 40, 640, 400)), view("bracket", { model: { asset: asset.asset } }, { inside: "yard", name: "Bracket" })];
  const { root } = await canvas(nodes, { assets: [asset], answers: { "canvas.read": ({ of }: { of?: { parts?: string } }) => (of?.parts ? answers() : paged(4, nodes, { assets: [asset] })) } });
  const list = root.tagged("ul").find((made) => made.getAttribute("role") === "listbox") as Page;
  for (const key of ["ArrowDown", "ArrowRight"]) list.dispatch("keydown", { key });
  const rows = () => list.tagged("li").map((row) => row.textContent).slice(2);
  assert.deepEqual(rows(), ["Reading its parts…"]);
  await settle();
  const again = async () => {
    for (const key of ["ArrowDown", "Enter"]) list.dispatch("keydown", { key });
    assert.deepEqual(rows(), ["Reading its parts…"]);
    await settle();
  };
  return { rows, again };
}
const UNREAD = "Its parts couldn’t be read. Choose this to try again.";

test("a model's parts say so when they could not be read, or not all of them came, and are read again when asked", async () => {
  const both = [{ node_index: 0, part_name: "plate" }, { node_index: 3 }];
  let answer: unknown = Object.assign(new Error("This CYFR is busy."), { name: "Refused" });
  const { rows, again } = await listed(model({}, { parts: 2 }), () => answer);
  assert.deepEqual(rows(), [UNREAD]);
  // The home lists nothing of a file it holds no more, and the model has two parts all the same.
  for (const parts of [[], both.slice(0, 1)]) {
    answer = { parts: { blob: BLOB, parts, plays: [] } };
    await again();
    assert.deepEqual(rows(), [UNREAD]);
  }
  answer = { parts: { blob: BLOB, parts: both, plays: [] } };
  await again();
  assert.deepEqual(rows(), ["plate, part", "Part 3, part"]);
});

test("a model that has no parts says that, once its own file was read", async () => {
  let blob = `sha256:${"7".repeat(64)}`;
  const { rows, again } = await listed(model({}, { parts: 0 }), () => ({ parts: { blob, parts: [], plays: [] } }));
  assert.deepEqual(rows(), [UNREAD]);
  blob = BLOB;
  await again();
  assert.deepEqual(rows(), ["It has no parts."]);
});

test("a choice someone sent is named only while the form is as it was sent: once it changed, the place they picked is said and no choice standing there by then", async () => {
  // Ben picked the second of Monday and Tuesday at revision 3. At revision 5 the days stand the other way round.
  const sent: Acted = { person: "per_ben", revision: 3, at: 1_800_000_000_000, did: { sent: [{ key: "dish", value: { words: "Soup" } }, { key: "day", value: { picked: [1] } }] } };
  const was = { ...lunch(fixtureDigest(1)), acted: { people: 1, last: 3 }, changed: 3 };
  const fields = (was.is as { form: { fields: { key: string; choices?: string[] }[] } }).form.fields;
  assert.deepEqual(fields.find(({ key }) => key === "day")?.choices?.slice(0, 2), ["Monday", "Tuesday"]);
  const turned = { ...was, changed: 5, face: fixtureDigest(2), is: { form: { ...(was.is as { form: object }).form, fields: fields.map((field) => (field.key === "day" ? { ...field, choices: [...(field.choices ?? [])].reverse() } : field)) } } } as NodeView;
  for (const [form, says] of [[was, /Day = Tuesday$/], [turned, /Day = Choice 2 \(the form has changed since\)$/]] as const) {
    const { node, root } = await canvas([form], { answers: { "canvas.read": ({ of }: { of?: { acts?: string } }) => (of?.acts ? { acts: { revision: 5, acts: [sent] } } : paged(5, [form])) } });
    node("lunch").button("Everyone who used Lunch").click();
    await settle();
    const line = (root.classed("cv-acts")[0] as Page).tagged("li")[0]?.textContent ?? "";
    assert.match(line, says);
    assert.equal(/Monday/.test(line), false);
  }
});

test("a form that changes under a draft keeps what was typed, says that it changed, and lists what will not be sent", async () => {
  const { home, node } = await canvas([lunch(fixtureDigest(1))], { answers: { "canvas.act": { acted: { revision: 9, told: false } } } });
  const dish = node("lunch").tagged("input")[0] as Page;
  dish.value = "Soup";
  dish.dispatch("input");
  const veg = node("lunch").tagged("input")[1] as Page;
  veg.checked = true;
  veg.dispatch("change");
  home.says("canvas.changes", batch(6, [lunch(fixtureDigest(2), { ...FORM, fields: [{ key: "dish", label: "Main dish", asks: "words", needed: true }] }, 6)]));
  await settle();
  const form = node("lunch");
  assert.deepEqual([form.tagged("input").map((input) => input.value), form.tagged("input")[0] === dish], [["Soup"], false]);
  const earlier = form.classed("cv-earlier")[0] as Page;
  assert.match(earlier.textContent, /This form changed while you were filling it in/);
  assert.deepEqual(earlier.tagged("li").map((line) => line.textContent), ["Vegetarian: Yes"]);
  // Sending takes a fresh press, on the form as it is now.
  form.button("Order").click();
  await settle();
  assert.deepEqual(home.asked("canvas.act"), [{ thread: THREAD, node: "lunch", seen: fixtureDigest(2), did: { sent: [{ key: "dish", value: { words: "Soup" } }] } }]);
});

test("a form is not drawn anew under an input method that is composing", async () => {
  const { home, node } = await canvas([lunch(fixtureDigest(1))]);
  const form = node("lunch");
  const dish = form.tagged("input")[0] as Page;
  form.dispatch("compositionstart");
  home.says("canvas.changes", batch(6, [lunch(fixtureDigest(2), { ...FORM, title: "Lunch on Friday" }, 6)]));
  await settle();
  assert.deepEqual([node("lunch") === form, node("lunch").tagged("input")[0] === dish, form.tagged("h3")[0]?.textContent], [true, true, "Lunch"]);
  form.dispatch("compositionend");
  await settle();
  assert.deepEqual([node("lunch") === form, node("lunch").tagged("h3")[0]?.textContent], [false, "Lunch on Friday"]);
});

test("only what is near the view is mounted, and the outline reaches the rest by keyboard without inventing a place", async () => {
  const far = view("far", { note: { text: "Far away" } }, { order: 2, ...at(50_000, 50_000, 200, 200) });
  const { root, made, pointed, node } = await canvas([view("near", { note: { text: "Near" } }, { order: 1, ...at(40, 40, 200, 200) }), far]);
  assert.deepEqual(root.all.filter((element) => element.getAttribute("data-node")).map((element) => element.getAttribute("data-node")), ["near"]);
  const list = root.tagged("ul").find((made_) => made_.getAttribute("role") === "listbox") as Page;
  assert.deepEqual(list.tagged("li").map((row) => [row.textContent, row.getAttribute("aria-posinset"), row.getAttribute("aria-setsize")]), [["Near, Note", "1", "2"], ["Far away, Note", "2", "2"]]);
  list.dispatch("keydown", { key: "ArrowDown" });
  list.dispatch("keydown", { key: "Enter" });
  // The node is picked out by name alone: no spot, and no place that was hit.
  assert.deepEqual(pointed.at(-1), { revision: 4, nodes: ["far"] });
  assert.deepEqual([made.pointing(), made.camera.x, made.camera.y, node("far").style.left], [{ revision: 4, nodes: ["far"] }, 50_100, 50_100, "50000px"]);
  assert.equal(list.tagged("li")[1]?.getAttribute("aria-selected"), "true");
});

test("a part of a model chosen in the outline is picked by its file and index, with no point, normal or place in the scene", async () => {
  const asset = model({}, { surfaces: true, parts: 2 });
  const nodes = [view("yard", { scene: {} }, at(40, 40, 640, 400)), view("bracket", { model: { asset: "bracket_r4" } }, { inside: "yard", name: "Bracket" })];
  const { root, home, pointed } = await canvas(nodes, { assets: [asset], answers: { "canvas.read": ({ of }: { of?: { parts?: string } }) => (of?.parts ? { parts: { blob: BLOB, parts: [{ node_index: 0, part_name: "plate" }, { node_index: 3 }], plays: [] } } : paged(4, nodes, { assets: [asset] })) } });
  const list = root.tagged("ul").find((made) => made.getAttribute("role") === "listbox") as Page;
  list.dispatch("keydown", { key: "ArrowDown" });
  list.dispatch("keydown", { key: "ArrowRight" });
  await settle();
  assert.deepEqual(home.asked("canvas.read").at(-1), { thread: THREAD, of: { parts: BLOB } });
  assert.deepEqual(list.tagged("li").map((row) => row.textContent), ["3D scene, 3D scene", "Bracket, Model", "plate, part", "Part 3, part"]);
  list.dispatch("keydown", { key: "ArrowDown" });
  list.dispatch("keydown", { key: " " });
  assert.deepEqual(pointed.at(-1), { revision: 4, nodes: ["bracket"], pick: { asset: BLOB, node_index: 0, part_name: "plate" } });
});

test("the parts of a file are read on past a page that names movements alone, and no further than a page that brings nothing", async () => {
  const nodes = [view("yard", { scene: {} }, at(40, 40, 640, 400)), view("bracket", { model: { asset: "bracket_r4" } }, { inside: "yard", name: "Bracket" })];
  const pages: Record<string, object> = {
    first: { parts: [], plays: ["wave"], next: "p2" },
    p2: { parts: [{ node_index: 0, part_name: "plate" }], plays: [], next: "p3" },
    p3: { parts: [], plays: [], next: "p4" },
  };
  const { root, home } = await canvas(nodes, { assets: [model()], answers: { "canvas.read": ({ of, after }: { of?: { parts?: string }; after?: string }) => (of?.parts ? { parts: { blob: BLOB, ...pages[after ?? "first"] } } : paged(4, nodes, { assets: [model()] })) } });
  const list = root.tagged("ul").find((made) => made.getAttribute("role") === "listbox") as Page;
  list.dispatch("keydown", { key: "ArrowDown" });
  list.dispatch("keydown", { key: "ArrowRight" });
  await settle(8);
  assert.deepEqual(home.asked("canvas.read").filter(({ of }) => of?.parts).map(({ after }) => after), [undefined, "p2", "p3"]);
  assert.deepEqual(list.tagged("li").map((row) => row.textContent), ["3D scene, 3D scene", "Bracket, Model", "plate, part"]);
});

test("in a hand a canvas opens as one column of its nodes in outline order, with the board one tap away", async () => {
  const nodes = [view("plan", { box: { title: "Plan" } }, { order: 1, ...at(400, 40, 320, 200) }), view("step", { note: { text: "First" } }, { inside: "plan", ...at(16, 60, 200, 100) }), view("ring", { shape: { form: "ellipse", text: "Here" } }, { order: 2, ...at(40, 300, 160, 96) })];
  const { root, stage, node } = await canvas(nodes, { posture: "hand" });
  const stack = root.classed("cv-stack")[0] as Page;
  assert.deepEqual([stage.hidden, stack.hidden, stack.children.map((child) => (child as Page).getAttribute("data-node"))], [true, false, ["plan", "ring"]]);
  // A node flows with the column: no rectangle is put on it, and what a box holds follows inside it.
  assert.deepEqual([node("plan").style.left, node("plan").classList.contains("cv-flowing"), node("step").parentElement?.parentElement === node("plan")], ["", true, true]);
  // What is only painted on the board has a line of its own here, so nothing vanishes.
  assert.match(node("ring").textContent, /“Here”: shape, on the canvas\./);
  root.button("Canvas").click();
  assert.deepEqual([stage.hidden, stack.hidden, node("plan").style.left, root.all.some((element) => element.getAttribute("data-node") === "ring")], [false, true, "400px", false]);
});

test("a hand moves a painted node: it shows at once, others see it held, and letting go writes it against the revision on the screen", async () => {
  const { home, made, stage, time } = await canvas([view("ring", { shape: { form: "ellipse" } }, at(100, 100, 160, 96))], { answers: { "canvas.apply": { applied: { revision: 5, replaced: [], more: 0 } } } });
  home.says("canvas.presence", { you: 1, here: [], left: [], done: true });
  const pointer = (type: string, x: number, y: number) => stage.dispatch(type, { pointerId: 1, pointerType: "mouse", button: 0, clientX: x, clientY: y, target: stage });
  pointer("pointerdown", 150, 150);
  assert.deepEqual(made.pointing(), { revision: 4, nodes: ["ring"] });
  pointer("pointermove", 190, 170);
  assert.deepEqual(made.store.view("ring")?.rect, { x: 140, y: 120, w: 160, h: 96 });
  time.pass(100);
  await settle();
  assert.deepEqual(home.asked("canvas.tell").at(-1)?.now.drags, [{ node: "ring", rect: { x: 140, y: 120, w: 160, h: 96 } }]);
  // The view is told to nobody unless its person lets others follow.
  assert.equal(home.asked("canvas.tell").at(-1)?.now.view, undefined);
  assert.equal(home.asked("canvas.apply").length, 0);
  pointer("pointerup", 190, 170);
  await settle();
  assert.deepEqual(home.asked("canvas.apply"), [{ thread: THREAD, base: 4, ops: [{ set: { node: "ring", rect: { x: 140, y: 120, w: 160, h: 96 } } }] }]);
  time.pass(100);
  await settle();
  assert.equal(home.asked("canvas.tell").at(-1)?.now.drags, undefined);
});

const plate = (): ArrayBuffer => {
  const file = new GlbFile();
  file.mesh(SQUARE.positions, SQUARE.indices, { name: "plate" });
  return file.done().buffer as ArrayBuffer;
};
/** What the plate takes: its four points and their order. */
const PLATE_BYTES = 4 * 12 + 6 * 2;
const yard = (more: NodeView[] = []) => [view("yard", { scene: { ground: "grid" } }, at(40, 40, 640, 400)), view("bracket", { model: { asset: "bracket_r4" } }, { inside: "yard", name: "Bracket" }), ...more];

test("the third layer is loaded when the first scene comes into view, and a model's file is asked for only once its facts fit", async () => {
  const flat = await canvas([view("a", { note: { text: "a" } }, at(40, 40, 200, 200))], { assets: [model()], files: { [BLOB]: plate() } });
  assert.deepEqual([flat.loads(), flat.made.viewports.loaded, flat.home.asked("asset")], [0, false, []]);
  // A scene that is far from the view loads nothing either.
  flat.home.says("canvas.changes", batch(5, [view("yard", { scene: {} }, { changed: 5, ...at(90_000, 90_000, 640, 400) }), view("bracket", { model: { asset: "bracket_r4" } }, { inside: "yard", changed: 5 })]));
  await settle(8);
  assert.deepEqual([flat.loads(), flat.home.asked("asset")], [0, []]);
  flat.made.camera.x = 90_300;
  flat.made.camera.y = 90_200;
  flat.made.resize();
  await settle(8);
  assert.deepEqual([flat.loads(), flat.made.viewports.loaded, flat.home.asked("asset"), flat.drawing.count("set")], [1, true, [{ blob: BLOB }], 1]);
});

test("a model whose facts do not fit this screen is a placeholder that says why, and no byte of it is asked for", async () => {
  const { home, drawing, node } = await canvas(yard(), { assets: [model({}, { drawn: 1_200_000 })], files: { [BLOB]: plate() } });
  await settle(8);
  assert.deepEqual([home.asked("asset"), drawing.did.find(([what]) => what === "set")], [[], ["set", "yard", ["bracket"], ["bracket"]]]);
  assert.equal(words(node("yard"), "cv-scene-note")[0], "“Bracket” isn’t drawn: This screen draws at most 500,000 triangles or 1,000,000 points or line indices per model. Triangles count twice toward the combined limit.");
});

test("a model that fits is read from its bytes, held to its own header, and counted in the ledger until its scene leaves the view", async () => {
  const opened = await canvas([], { assets: [model()] });
  opened.home.files.set(BLOB, { media: "glb", size: 100, bytes: plate() });
  opened.home.says("canvas.changes", batch(5, yard().map((node) => ({ ...node, changed: 5 })), [], [model()]));
  await settle(8);
  const { home, drawing, made, frame, node } = opened;
  assert.deepEqual([home.asked("asset"), drawing.count("model"), drawing.did.findLast(([what]) => what === "set")], [[{ blob: BLOB }], 1, ["set", "yard", ["bracket"], []]]);
  // What is counted is what was made for it: its points and their order.
  assert.equal(made.viewports.ledger.total, PLATE_BYTES);
  // One context draws every scene that is on the screen, each in its own region.
  (node("yard").classed("cv-content")[0] as Page).rect = { x: 40, y: 40, width: 640, height: 400 };
  frame();
  assert.deepEqual(drawing.did.findLast(([what]) => what === "frame"), ["frame", [["yard", 640, 400]]]);
  assert.equal(words(node("yard"), "cv-scene-note")[0], "");

  // A file that is not what its facts said is a placeholder too, by its own header.
  home.files.set(BLOB, { media: "glb", size: 4, bytes: Uint8Array.from([1, 2, 3, 4]).buffer });
  home.says("canvas.changes", batch(6, [view("other", { model: { asset: "other_1" } }, { inside: "yard", name: "Other", changed: 6 })], [], [model({ asset: "other_1", blob: `sha256:${"0".repeat(64)}` })]));
  home.files.set(`sha256:${"0".repeat(64)}`, { media: "glb", size: 4, bytes: Uint8Array.from([1, 2, 3, 4]).buffer });
  await settle(8);
  assert.match(words(node("yard"), "cv-scene-note")[0] ?? "", /^“Other” isn’t drawn: It isn’t a glTF file\.$/);

  home.says("canvas.changes", batch(7, [], [{ node: "yard", at: 7 }, { node: "bracket", at: 7 }, { node: "other", at: 7 }]));
  await settle(8);
  assert.deepEqual([made.viewports.ledger.total, drawing.did.some(([what]) => what === "model let go"), drawing.did.findLast(([what]) => what === "drop")], [0, true, ["drop", "yard"]]);
});

test("one scene alone fills the stage in the same context, and is given back to the board", async () => {
  const { root, stage, node, loads, made } = await canvas(yard(), { assets: [model()], files: { [BLOB]: plate() } });
  await settle(8);
  const alone = root.classed("cv-alone")[0] as Page;
  node("yard").button("Look at 3D scene on the whole stage").click();
  assert.deepEqual([alone.hidden, stage.hidden, node("yard").parentElement === alone, node("yard").style.width], [false, true, true, ""]);
  // Looking elsewhere on the board does not take it away.
  made.camera.x = 70_000;
  made.resize();
  assert.equal(node("yard").parentElement === alone, true);
  made.camera.x = 500;
  alone.button("Back to the canvas").click();
  assert.deepEqual([alone.hidden, stage.hidden, node("yard").style.width, loads()], [true, false, "640px", 1]);
});

test("a lost context leaves each scene its last picture, is made again from the document, and stops asking after three losses or five seconds", async () => {
  const { home, drawing, made, node, time, root } = await canvas(yard(), { assets: [model()], files: { [BLOB]: plate() } });
  await settle(8);
  const poster = () => (node("yard").classed("cv-poster")[0] as Page).hidden;
  made.viewports.contextLost();
  assert.deepEqual([poster(), made.viewports.stopped], [false, false]);
  const asked = home.asked("asset").length;
  made.viewports.contextRestored();
  await settle(8);
  // Everything on the graphics card is made again, and its assets are asked for again.
  assert.deepEqual([home.asked("asset").length, drawing.count("dispose"), poster(), made.viewports.stopped], [asked + 1, 1, true, false]);

  // None restored within five seconds: a control to draw again, and nothing by itself.
  made.viewports.contextLost();
  time.pass(RESTORE_MS);
  assert.deepEqual([made.viewports.stopped, root.tagged("button").some((button) => button.textContent === "Draw 3D again")], [true, true]);
  made.viewports.contextRestored();
  await settle(8);
  assert.equal(made.viewports.stopped, true);
  root.button("Draw 3D again").click();
  await settle(8);
  assert.deepEqual([made.viewports.stopped, poster()], [false, true]);

  // Three within a minute: it stops at once.
  for (let loss = 0; loss < LOSSES - 2; loss++) {
    made.viewports.contextLost();
    made.viewports.contextRestored();
    await settle(8);
  }
  made.viewports.contextLost();
  assert.equal(made.viewports.stopped, true);
});

test("hiding the app and losing the context each wait their own time, in whichever order they come", async () => {
  // Lost, then hidden and shown again within the five seconds: the wait for the context still ends in the way to draw again.
  const first = await canvas(yard(), { posture: "hand", assets: [model()], files: { [BLOB]: plate() } });
  await settle(8);
  first.made.viewports.contextLost();
  first.made.viewports.hidden();
  first.made.viewports.shownAgain();
  first.time.pass(RESTORE_MS);
  assert.deepEqual([first.made.viewports.stopped, first.root.tagged("button").some((button) => button.textContent === "Draw 3D again")], [true, true]);

  // On a desk hiding lets go of nothing, and showing the app again used to end the wait for the context all the same.
  const desk = await canvas(yard(), { assets: [model()], files: { [BLOB]: plate() } });
  await settle(8);
  desk.made.viewports.contextLost();
  desk.made.viewports.hidden();
  desk.made.viewports.shownAgain();
  desk.time.pass(RESTORE_MS);
  assert.equal(desk.made.viewports.stopped, true);

  // Hidden, then lost: in a hand what is on the graphics card is still let go of after its half minute, and the context is still waited for no longer than its own time.
  const second = await canvas(yard(), { posture: "hand", assets: [model()], files: { [BLOB]: plate() } });
  await settle(8);
  second.made.viewports.hidden();
  second.made.viewports.contextLost();
  assert.equal(second.made.viewports.ledger.total, PLATE_BYTES);
  second.time.pass(RESTORE_MS);
  assert.deepEqual([second.made.viewports.stopped, second.made.viewports.ledger.total], [true, PLATE_BYTES]);
  second.time.pass(HIDDEN_MS - RESTORE_MS);
  assert.deepEqual([second.made.viewports.ledger.total, second.drawing.count("model let go")], [0, 1]);
});

test("when the home goes out of reach every other screen is cleared at once, and what is shown is read-only", async () => {
  const { home, made, root } = await canvas([view("a", { note: { text: "a" } }, at(40, 40, 200, 200))]);
  home.says("canvas.presence", { you: 1, here: [{ screen: 2, person: "per_ana", now: { picked: ["a"] } }], left: [], done: true });
  assert.equal(made.presence.others.length, 1);
  made.reach(false);
  assert.deepEqual([made.presence.others.length, made.store.away, words(root, "cv-standing")], [0, true, ["Out of reach. You see what was here last."]]);
  made.store.write([{ remove: "a" }]);
  await settle();
  assert.deepEqual([home.asked("canvas.apply"), root.classed("cv-notices")[0]?.textContent], [[], "This CYFR can’t be reached. Nothing was changed."]);
});

const pointer = (stage: Page, type: string, x: number, y: number, more: object = {}) => stage.dispatch(type, { pointerId: 1, pointerType: "mouse", button: 0, clientX: x, clientY: y, target: stage, ...more });
const ring = (more: Partial<NodeView> = {}) => view("ring", { shape: { form: "ellipse" } }, { ...at(100, 100, 160, 96), ...more });

/** The mouse on what a node says: it goes down there, to `to`, and up again. */
const drags = (stage: Page, target: Page, from: [number, number], to: [number, number], more: object = {}) => {
  for (const [type, [x, y]] of [["pointerdown", from], ["pointermove", to], ["pointerup", to]] as const) pointer(stage, type, x, y, { target, ...more });
};

test("a mouse on the words of a node moves it, again and again, also once it was clicked, and selects them by a double click", async (t) => {
  const all: Page[] = [];
  const selection = { isCollapsed: true, selectAllChildren: (of: Page) => void (all.push(of), (selection.isCollapsed = false)), removeAllRanges: () => void (selection.isCollapsed = true) };
  Object.assign(globalThis, { getSelection: () => selection });
  t.after(() => Reflect.deleteProperty(globalThis, "getSelection"));
  const kinds: NodeView["is"][] = [{ note: { text: "Words" } }, { markdown: { text: "Words" } }, { table: { columns: [{ key: "a" }], rows: [{ key: "r", cells: ["Words"] }] } }, { chart: { title: "Words", series: [{ key: "a", values: [1] }] } }, { image: { asset: "gone" } }];
  for (const is of kinds) {
    const { home, stage, node, made } = await canvas([view("one", is, at(100, 100, 200, 100))], { answers: { "canvas.apply": { changed: { revision: 4, newer: [], more: 0 } } } });
    const words = () => (node("one").classed("cv-content")[0] as Page).all.at(-1) as Page;
    const sent = () => home.asked("canvas.apply").map(({ ops }) => ops[0].set.rect.x);
    drags(stage, words(), [150, 150], [190, 170]);
    await settle();
    drags(stage, words(), [150, 150], [130, 170]);
    await settle();
    assert.deepEqual([sent(), node("one").classList.contains("cv-selects"), made.pointing()?.nodes], [[140, 80], false, ["one"]], Object.keys(is)[0]);
    // Clicked, and not moved.
    const clicks = (nth = 1) => {
      drags(stage, words(), [150, 150], [151, 150]);
      pointer(stage, "click", 151, 150, { target: words(), detail: nth });
      if (nth === 2) pointer(stage, "dblclick", 151, 150, { target: words(), detail: nth });
    };
    const selects = () => node("one").classList.contains("cv-selects");
    clicks();
    assert.equal(selects(), false);
    drags(stage, words(), [150, 150], [190, 170]);
    await settle();
    assert.deepEqual(sent().slice(2), [140]);
    // Clicked twice, the words are the mouse's, until they are clicked once more.
    clicks();
    clicks(2);
    assert.deepEqual([selects(), all.at(-1) === node("one").classed("cv-content")[0]], [true, true]);
    drags(stage, words(), [150, 150], [190, 170]);
    // What was selected was let go of as the mouse went down, and the browser selects what was drawn across.
    assert.equal(selection.isCollapsed, true);
    selection.isCollapsed = false;
    pointer(stage, "click", 190, 170, { target: words(), detail: 1 });
    await settle();
    assert.deepEqual([sent().length, selects()], [3, true]);
    clicks();
    assert.equal(selects(), false);
    // By what is no word of it, it is moved all the same, and its words move it again.
    clicks();
    clicks(2);
    drags(stage, node("one").classed("cv-strip")[0] as Page, [150, 90], [160, 90]);
    drags(stage, words(), [150, 150], [170, 150]);
    await settle(4);
    assert.deepEqual([sent().slice(3), selects()], [[110, 130], false]);
  }
});

test("what is let go of comes over what would cover it, and over nothing smaller; several keep their order", async () => {
  const [note, box] = [{ note: { text: "Words" } }, { box: { title: "Box" } }] as NodeView["is"][];
  const nodes = [
    view("older", note as NodeView["is"], { ...at(0, 0, 100, 100), order: 1 }), view("other", note as NodeView["is"], { ...at(0, 120, 100, 100), order: 2 }), view("tray", box as NodeView["is"], { ...at(300, 0, 300, 300), order: 3 }),
    view("small", note as NodeView["is"], { ...at(400, 100, 60, 60), order: 4 }), view("away", box as NodeView["is"], { ...at(300, 400, 300, 300), order: 5 }),
  ];
  const drag = async (id: string, from: [number, number], by: [number, number], first?: string) => {
    const { home, stage, node } = await canvas(nodes, { answers: { "canvas.apply": { changed: { revision: 4, newer: [], more: 0 } } } });
    const words = (of: string) => node(of).classed("cv-content")[0] as Page;
    if (first !== undefined) drags(stage, words(first), from, from);
    drags(stage, words(id), from, [from[0] + by[0], from[1] + by[1]], { shiftKey: first !== undefined });
    await settle();
    return home.asked("canvas.apply").at(-1)?.ops.flatMap((op: Record<string, { node: string; at: object }>) => (op.place ? [[op.place.node, op.place.at]] : []));
  };
  // Onto the box and what is smaller: over the box alone, which is the last that covers it.
  assert.deepEqual(await drag("older", [50, 50], [320, 60]), [["older", { after: "tray" }]]);
  // Where nothing covers it, it keeps its place.
  assert.deepEqual(await drag("older", [50, 50], [100, 0]), []);
  // A box that is moved stays under what is smaller, and comes over one as large.
  assert.deepEqual(await drag("tray", [310, 290], [10, 10]), []);
  assert.deepEqual(await drag("tray", [310, 290], [0, 200]), [["tray", { after: "away" }]]);
  // With something smaller on it, it comes over nothing that lies behind that.
  assert.deepEqual(await drag("tray", [310, 290], [0, 110]), []);
  // Two at once, one after the other as before.
  assert.deepEqual(await drag("other", [50, 150], [300, 0], "older"), [["older", { after: "tray" }], ["other", { after: "older" }]]);
});

test("a control, a scrollbar and a locked node keep the mouse, and a finger on words moves nothing", async () => {
  const [face, answers] = [fixtureDigest(1), { "canvas.apply": APPLIED }];
  const nodes = [lunch(face), view("wide", { slider: { label: "Wide", value: 4 } }, { ...at(500, 40, 200, 60), face }), view("on", { toggle: { label: "On" } }, { ...at(500, 140, 200, 60), face }), view("go", { button: { label: "Go" } }, { ...at(500, 240, 200, 60), face }), view("fixed", { note: { text: "Words" } }, { ...at(500, 340, 200, 100), locked: true }), view("long", { note: { text: "Words" } }, at(500, 480, 200, 100))];
  const { home, stage, node, made } = await canvas(nodes, { answers });
  for (const id of ["lunch", "wide", "on", "go", "fixed"]) for (const target of [node(id).classed("cv-content")[0] as Page, ...(node(id).classed("cv-content")[0] as Page).all]) drags(stage, target, [600, 100], [640, 130]);
  const content = node("long").classed("cv-content")[0] as Page;
  Object.assign(content, { clientWidth: 185, clientHeight: 100 });
  drags(stage, content, [692, 500], [692, 540], { offsetX: 192, offsetY: 20 });
  drags(stage, content, [600, 500], [640, 540], { button: 2, offsetX: 100, offsetY: 20 });
  drags(stage, content, [600, 500], [640, 540], { pointerType: "touch", offsetX: 100, offsetY: 20 });
  await settle();
  assert.deepEqual([home.asked("canvas.apply"), made.camera.x, made.camera.y], [[], 500, 300]);
  // Beside the scrollbar the same words move it, once nothing is picked out.
  drags(stage, stage, [900, 50], [900, 50]);
  drags(stage, content, [600, 500], [640, 540], { offsetX: 100, offsetY: 20 });
  await settle();
  assert.deepEqual(home.asked("canvas.apply").map(({ ops }) => ops), [[{ set: { node: "long", rect: { x: 540, y: 520, w: 200, h: 100 } } }]]);
});

test("an item is removed by its line, or by Delete once it is picked out on the board or in the outline, and Undo is there once there is something to take back", async () => {
  const taken = (home: FakeHome) => home.asked("canvas.apply").map(({ ops }) => ops.map((op: { remove: string }) => op.remove));
  const { home, root, stage, node } = await canvas([view("a", { note: { text: "A" } }, at(100, 100, 100, 100)), view("ring", { shape: { form: "ellipse" } }, at(500, 100, 100, 100)), view("ring2", { shape: { form: "ellipse" } }, at(650, 100, 100, 100)), view("fixed", { note: { text: "F" } }, { ...at(850, 100, 100, 100), locked: true }), lunch(fixtureDigest(1))], { answers: { "canvas.apply": APPLIED } });
  assert.equal(root.button("Undo").disabled, true);
  // One that is locked offers nothing.
  assert.equal(node("fixed").classed("cv-remove").length, 0);
  // Nothing is picked out: Delete is nobody's.
  stage.dispatch("keydown", { key: "Delete" });
  const element = root as Page;
  const deletes = (target: Page, key = "Delete") => element.dispatch("keydown", { key, target });
  deletes(stage);
  await settle();
  assert.deepEqual(taken(home), []);
  node("a").button("Remove A").click();
  await settle();
  assert.deepEqual([taken(home), document.activeElement], [[["a"]], stage]);
  // Several that are only painted, by a Mac's Delete.
  drags(stage, stage, [450, 50], [800, 250]);
  deletes(stage, "Backspace");
  await settle();
  assert.deepEqual(taken(home)[1], ["ring", "ring2"]);
  // Where a person types, or at a button, it is that one's own.
  deletes(node("lunch").tagged("input")[0] as Page);
  deletes(root.button("Fit"));
  deletes(root.classed("cv-add")[0]?.tagged("textarea")[0] as Page);
  await settle();
  assert.equal(taken(home).length, 2);
  deletes(root.classed("cv-outline")[0]?.tagged("ul")[0] as Page);
  await settle();
  assert.equal(taken(home).length, 3);

  // What a hand just did here is there to be taken back.
  assert.equal(root.button("Undo").disabled, false);
  root.button("Undo").click();
  await settle();
  assert.deepEqual([home.asked("canvas.apply").at(-1)?.ops, root.button("Undo").disabled], [[{ undo: 5 }], true]);
});

test("a mouse that takes hold of one of several that are picked out moves them all, and one that left the board before it moved holds nothing", async () => {
  const { home, stage, node, made } = await canvas([view("a", { note: { text: "A" } }, at(100, 100, 100, 100)), view("b", { note: { text: "B" } }, at(300, 100, 100, 100))], { answers: { "canvas.apply": APPLIED } });
  const words = (id: string) => node(id).classed("cv-text")[0] as Page;
  drags(stage, stage, [50, 50], [450, 250]);
  assert.deepEqual(made.pointing()?.nodes, ["a", "b"]);
  drags(stage, words("b"), [350, 150], [360, 170]);
  await settle();
  assert.deepEqual(home.asked("canvas.apply")[0]?.ops.map(({ set }: { set: { node: string; rect: { x: number; y: number } } }) => [set.node, set.rect.x, set.rect.y]), [["a", 110, 120], ["b", 310, 120]]);
  pointer(stage, "pointerdown", 150, 150, { target: words("a") });
  pointer(stage, "pointermove", 152, 150, { target: words("a") });
  stage.dispatch("pointerleave", { pointerId: 1, pointerType: "mouse" });
  pointer(stage, "pointermove", 400, 400);
  await settle();
  assert.deepEqual([home.asked("canvas.apply").length, made.store.view("a")?.rect?.x], [1, 110]);
});

test("a hand that holds a node lets go of nothing once the node is another of its name", async () => {
  const { home, made, stage } = await canvas([ring()], { answers: { "canvas.apply": { applied: { revision: 9, replaced: [], more: 0 } } } });
  pointer(stage, "pointerdown", 150, 150);
  pointer(stage, "pointermove", 190, 170);
  assert.deepEqual(made.store.view("ring")?.rect, { x: 140, y: 120, w: 160, h: 96 });
  // The ring is removed and another is drawn under its name while it is held.
  home.says("canvas.changes", batch(6, [ring({ made: 6, changed: 6, ...at(500, 400, 160, 96) })], [{ node: "ring", at: 5 }]));
  assert.deepEqual([made.store.view("ring")?.rect, made.pointing()], [{ x: 500, y: 400, w: 160, h: 96 }, undefined]);
  pointer(stage, "pointermove", 230, 190);
  pointer(stage, "pointerup", 230, 190);
  await settle();
  assert.deepEqual([home.asked("canvas.apply"), made.store.view("ring")?.rect], [[], { x: 500, y: 400, w: 160, h: 96 }]);
});

test("a second finger ends what the first one held: the node is back where its home has it, and nothing is written", async () => {
  const { home, made, stage, time } = await canvas([ring()], { answers: { "canvas.apply": { applied: { revision: 9, replaced: [], more: 0 } } } });
  home.says("canvas.presence", { you: 1, here: [], left: [], done: true });
  const finger = (type: string, id: number, x: number, y: number) => pointer(stage, type, x, y, { pointerId: id, pointerType: "touch" });
  // A tap picks it out, and then one finger holds it.
  finger("pointerdown", 1, 150, 150);
  finger("pointerup", 1, 150, 150);
  finger("pointerdown", 1, 150, 150);
  finger("pointermove", 1, 190, 170);
  assert.deepEqual(made.store.view("ring")?.rect, { x: 140, y: 120, w: 160, h: 96 });
  finger("pointerdown", 2, 400, 300);
  assert.deepEqual(made.store.view("ring")?.rect, { x: 100, y: 100, w: 160, h: 96 });
  finger("pointermove", 2, 460, 300);
  finger("pointerup", 1, 190, 170);
  finger("pointerup", 2, 460, 300);
  time.pass(200);
  await settle();
  assert.deepEqual([home.asked("canvas.apply"), made.store.view("ring")?.rect, home.asked("canvas.tell").at(-1)?.now.drags, made.camera.zoom !== 1], [[], { x: 100, y: 100, w: 160, h: 96 }, undefined, true]);
});

test("what an input method composes in a form that is replaced is typed into nothing: the form of that name is drawn at once", async () => {
  const { home, made, node } = await canvas([lunch(fixtureDigest(1))]);
  const first = node("lunch");
  const dish = first.tagged("input")[0] as Page;
  first.dispatch("compositionstart");
  home.says("canvas.changes", batch(6, [view("lunch", { form: FORM }, { ...at(40, 40, 360, 400), face: fixtureDigest(9), made: 6, changed: 6 })], [{ node: "lunch", at: 5 }]));
  await settle();
  // The old element is off the page, and what it still hears is nobody's.
  assert.equal(node("lunch") === first, false);
  dish.value = "composed for the form that is gone";
  dish.dispatch("input");
  first.dispatch("compositionend");
  await settle();
  assert.deepEqual([made.store.draft("lunch"), node("lunch").tagged("input")[0]?.value], [undefined, ""]);
});

test("entering a form picks nothing out and tells nobody, and what became of a sending is said beside the form as it is drawn then", async () => {
  const sent = later<unknown>();
  const { home, made, stage, node, pointed, time } = await canvas([lunch(fixtureDigest(1))], { answers: { "canvas.act": () => sent.promise } });
  home.says("canvas.presence", { you: 1, here: [], left: [], done: true });
  const dish = node("lunch").tagged("input")[0] as Page;
  stage.dispatch("pointerdown", { pointerId: 1, pointerType: "mouse", button: 0, clientX: 60, clientY: 120, target: dish });
  time.pass(200);
  await settle();
  assert.deepEqual([made.pointing(), pointed, home.asked("canvas.tell").some(({ now }) => now.picked)], [undefined, [], false]);
  dish.value = "Soup";
  dish.dispatch("input");
  const before = node("lunch");
  before.button("Order").click();
  await settle();
  // While it is on its way the form is drawn anew, with its button held.
  assert.deepEqual([node("lunch") === before, node("lunch").button("Order").disabled], [false, true]);
  sent.resolve({ acted: { revision: 5, told: false } });
  await settle();
  assert.deepEqual([words(node("lunch"), "cv-status"), words(before, "cv-status")], [["Saved for everyone. No Aqua was told."], [""]]);
});

test("a slider someone else holds says who holds it and where, before they let go", async () => {
  const dim = view("dim", { slider: { label: "Dim", value: 40, least: 0, most: 100, unit: "percent" } }, { ...at(40, 120, 320, 64), face: fixtureDigest(16) });
  const { home, node } = await canvas([dim]);
  home.says("canvas.presence", { you: 1, here: [{ screen: 2, person: "per_ana", now: { moves: { node: "dim", value: 65 } } }], left: [], done: true });
  assert.deepEqual(words(node("dim"), "cv-moving"), ["Ana: 65 %"]);
  home.says("canvas.presence", { here: [{ screen: 2, person: "per_ana", now: {} }], left: [] });
  assert.deepEqual(words(node("dim"), "cv-moving"), [""]);
});

test("what a box holds is cut where it reaches past the box, and the strip beside it never is", async () => {
  const nodes = [view("plan", { box: { title: "Plan" } }, at(40, 40, 320, 200)), view("top", { button: { label: "Go" } }, { inside: "plan", face: fixtureDigest(16), ...at(16, 4, 160, 40) }), view("low", { note: { text: "long" } }, { inside: "plan", ...at(200, 150, 200, 100) })];
  const { node } = await canvas(nodes);
  // A child near the box's top edge has its strip above it, outside the box's own box: nothing of the box clips it.
  const [top, low] = [node("top"), node("low")];
  assert.deepEqual([(top.classed("cv-content")[0] as Page).style.clipPath, (top.classed("cv-strip")[0] as Page).style.clipPath, (node("plan").classed("cv-inside")[0] as Page).style.clipPath], ["", undefined, undefined]);
  // One that reaches past the right and the bottom is cut there, by so much.
  assert.equal((low.classed("cv-content")[0] as Page).style.clipPath, "inset(0px 80px 50px 0px)");
});

test("a box that shows a tile of the thread is read where it stands, says who put it, and is answered once it is opened whole", async () => {
  const asks = { tile: fixtureId("til", 1), by: "per_ana", holds: "0".repeat(16), key: "T4", revision: 1, tile_kind: "question", title: "Where should it run?", text: "", mark: "open", stands: "open", waits: true, asks: "one", choices: ["Netlify", "Fly"], question: "3f9a0c1d2e4b5a69", after: [], made_at: 1 };
  const nodes = [view("ask", { box: { title: "Hosting", shows: fixtureId("til", 1) } }, { ...at(40, 40, 320, 300), by: { person: "per_ben", through: "hand" } }), view("lost", { box: { shows: fixtureId("til", 9) } }, at(400, 40, 320, 200))];
  const refused = Object.assign(new Error("This tile is no longer in the thread."), { name: "Refused" });
  const { node, home, made, root } = await canvas(nodes, { shared: false, answers: { "tile.list": ({ tile }: { tile: string }) => (tile === fixtureId("til", 1) ? { tiles: { tiles: [asks] } } : refused), "tile.act": { acted: { tiles: [{ tile: fixtureId("til", 1), revision: 2 }] } } } });
  await settle();
  const shown = node("ask").classed("tile-view")[0] as Page;
  assert.deepEqual([home.asked("tile.list")[0], node("ask").tagged("h3").map((title) => title.textContent)], [{ thread: THREAD, tile: fixtureId("til", 1) }, ["Hosting", "Where should it run?"]]);
  // Ben drew the node, and Ana's Aqua put the tile it shows: each is said.
  assert.deepEqual([words(node("ask"), "cv-by"), words(shown, "by")], [["Drawn by Ben"], ["Created by Ana’s Aqua"]]);
  // What a node leaves room for may be less than the tile says: nothing is pressed there, and the way to all of it stands in the strip, which nothing cuts.
  const strip = node("ask").classed("cv-strip")[0] as Page;
  assert.deepEqual([shown.tagged("input").length, shown.tagged("button").length, (node("ask").classed("cv-content")[0] as Page).all.includes(strip.button("Open in full")), strip.classList.contains("cv-told")], [0, 0, false, true]);
  strip.button("Open in full").click();
  const whole = root.classed("cv-acts").find((panel) => panel.getAttribute("aria-label") === "Tile") as Page;
  assert.deepEqual([whole.hidden, whole.tagged("h3")[0]?.textContent, whole.classed("tile-choice").map((choice) => choice.textContent)], [false, "Where should it run?", ["Netlify", "Fly"]]);
  (whole.tagged("input")[1] as Page).checked = true;
  // Whoever is called something else by now is said so in both drawings, and what was picked stays.
  NAMES.per_ana = "Anna";
  made.named();
  NAMES.per_ana = "Ana";
  assert.deepEqual([words(shown, "by"), words(whole, "by"), (whole.tagged("input")[1] as Page).checked], [["Created by Anna’s Aqua"], ["Created by Anna’s Aqua"], true]);
  whole.button("Answer").click();
  await settle(8);
  assert.deepEqual(home.asked("tile.act"), [{ thread: THREAD, acts: [{ answer: { tile: fixtureId("til", 1), question: "3f9a0c1d2e4b5a69", picked: [1] } }] }]);
  // What the home took is final in both drawings.
  assert.deepEqual([shown.classed("pill").length, whole.tagged("input").length], [0, 0]);
  whole.button("Close").click();
  assert.deepEqual([whole.hidden, whole.children.length], [true, 0]);
  // One that could not be read is a failure with the way to try again, and never a box that looks whole.
  assert.equal(node("lost").classed("tile-head")[0]?.textContent, "This couldn’t be read.Try again");
  // A canvas that is closed draws its tiles no more: nothing of them is read again.
  const read = home.asked("tile.list").length;
  made.end?.();
  node("lost").button("Try again").click();
  assert.equal(home.asked("tile.list").length, read);
});

const picture = (width: number, height: number): Asset => ({ asset: "photo", blob: BLOB, media: "png", size: 33, texture_bytes: Math.ceil((width * height * 16) / 3), width, height });
const photo = view("pic", { image: { asset: "photo", says: "The yard in spring" } }, at(40, 40, 640, 480));

test("a picture of the board is held to its own first bytes and decoded at the size a hand holds it", async () => {
  const sizes: ImageBitmapOptions[] = [];
  const bitmap = async (_: unknown, sized: ImageBitmapOptions) => (sizes.push(sized), { close() {} }) as ImageBitmap;
  const hand = await canvas([photo], { posture: "hand", assets: [picture(4096, 2048)], files: { [BLOB]: png(4096, 2048).buffer as ArrayBuffer }, bitmap });
  await settle(8);
  // The list says a picture in words, and reads nothing of it.
  assert.deepEqual([hand.node("pic").classed("cv-content")[0]?.textContent, hand.home.asked("asset")], ["“The yard in spring”: picture, on the canvas.", []]);
  hand.root.button("Canvas").click();
  await settle(8);
  assert.deepEqual(sizes, [{ resizeWidth: 2048, resizeHeight: 1024, resizeQuality: "high" }]);
  assert.doesNotMatch(hand.root.textContent, /isn’t drawn/);
  const desk = await canvas([photo], { assets: [picture(4096, 2048)], files: { [BLOB]: png(4096, 2048).buffer as ArrayBuffer }, bitmap });
  await settle(8);
  assert.deepEqual([sizes[1], desk.root.all.some((element) => element.getAttribute("data-node") === "pic")], [{}, false]);
});

test("a picture that is not what its facts said, or cannot be decoded, is a labeled refusal and never an empty place", async () => {
  // Its facts say a small picture. Its own first bytes say one no canvas takes.
  const lying = await canvas([photo], { assets: [picture(640, 480)], files: { [BLOB]: png(9000, 480).buffer as ArrayBuffer }, bitmap: async () => assert.fail("it isn’t decoded") });
  await settle(8);
  assert.deepEqual(words(lying.node("pic"), "cv-placeholder"), ["“The yard in spring” isn’t drawn: One of its pictures is larger than 4096 pixels an edge."]);
  const broken = await canvas([photo], { assets: [picture(640, 480)], files: { [BLOB]: png(640, 480).buffer as ArrayBuffer }, bitmap: async () => Promise.reject(new Error("corrupt")) });
  await settle(8);
  assert.deepEqual(words(broken.node("pic"), "cv-placeholder"), ["“The yard in spring” isn’t drawn: its picture couldn’t be read."]);
  const none = await canvas([photo], { assets: [picture(640, 480)], files: { [BLOB]: Uint8Array.from([1, 2, 3, 4, 5, 6, 7, 8]).buffer }, bitmap: async () => assert.fail("it isn’t decoded") });
  await settle(8);
  assert.match(none.node("pic").textContent, /a format that isn’t drawn here/);
});

test("a disconnected image is read and decoded again when the same canvas recovers", async () => {
  const first = later<void>();
  const bytes = png(640, 480).buffer as ArrayBuffer;
  let requests = 0;
  let decoded = 0;
  const { made, root } = await canvas([photo], {
    assets: [picture(640, 480)],
    async asset() {
      if (++requests === 1) {
        await first.promise;
        throw refusal("not_granted", "You can’t see this right now.", "forbidden");
      }
      return { media: "png", size: bytes.byteLength, bytes };
    },
    bitmap: async () => (++decoded, { close() {} }) as ImageBitmap,
  });
  first.resolve();
  await settle();
  assert.match(root.textContent, /its picture couldn’t be read/);
  made.reach(false);
  made.reach(true);
  await settle();
  assert.deepEqual([requests, decoded], [2, 1]);
  assert.doesNotMatch(root.textContent, /isn’t drawn/);
  made.end?.();
});

test("every node that shows one file draws one picture of it, counted once, and it is let go of when none of them is near", async () => {
  const closed: number[] = [];
  let decoded = 0;
  const wall = Array.from({ length: 12 }, (_, nth) => view(`pic${nth}`, { image: { asset: "photo", says: `Yard ${nth}` } }, at(40 + nth * 60, 40, 50, 50)));
  const { made, home, node } = await canvas(wall, { assets: [picture(1024, 512)], files: { [BLOB]: png(1024, 512).buffer as ArrayBuffer }, bitmap: async () => (decoded++, { close: () => void closed.push(decoded) }) as ImageBitmap });
  await settle(8);
  const { ledger } = made.viewports;
  assert.deepEqual([home.asked("asset").length, decoded, ledger.total], [1, 1, 1024 * 512 * 4]);
  // Looked at elsewhere, nothing of it is held. Looked at again, it is read again.
  made.camera.x = 70_000;
  made.resize();
  assert.deepEqual([closed.length, ledger.total], [1, 0]);
  made.camera.x = 500;
  made.resize();
  await settle(8);
  assert.deepEqual([home.asked("asset").length, decoded, ledger.total], [2, 2, 1024 * 512 * 4]);

  // A picture there is no room for is a placeholder that says so on each node that shows it, and is not decoded.
  ledger.limit = 1024 * 512 * 4 - 1;
  made.camera.x = 70_000;
  made.resize();
  made.camera.x = 500;
  made.resize();
  await settle(8);
  assert.deepEqual([decoded, ledger.total, words(node("pic0"), "cv-placeholder"), words(node("pic11"), "cv-placeholder")], [2, 0, ["“Yard 0” isn’t drawn: this screen has no memory left for its picture."], ["“Yard 11” isn’t drawn: this screen has no memory left for its picture."]]);
});

test("a picture of the board gives way to what is looked at after it, and says so", async () => {
  const OTHER = `sha256:${"7".repeat(64)}`;
  const closed: string[] = [];
  const nodes = [view("near", { image: { asset: "photo", says: "Near" } }, at(40, 40, 50, 50)), view("far", { image: { asset: "far_1", says: "Far" } }, at(70_000, 40, 50, 50)), view("stays", { note: { text: "n" } }, at(40, 200, 5, 5))];
  const { made, node } = await canvas(nodes, { assets: [picture(1024, 512), { ...picture(1024, 512), asset: "far_1", blob: OTHER }], files: { [BLOB]: png(1024, 512).buffer as ArrayBuffer, [OTHER]: png(1024, 512).buffer as ArrayBuffer }, bitmap: async (blob) => ({ close: () => void closed.push(String(blob.size)) }) as ImageBitmap });
  await settle(8);
  const { ledger } = made.viewports;
  // A scene that needs the room takes it: the picture is closed, counted no more, and says why it is not drawn.
  const before = closed.length;
  assert.deepEqual([ledger.total, ledger.reserve("yard", ledger.limit, () => {})], [1024 * 512 * 4, true]);
  await settle(8);
  assert.deepEqual([closed.length - before, ledger.total - ledger.of("yard"), words(node("near"), "cv-placeholder")], [1, 0, ["“Near” isn’t drawn: its picture was unloaded to make room for what you are looking at."]]);
  // Once the scene has let go of its room, the picture is there again.
  ledger.release("yard");
  await settle(8);
  assert.deepEqual([ledger.total, made.element.textContent.includes("isn’t drawn")], [1024 * 512 * 4, false]);
});

/** The bytes of a picture of 4,096 pixels an edge once it is decoded: a desk has room for eight. */
const VAST = 4096 * 4096 * 4;
/** `count` such pictures, each a file of its own, and a decoder that finishes each when the test has it. */
function vast(count: number) {
  const blobs = Array.from({ length: count }, (_, nth) => `sha256:${String(nth).padStart(64, "0")}`);
  const decodes: { finish(): void; fail(): void; isOver: boolean; isClosed: boolean }[] = [];
  /** The most that was decoded, or was being decoded, at once. */
  const most = { bytes: 0 };
  const bitmap = () =>
    new Promise<ImageBitmap>((done, fail) => {
      const decode = { isOver: false, isClosed: false, finish: () => ((decode.isOver = true), done({ close: () => void (decode.isClosed = true) } as ImageBitmap)), fail: () => ((decode.isOver = decode.isClosed = true), fail(new Error("corrupt"))) };
      decodes.push(decode);
      most.bytes = Math.max(most.bytes, decodes.filter(({ isClosed }) => !isClosed).length * VAST);
    });
  const finish = async () => {
    for (const decode of decodes) if (!decode.isOver) decode.finish();
    await settle(8);
  };
  return {
    decodes,
    most,
    finish,
    /** A picture of file `nth` at `x`, 20 units wide. */
    shows: (nth: number, x: number, y = 40) => view(`pic${nth}`, { image: { asset: `p${String(nth).padStart(2, "0")}`, says: `Picture ${nth}` } }, at(x, y, 20, 20)),
    more: { assets: blobs.map((blob, nth) => ({ ...picture(4096, 4096), asset: `p${String(nth).padStart(2, "0")}`, blob })), files: Object.fromEntries(blobs.map((blob) => [blob, png(4096, 4096).buffer as ArrayBuffer])), bitmap },
  };
}
/** Looks at the board with `x` in the middle of the screen. */
const looksAt = async (made: CanvasView, x: number) => {
  made.camera.x = x;
  made.resize();
  await settle(8);
};

test("no more is decoded at once than the screen has room for, however many pictures are near and however often they are looked away from", async () => {
  const wall = vast(64);
  const { made, root } = await canvas(Array.from({ length: 64 }, (_, nth) => wall.shows(nth, 40 + (nth % 16) * 30, 40 + Math.floor(nth / 16) * 30)), wall.more);
  const { ledger } = made.viewports;
  await settle(8);
  assert.deepEqual([wall.decodes.length, ledger.total], [8, 8 * VAST]);
  // Looking away calls no decoding off: each keeps its room until it has ended, and whoever looks again waits for the same one.
  for (let turn = 0; turn < 3; turn++) {
    await looksAt(made, 70_000);
    assert.deepEqual([wall.decodes.length, ledger.total], [8, 8 * VAST]);
    await looksAt(made, 500);
  }
  assert.equal(wall.decodes.length, 8);
  await wall.finish();
  assert.deepEqual([wall.decodes.length, wall.decodes.some(({ isClosed }) => isClosed), ledger.total, wall.most.bytes], [8, false, 8 * VAST, 8 * VAST]);
  assert.equal(root.classed("cv-placeholder").filter(({ textContent }) => /^“Picture \d+” isn’t drawn: this screen has no memory left for its picture\.$/.test(textContent)).length, 56);
  await looksAt(made, 70_000);
  assert.deepEqual([wall.decodes.every(({ isClosed }) => isClosed), ledger.total], [true, 0]);
});

test("a picture that is decoded only once nobody looks at it is let go of as it comes, with its room", async () => {
  const wall = vast(1);
  const { made } = await canvas([wall.shows(0, 40)], wall.more);
  await settle(8);
  await looksAt(made, 70_000);
  assert.equal(made.viewports.ledger.total, VAST);
  await wall.finish();
  assert.deepEqual([wall.decodes.map(({ isClosed }) => isClosed), made.viewports.ledger.total], [[true], 0]);
  // One whose canvas has ended meanwhile goes the same way.
  await looksAt(made, 500);
  made.end?.();
  await wall.finish();
  assert.deepEqual([wall.decodes.map(({ isClosed }) => isClosed), made.viewports.ledger.total], [[true, true], 0]);
});

test("a reading that fails after its picture was read anew takes nothing from the one there is, and a decoding that fails gives back its own room", async () => {
  const wall = vast(1);
  const bytes = png(4096, 4096).buffer as ArrayBuffer;
  let fails: (() => void) | undefined;
  let reads = 0;
  const { made, root } = await canvas([wall.shows(0, 40)], {
    ...wall.more,
    // The first reading hears of nothing that calls it off, and fails late.
    asset: () => (++reads === 1 ? new Promise((_, fail) => (fails = () => fail(new Error("too late")))) : Promise.resolve({ media: "png", size: bytes.byteLength, bytes })),
  });
  await looksAt(made, 70_000);
  await looksAt(made, 500);
  await wall.finish();
  assert.deepEqual([reads, wall.decodes.length, made.viewports.ledger.total], [2, 1, VAST]);
  fails?.();
  await settle(8);
  assert.deepEqual([made.viewports.ledger.total, wall.decodes[0]?.isClosed, /isn’t drawn/.test(root.textContent)], [VAST, false, false]);

  await looksAt(made, 70_000);
  await looksAt(made, 500);
  wall.decodes[1]?.fail();
  await settle(8);
  assert.deepEqual([made.viewports.ledger.total, words(root, "cv-placeholder")], [0, ["“Picture 0” isn’t drawn: its picture couldn’t be read."]]);
});

test("a picture there was no room for is drawn once it is on the screen and others are only near it, and two that are both looked at never take turns", async () => {
  const wall = vast(9);
  const { made, root, node } = await canvas(Array.from({ length: 9 }, (_, nth) => wall.shows(nth, nth * 24)), wall.more);
  const { ledger } = made.viewports;
  await settle(8);
  await wall.finish();
  assert.deepEqual([wall.decodes.length, words(root, "cv-placeholder")], [8, ["“Picture 8” isn’t drawn: this screen has no memory left for its picture."]]);
  // The ninth alone is on the screen, and the others are still within its margin.
  await looksAt(made, 690);
  await wall.finish();
  assert.deepEqual([wall.decodes.length, wall.decodes.filter(({ isClosed }) => isClosed).length, ledger.total, root.textContent.includes("“Picture 8” isn’t drawn")], [9, 1, 8 * VAST, false]);
  // All nine are looked at again: the one that made room says so, and nothing is read over and over.
  await looksAt(made, 500);
  await looksAt(made, 499);
  await wall.finish();
  assert.deepEqual([wall.decodes.length, ledger.total, words(node("pic0"), "cv-placeholder")], [9, 8 * VAST, ["“Picture 0” isn’t drawn: its picture was unloaded to make room for what you are looking at."]]);
});

test("a picture is decoded at the size its room was taken for, however the screen is held by the time its file is here", async () => {
  const bytes = png(4096, 4096).buffer as ArrayBuffer;
  const [hand, desk] = [2048 * 2048 * 4, VAST];
  for (const [from, to, first, then] of [["hand", "desk", hand, desk], ["desk", "hand", desk, hand]] as const) {
    let comes = later<void>();
    let reads = 0;
    /** What each decoding makes, and what is counted for it as it starts. */
    const decodes: number[][] = [];
    const opened = await canvas([photo], {
      posture: from,
      assets: [picture(4096, 4096)],
      async asset() {
        reads++;
        await comes.promise;
        return { media: "png", size: bytes.byteLength, bytes };
      },
      bitmap: async (_, { resizeWidth, resizeHeight }) => {
        decodes.push([(resizeWidth ?? 4096) * (resizeHeight ?? 4096) * 4, opened.made.viewports.ledger.total]);
        return { close() {} } as ImageBitmap;
      },
    });
    const { made, held, root } = opened;
    const { ledger } = made.viewports;
    const others = {};
    assert.ok(ledger.reserve(others, ledger.limit, () => {}));
    if (from === "hand") root.button("Canvas").click();
    comes.resolve();
    await settle(8);
    assert.deepEqual([reads, decodes], [1, []]);
    // There is room now, and it is asked for again. The screen is held another way before it is here, and nothing has told of that yet.
    comes = later();
    ledger.release(others);
    await settle(8);
    assert.deepEqual([reads, ledger.total], [2, first]);
    held.as = to;
    comes.resolve();
    await settle(8);
    assert.deepEqual([decodes, ledger.total], [[[first, first]], first]);
    // Once that is told of, it is decoded anew at the size this way holds it.
    made.resize();
    if (to === "hand") root.button("Canvas").click();
    await settle(8);
    assert.deepEqual([decodes.at(-1), ledger.total], [[then, then], then]);
    made.end?.();
  }
});

test("a picture is not read while the board is too far off to show it, and one that was read is kept as its person looks from further off", async () => {
  const wall = vast(1);
  // The whole of the board is looked at as it opens: a picture at its middle, and a note far to either side of it.
  const { made, home } = await canvas([wall.shows(0, -400), view("west", { note: { text: "w" } }, at(-70_000, 0, 50, 50)), view("east", { note: { text: "e" } }, at(70_000, 0, 50, 50))], wall.more);
  made.camera.zoom = 0.2;
  await looksAt(made, -400);
  assert.deepEqual(home.asked("asset"), []);
  made.camera.zoom = 1;
  await looksAt(made, -400);
  await wall.finish();
  made.camera.zoom = 0.2;
  await looksAt(made, -400);
  assert.deepEqual([home.asked("asset").length, wall.decodes.map(({ isClosed }) => isClosed), made.viewports.ledger.total], [1, [false], VAST]);
});

test("a picture that a group holds outside its own frame is drawn for as long as it is itself near the view", async () => {
  const wall = vast(1);
  const nodes = [view("set", { group: { title: "Set" } }, at(0, 40, 200, 200)), { ...wall.shows(0, 1000), inside: "set" }, view("lost", { image: { asset: "nowhere", says: "Lost" } }, { inside: "set", ...at(1000, 100, 50, 50) })];
  const { made, root, frame, copied, node } = await canvas(nodes, wall.more);
  await settle(8);
  await wall.finish();
  // The group is far outside the screen, and what it holds is in the middle of it.
  await looksAt(made, 1050);
  copied.length = 0;
  frame();
  assert.deepEqual([wall.decodes.map(({ isClosed }) => isClosed), copied.map(({ onto, from }) => [onto.getAttribute("class"), ...from])], [[false], [["cv-ink", 1000, 80, 20, 20]]]);
  // One that is not drawn says why there too.
  assert.deepEqual(words(node("lost"), "cv-placeholder"), ["“Lost” isn’t drawn: its picture isn’t on this canvas."]);
  await looksAt(made, 3000);
  assert.deepEqual([wall.decodes.map(({ isClosed }) => isClosed), made.viewports.ledger.total, root.classed("cv-placeholder").length], [[true], 0, 0]);
});

test("a picture that is looked at again while the home is out of reach says so, and is read once it is back", async () => {
  const wall = vast(1);
  const { made, root, home } = await canvas([wall.shows(0, 40)], wall.more);
  await settle(8);
  await wall.finish();
  made.reach(false);
  assert.doesNotMatch(root.textContent, /isn’t drawn/, "what is held is still drawn");
  await looksAt(made, 70_000);
  await looksAt(made, 500);
  assert.deepEqual([words(root, "cv-placeholder"), home.asked("asset").length], [["“Picture 0” isn’t drawn: its picture can’t be read while this CYFR is out of reach."], 1]);
  made.reach(true);
  await settle(8);
  await wall.finish();
  assert.deepEqual([words(root, "cv-placeholder"), home.asked("asset").length, made.viewports.ledger.total], [[], 2, VAST]);
});

const sized = (of: Page | undefined) => [(of as Page & { width: number }).width, (of as Page & { height: number }).height];
const sales = (id: string, x: number, y: number, w: number, h: number) => view(id, { chart: { title: "Sales", series: [{ key: "a", label: "A", values: [1, 2] }] } }, at(x, y, w, h));
/** Every chart's drawing, with the pixels it has. */
const plotted = (root: Page) => root.classed("cv-plot").map((plot) => ({ plot, surface: plot.tagged("canvas")[0] as Page, pixels: sized(plot.tagged("canvas")[0]).reduce((all, side) => all * (side ?? 0), 1) || 0 }));

test("a chart is drawn only while it is on the screen, and of one that reaches past the screen only what is seen of it", async () => {
  Object.assign(globalThis, { devicePixelRatio: 3 });
  try {
    const { root, made, frame } = await canvas(Array.from({ length: 256 }, (_, nth) => sales(`c${nth}`, 40, nth * 21_000, 20_000, 20_000)), { posture: "hand" });
    // The list as a hand lays it out: one under another, and scrolled by so much.
    const scrolled = (by: number) => {
      for (const [nth, { plot }] of plotted(root).entries()) plot.rect = { x: 12, y: nth * 400 - by, width: 351, height: 350 };
      root.classed("cv-body")[0]?.dispatch("scroll");
      frame();
      return plotted(root).flatMap(({ surface, pixels }, nth) => (pixels > 0 ? [[nth, ...sized(surface)]] : []));
    };
    assert.equal(plotted(root).length, 256);
    // At twice the screen's pixels at most, whatever the screen has.
    assert.deepEqual(scrolled(0), [[0, 702, 700], [1, 702, 400]]);
    assert.equal(made.viewports.ledger.total, (702 * 700 + 702 * 400) * 4);
    assert.deepEqual(scrolled(4100), [[10, 702, 500], [11, 702, 600]]);
    assert.equal(made.viewports.ledger.total, (702 * 500 + 702 * 600) * 4);
    const { style } = plotted(root)[10]?.surface as Page;
    assert.deepEqual([style.left, style.width, Number.parseFloat(style.top as string).toFixed(2), Number.parseFloat(style.height as string).toFixed(2)], ["0%", "100%", "28.57", "71.43"]);
    // On the board the longest side is held to its most, however wide the screen.
    root.button("Canvas").click();
    for (const name of ["cv-stage", "cv-body"]) (root.classed(name)[0] as Page).rect = { x: 0, y: 0, width: 3000, height: 600 };
    frame();
    (plotted(root)[0] as { plot: Page }).plot.rect = { x: -9000, y: -9000, width: 20_000, height: 20_000 };
    made.resize();
    frame();
    assert.deepEqual(sized(plotted(root)[0]?.surface), [2048, 410]);
    made.end?.();
    assert.equal(made.viewports.ledger.total, 0);
  } finally {
    Reflect.deleteProperty(globalThis, "devicePixelRatio");
  }
});

test("a chart says its names along the foot and round figures at the side, as far as they fit, and what its colours stand for", async () => {
  /** What is painted of a chart whose ground is `width` by `height`: the figures at its side, and the names along its foot. */
  const says = async (chart: Kinds["chart"], width: number, height: number) => {
    const { root, frame, painted } = await canvas([view("one", { chart }, at(0, 0, 480, 320))]);
    const { plot, surface } = plotted(root)[0] as { plot: Page; surface: Page };
    plot.rect = { x: 20, y: 60, width, height };
    frame();
    const mine = painted.filter(({ onto }) => onto === surface);
    const names = new Set(chart.along ?? []);
    const isName = (one: string) => names.has(one) || one.endsWith("…");
    return { figures: mine.filter(({ says }) => !isName(says)).map(({ says }) => says), names: mine.filter(({ says }) => isName(says)), legend: root.classed("cv-legend").flatMap((legend) => legend.tagged("li").map(({ textContent }) => textContent)) };
  };
  const names = ({ names }: { names: { says: string }[] }) => names.map(({ says }) => says);
  const week: Kinds["chart"] = { drawn_as: "bar", along: ["Mon", "Tue", "Wed", "Thu", "Fri"], series: [{ key: "v", label: "Visitors", values: [12, 18, 9, 15, 22] }] };
  const desk = await says(week, 448, 240);
  assert.deepEqual([desk.figures, names(desk), desk.legend], [["0", "5", "10", "15", "20", "25"], week.along, []]);
  // Each stands within the chart, and none on the one before.
  const spans = desk.names.map(({ says, x }) => [x - says.length * 3, x + says.length * 3] as const);
  assert.ok(spans.every(([left, right], nth) => left >= (spans[nth - 1]?.[1] ?? 0) && right <= 448));

  const costs: Kinds["chart"] = { drawn_as: "line", unit: "EUR", decimals: 2, along: ["January", "February", "March", "April", "May", "June"], series: [{ key: "wood", label: "Wood", values: [125_000, 98_000, 143_000, 90_000, 110_000, 170_000] }, { key: "glue", values: [-13_100, 28_000] }] };
  const wide = await says(costs, 448, 240);
  assert.deepEqual([wide.figures, names(wide), wide.legend], [["-500 EUR", "0 EUR", "500 EUR", "1000 EUR", "1500 EUR", "2000 EUR"], costs.along, ["Wood", "glue"]]);
  // With less room there are fewer of both, and last neither.
  const narrow = await says(costs, 200, 120);
  assert.deepEqual([narrow.figures, names(narrow)], [["-1000", "0", "1000", "2000"], ["January", "March", "May"]]);
  const least = await says(costs, 60, 60);
  assert.deepEqual([least.figures, names(least)], [[], []]);
  // Figures that need their digits keep them, and names that are too long are cut.
  assert.deepEqual((await says({ drawn_as: "bar", decimals: 1, series: [{ key: "a", values: [3, 11] }] }, 448, 240)).figures, ["0.0", "0.5", "1.0", "1.5"]);
  assert.deepEqual(names(await says({ drawn_as: "bar", along: ["Everything that was bought", "Glue"], series: [{ key: "a", values: [3, 11] }] }, 200, 240)), ["Everything…", "Glue"]);

  const day = await says({ drawn_as: "pie", unit: "h", decimals: 1, series: [{ key: "sleep", label: "Sleep", values: [75] }, { key: "work", values: [80] }] }, 448, 240);
  assert.deepEqual([day.figures, day.legend], [[], ["Sleep: 7.5 h", "work: 8.0 h"]]);
});

test("bars of many series stay within the place of their own name", async () => {
  const [names, series] = [30, 8];
  const { root, frame, filled } = await canvas([view("one", { chart: { drawn_as: "bar", series: Array.from({ length: series }, (_, nth) => ({ key: `s${nth}`, values: Array(names).fill(9) })) } }, at(0, 0, 480, 320))]);
  const { plot, surface } = plotted(root)[0] as { plot: Page; surface: Page };
  plot.rect = { x: 20, y: 60, width: 400, height: 240 };
  frame();
  const bars = filled.filter(({ onto }) => onto === surface).map(({ x, w }) => [x, x + w] as const).sort(([one], [other]) => one - other);
  assert.equal(bars.length, names * series);
  // None lies on another, and between two groups more is free than between two bars.
  const free = bars.slice(1).map(([left], nth) => left - (bars[nth]?.[1] as number));
  assert.ok(free.every((gap) => gap > 0));
  const between = free.filter((_, nth) => (nth + 1) % series === 0);
  assert.ok(Math.min(...between) > Math.max(...free.filter((_, nth) => (nth + 1) % series !== 0)));
});

test("a pie that no slice could show gives its figures, and a chart without any says so", async () => {
  const says = async (chart: Kinds["chart"]) => {
    const { node } = await canvas([view("one", { chart }, at(0, 0, 480, 320))]);
    const one = node("one");
    return [words(one, "cv-placeholder"), one.tagged("td").map(({ textContent }) => textContent), one.classed("cv-plot").length, one.classed("cv-read").length];
  };
  const pie = (...values: number[]): Kinds["chart"] => ({ drawn_as: "pie", series: values.map((value, nth) => ({ key: `p${nth}`, values: [value] })) });
  assert.deepEqual(await says(pie(8, -3)), [["These figures can’t be drawn as a pie."], ["8", "-3"], 0, 0]);
  assert.deepEqual(await says(pie(0, 0)), [["These figures can’t be drawn as a pie."], ["0", "0"], 0, 0]);
  assert.deepEqual((await says(pie(8, 0)))[2], 1);
  for (const drawn_as of ["bar", "pie", "line"] as const) assert.deepEqual(await says({ drawn_as, series: [{ key: "a", values: [] }, { key: "b" }] }), [["This chart has no figures yet."], [], 0, 0]);
});

test("what a node holds is let go of once: as it is drawn anew, as it goes, and as the canvas ends", async () => {
  const asks = { tile: fixtureId("til", 1), by: "per_ana", holds: "0".repeat(16), key: "T4", revision: 1, tile_kind: "note", title: "Kept", text: "", mark: "open", stands: "open", waits: false, asks: "none", after: [], made_at: 1 };
  /** How often each drawing of a tile was ended, in the order they were drawn. */
  const ended: number[] = [];
  const { draw } = Tiles.prototype;
  Tiles.prototype.draw = function (tile, hears) {
    const [nth, end] = [ended.push(0) - 1, draw.call(this, tile, hears)];
    return () => {
      ended[nth] = (ended[nth] as number) + 1;
      end();
    };
  };
  try {
    const shows = (changed: number) => view("ask", { box: { shows: fixtureId("til", 1) } }, { ...at(40, 40, 320, 200), changed });
    const chart = (id: string, changed: number) => ({ ...sales(id, 400, 40, 320, 200), changed });
    const { root, made, home, frame } = await canvas([shows(1), chart("a", 1), chart("b", 1)], { answers: { "tile.list": { tiles: { tiles: [asks] } } } });
    const { ledger } = made.viewports;
    /** How often the surface of each chart was let go of, in the order they were drawn. */
    const surfaces: Page[] = [];
    const released: unknown[] = [];
    const release = ledger.release.bind(ledger);
    ledger.release = (of) => (released.push(of), release(of));
    const draws = () => {
      for (const { plot, surface } of plotted(root)) {
        plot.rect = { x: 400, y: 40, width: 320, height: 200 };
        if (!surfaces.includes(surface)) surfaces.push(surface);
      }
      frame();
    };
    const ends = () => surfaces.map((surface) => released.filter((of) => of === surface).length);
    draws();
    root.button("Open in full").click();
    assert.deepEqual([ended, ends()], [[0, 0], [0, 0]]);
    const each = ledger.total / 2;
    home.says("canvas.changes", batch(5, [shows(5), chart("a", 5)]));
    draws();
    assert.deepEqual([ended, ends(), ledger.total], [[1, 0, 0], [1, 0, 0], 2 * each]);
    home.says("canvas.changes", batch(6, [], [{ node: "b", at: 6 }]));
    draws();
    assert.deepEqual([ended, ends(), ledger.total], [[1, 0, 0], [1, 1, 0], each]);
    made.end?.();
    assert.deepEqual([ended, ends(), ledger.total], [[1, 1, 1], [1, 1, 1], 0]);
  } finally {
    Tiles.prototype.draw = draw;
  }
});

test("charts that lie over one another stay within what the screen has room for, and one that is not drawn shows its figures", async () => {
  Object.assign(globalThis, { devicePixelRatio: 2 });
  try {
    const { root, made, frame, home } = await canvas(Array.from({ length: 64 }, (_, nth) => ({ ...sales(`c${String(nth).padStart(2, "0")}`, 0, 0, 1000, 600), order: nth })));
    const { ledger } = made.viewports;
    for (const { plot } of plotted(root)) plot.rect = { x: 0, y: 0, width: 1000, height: 600 };
    frame();
    const each = 2000 * 1200 * 4;
    const room = Math.floor(ledger.limit / each);
    const drawn = () => plotted(root).map(({ pixels }) => pixels > 0);
    assert.deepEqual([drawn().filter(Boolean).length, ledger.total, drawn().at(-1), drawn()[0]], [room, room * each, true, false], "the ones on top are drawn first");
    const under = plotted(root)[0]?.plot as Page;
    assert.deepEqual([under.classList.contains("cv-full"), words(under, "cv-placeholder"), under.tagged("td").map(({ textContent }) => textContent)], [true, ["This chart isn’t drawn: this screen has no memory left for it. Its figures are below."], ["1", "2"]]);
    // Once those over it are gone there is room, and it is drawn.
    home.says("canvas.changes", batch(5, [], Array.from({ length: 63 }, (_, nth) => ({ node: `c${String(nth + 1).padStart(2, "0")}`, at: 5 }))));
    await settle();
    frame();
    assert.deepEqual([drawn(), under.classList.contains("cv-full"), under.classed("cv-placeholder")[0]?.hidden, ledger.total], [[true], false, true, each]);
  } finally {
    Reflect.deleteProperty(globalThis, "devicePixelRatio");
  }
});

test("a scene's last picture is of what is on the screen of it, at its own place in the scene, and that is what is shown when drawing stops", async () => {
  const { node, frame, made, copied, root } = await canvas(yard(), { assets: [model()], files: { [BLOB]: plate() } });
  await settle(8);
  const { ledger } = made.viewports;
  const before = ledger.total;
  const slot = node("yard").classed("cv-content")[0] as Page;
  const poster = slot.classed("cv-poster")[0] as Page;
  const taken = () => [copied.findLast(({ onto }) => onto === poster)?.from, sized(poster), [poster.style.left, poster.style.top, poster.style.width, poster.style.height], ledger.total - before];
  // Looked at from close by, the scene reaches far past the screen on every side.
  slot.rect = { x: -40_000, y: -80_000, width: 160_000, height: 160_000 };
  frame();
  assert.deepEqual(taken(), [[0, 0, 1000, 600, 0, 0, 1000, 600], [1000, 600], ["25%", "50%", "0.625%", "0.375%"], 1000 * 600 * 4]);
  made.viewports.contextLost();
  assert.deepEqual([poster.hidden, poster.style.left, sized(poster)], [false, "25%", [1000, 600]]);
  made.viewports.contextRestored();
  await settle(8);
  // Part of it on the screen, the picture is of that part.
  slot.rect = { x: 800, y: 40, width: 400, height: 200 };
  frame();
  assert.deepEqual(taken(), [[800, 40, 200, 200, 0, 0, 200, 200], [200, 200], ["0%", "0%", "50%", "100%"], 200 * 200 * 4]);
  // On a screen wider than its longest side may be, it is drawn smaller.
  (root.classed("cv-body")[0] as Page).rect = { x: 0, y: 0, width: 4096, height: 600 };
  slot.rect = { x: 0, y: 0, width: 4096, height: 600 };
  made.viewports.moved();
  frame();
  assert.deepEqual(taken().slice(0, 2), [[0, 0, 4096, 600, 0, 0, 2048, 300], [2048, 300]]);
  made.camera.x = 70_000;
  made.resize();
  assert.equal(ledger.total, 0);
});

test("a scene that a box cuts away has no last picture, one it leaves a part of has a picture of that part, and a group around it cuts nothing", async () => {
  for (const group of [undefined, "set"]) {
    const holds = group === undefined ? {} : { inside: group };
    const nodes = [...(group === undefined ? [] : [view("set", { group: { title: "Set" } }, at(0, 0, 50, 50))]), view("edge", { box: { title: "Edge" } }, { ...at(0, 0, 100, 600), ...holds }), view("yard", { scene: { ground: "grid" } }, { ...at(120, 0, 1000, 600), inside: "edge" })];
    const { node, frame, made, copied, drawing } = await canvas(nodes);
    await settle(8);
    const { ledger } = made.viewports;
    if (group !== undefined) node(group).rect = { x: 0, y: 0, width: 50, height: 50 };
    node("edge").rect = { x: 0, y: 0, width: 100, height: 600 };
    const slot = node("yard").classed("cv-content")[0] as Page;
    const poster = slot.classed("cv-poster")[0] as Page;
    const stands = (x: number) => {
      slot.rect = { x, y: 0, width: 1000, height: 600 };
      made.viewports.moved();
      frame();
      return [drawing.did.findLast(([what]) => what === "frame")?.[1], sized(poster), ledger.of(poster)];
    };
    assert.deepEqual(stands(120), [[], [0, 0], 0]);
    assert.deepEqual(copied, []);
    // A strip of ten is left of it. It is drawn as the whole scene it is, and its picture is of the strip.
    assert.deepEqual(stands(90), [[["yard", 1000, 600]], [10, 600], 10 * 600 * 4]);
    assert.deepEqual([copied.map(({ from }) => from), poster.style.left, poster.style.width], [[[90, 0, 10, 600, 0, 0, 10, 600]], "0%", "1%"]);
    assert.deepEqual(stands(120), [[], [0, 0], 0]);
    made.end?.();
  }
});

test("a list that is scrolled draws the scenes that come onto the screen, and what left it gives way to them", async () => {
  const { root, node, frame, drawing, made, copied } = await canvas([view("a", { scene: { ground: "grid" } }, at(0, 0, 400, 200)), view("b", { scene: { ground: "grid" } }, at(0, 600, 400, 200))], { posture: "hand" });
  await settle(8);
  const { ledger } = made.viewports;
  const slot = (id: string) => node(id).classed("cv-content")[0] as Page;
  const poster = (id: string) => slot(id).classed("cv-poster")[0] as Page;
  const scrolled = (by: number) => {
    for (const [id, y] of [["a", 0], ["b", 600]] as const) slot(id).rect = { x: 0, y: y - by, width: 400, height: 200 };
    root.classed("cv-body")[0]?.dispatch("scroll");
    copied.length = 0;
    frame();
    return [drawing.did.findLast(([what]) => what === "frame")?.[1], copied.filter(({ onto }) => [poster("a"), poster("b")].includes(onto)).map(({ onto }) => (onto === poster("a") ? "a" : "b"))];
  };
  const each = 400 * 200 * 4;
  // There is room for one last picture of the two.
  ledger.limit = ledger.total + each;
  assert.deepEqual([scrolled(0), ledger.of(poster("a")), ledger.of(poster("b"))], [[[["a", 400, 200]], ["a"]], each, 0]);
  assert.deepEqual([scrolled(600), ledger.of(poster("a")), ledger.of(poster("b"))], [[[["b", 400, 200]], ["b"]], 0, each]);
  made.end?.();
});

/** What the place of a scene says that is not drawn, where none of its last picture is on the screen. */
const NO_PICTURE = "Not drawn just now, and there is no last picture to show.";

test("a last picture that is moved off the screen gives way to what is on it, and the part of the scene that is seen says there is none to show until it is back", async () => {
  const { made, node, frame, drawing } = await canvas([view("yard", { scene: { ground: "grid" } }, at(0, 0, 3000, 600))]);
  await settle(8);
  const { ledger } = made.viewports;
  const slot = node("yard").classed("cv-content")[0] as Page;
  const [poster, note] = [slot.classed("cv-poster")[0] as Page, slot.classed("cv-scene-note")[0] as Page];
  const pan = (left: number) => {
    slot.rect = { x: -left, y: 0, width: 3000, height: 600 };
    made.viewports.moved();
    frame();
    return [poster.hidden, ledger.of(poster), note.textContent];
  };
  const whole = 1000 * 600 * 4;
  assert.deepEqual(pan(0), [true, whole, ""]);
  made.viewports.contextLost();
  assert.deepEqual(pan(400), [false, whole, ""]);
  // The picture ends where the screen begins: nothing of it is seen, and it is kept for as long as nothing needs its room.
  assert.deepEqual(pan(1000), [false, whole, NO_PICTURE]);
  assert.deepEqual(pan(1500), [false, whole, NO_PICTURE]);
  // It is said on the screen, not at the edge of the scene.
  assert.deepEqual([note.style.left, note.style.right, note.style.bottom], ["calc(50% + 8px)", `calc(${(500 / 3000) * 100}% + 8px)`, "calc(0% + 8px)"]);
  assert.deepEqual(pan(400), [false, whole, ""]);
  // On the screen it gives way to nothing else that is on it, and off the screen it does.
  ledger.limit = ledger.total;
  const other = {};
  assert.equal(ledger.reserve(other, whole, () => {}, "unseen"), false);
  pan(1500);
  assert.equal(ledger.reserve(other, whole, () => {}, "unseen"), true);
  assert.deepEqual(pan(0), [false, 0, NO_PICTURE]);
  ledger.release(other);
  made.viewports.contextRestored();
  await settle(8);
  assert.deepEqual([pan(1500), drawing.live.has("yard")], [[true, whole, ""], true]);
  made.end?.();
});

test("a scene that comes back into view while it cannot be drawn says so until it is drawn, and so does one whose file was still being read", async () => {
  for (const [stops, resumes] of [
    [(made: CanvasView) => made.viewports.contextLost(), (made: CanvasView) => made.viewports.contextRestored()],
    [(made: CanvasView) => made.reach(false), (made: CanvasView) => made.reach(true)],
  ] as const) {
    const { made, node, frame, drawing } = await canvas([view("yard", { scene: { ground: "grid" } }, at(0, 0, 300, 200))]);
    const slot = () => node("yard").classed("cv-content")[0] as Page;
    const here = () => {
      slot().rect = { x: 0, y: 0, width: 300, height: 200 };
      made.viewports.moved();
      frame();
      const poster = slot().classed("cv-poster")[0] as Page;
      return [drawing.live.has("yard"), poster.hidden, made.viewports.ledger.of(poster), words(slot(), "cv-scene-note")[0]];
    };
    await settle(8);
    assert.deepEqual(here(), [true, true, 300 * 200 * 4, ""]);
    stops(made);
    await looksAt(made, 70_000);
    frame();
    assert.equal(made.viewports.ledger.total, 0);
    await looksAt(made, 500);
    assert.deepEqual(here(), [false, false, 0, NO_PICTURE]);
    resumes(made);
    await settle(8);
    assert.deepEqual(here(), [true, true, 300 * 200 * 4, ""]);
    made.end?.();
  }

  // The home goes out of reach before the scene was ever drawn.
  const asset = (_thread: string, _blob: string, signal?: AbortSignal) => new Promise<never>((_, fail) => signal?.addEventListener("abort", () => fail(new Error("away"))));
  const { made, node, frame } = await canvas(yard(), { assets: [model()], asset: asset as CanvasPort["asset"] });
  await settle(8);
  made.reach(false);
  await settle(8);
  frame();
  assert.deepEqual(words(node("yard"), "cv-scene-note"), [NO_PICTURE]);
  made.end?.();
});

test("a scene that cannot be drawn says so where there is no last picture of it, until it is drawn again", async () => {
  const { node, frame, made } = await canvas([view("yard", { scene: { ground: "grid" } }, at(0, 0, 300, 200))]);
  await settle(8);
  const { ledger } = made.viewports;
  const slot = node("yard").classed("cv-content")[0] as Page;
  slot.rect = { x: 0, y: 0, width: 300, height: 200 };
  const poster = slot.classed("cv-poster")[0] as Page;
  const looks = () => {
    made.viewports.moved();
    frame();
  };
  const stands = () => [poster.hidden, sized(poster), ledger.of(poster), words(slot, "cv-scene-note")[0]];
  const back = async () => {
    made.viewports.contextRestored();
    await settle(8);
  };
  // The rest of what is on the screen leaves room for a quarter of it, each way.
  const others = {};
  const [whole, quarter, eighth] = [300 * 200 * 4, 75 * 50 * 4, 38 * 25 * 4];
  assert.ok(ledger.reserve(others, ledger.limit - ledger.total - quarter, () => {}, "unseen"));
  looks();
  assert.deepEqual(stands(), [true, [75, 50], quarter, ""]);
  made.viewports.contextLost();
  assert.deepEqual(stands(), [false, [75, 50], quarter, ""]);
  // It is let go of while it stands there: what stands in its place then is why there is nothing.
  ledger.viewed(others);
  assert.ok(ledger.reserve({}, quarter, () => {}, "all"));
  assert.deepEqual(stands(), [false, [0, 0], 0, NO_PICTURE]);
  await back();
  assert.deepEqual(stands(), [true, [0, 0], 0, ""]);

  // There is room for none, not even the smallest, when the context is lost.
  ledger.limit = ledger.total + eighth - 1;
  looks();
  assert.deepEqual(stands(), [true, [0, 0], 0, ""]);
  made.viewports.contextLost();
  assert.deepEqual(stands(), [false, [0, 0], 0, NO_PICTURE]);
  await back();
  assert.deepEqual(stands(), [true, [0, 0], 0, ""]);
  // Room that comes is taken for its picture, with nothing else asking for a frame.
  frame();
  ledger.limit += whole;
  ledger.free(others, 1);
  await settle(8);
  frame();
  assert.deepEqual(stands(), [true, [300, 200], whole, ""]);
  made.end?.();
  assert.equal(ledger.of(poster), 0);
});

test("a scene whose screen comes to be held another way while the home is out of reach leaves its last picture until it is drawn anew", async () => {
  const { node, frame, made, held } = await canvas([view("yard", { scene: { ground: "grid" } }, at(0, 0, 300, 200))]);
  await settle(8);
  const slot = node("yard").classed("cv-content")[0] as Page;
  slot.rect = { x: 0, y: 0, width: 300, height: 200 };
  made.viewports.moved();
  frame();
  const poster = slot.classed("cv-poster")[0] as Page;
  made.reach(false);
  held.as = "hand";
  made.resize();
  await settle(8);
  assert.deepEqual([poster.hidden, sized(poster)], [false, [300, 200]]);
  made.reach(true);
  await settle(8);
  assert.equal(poster.hidden, true);
  made.end?.();
});

test("a scene that does not fit says why, and keeps no last picture and no room for one", async () => {
  const { home, node, frame, made } = await canvas([view("yard", { scene: { ground: "grid" } }, at(0, 0, 300, 200))]);
  await settle(8);
  const slot = node("yard").classed("cv-content")[0] as Page;
  slot.rect = { x: 0, y: 0, width: 300, height: 200 };
  made.viewports.moved();
  frame();
  const { ledger } = made.viewports;
  assert.equal(ledger.total, 300 * 200 * 4);
  home.says("canvas.changes", batch(6, Array.from({ length: 17 }, (_, nth) => view(`lamp${nth}`, { light: {} }, { inside: "yard", changed: 6 }))));
  await settle(8);
  const refused = /^This scene isn’t drawn: It has more than \d+ lights\.$/;
  assert.match(words(node("yard"), "cv-scene-note")[0] ?? "", refused);
  assert.equal(ledger.total, 0);
  // Losing the context says nothing over it.
  made.viewports.contextLost();
  assert.match(words(node("yard"), "cv-scene-note")[0] ?? "", refused);
  made.end?.();
});

test("naming another file on an image, rereading the canvas and closing it each abort the prior asset read", async () => {
  const signals: AbortSignal[] = [];
  const { made, home } = await canvas([photo], {
    assets: [picture(640, 480), { ...picture(640, 480), asset: "photo_2", blob: `sha256:${"7".repeat(64)}` }],
    asset: (_thread, _blob, signal) => {
      assert.ok(signal);
      signals.push(signal);
      return new Promise((_done, fail) => signal.addEventListener("abort", () => fail(signal.reason), { once: true }));
    },
  });
  assert.deepEqual(signals.map(({ aborted }) => aborted), [false]);
  home.says("canvas.changes", batch(5, [{ ...photo, is: { image: { asset: "photo_2", says: "The yard in summer" } }, made: 5, changed: 5 }]));
  assert.deepEqual(signals.map(({ aborted }) => aborted), [true, false]);
  home.says("canvas.changes", { reread: true });
  await settle();
  assert.deepEqual(signals.map(({ aborted }) => aborted), [true, true, false]);
  made.end?.();
  assert.deepEqual(signals.map(({ aborted }) => aborted), [true, true, true]);
});

test("the parts listed under a model are those of the file it shows now: an answer for the file before is dropped, and a shape is picked by its geometry", async () => {
  const OTHER = `sha256:${"7".repeat(64)}`;
  const slow = later<unknown>();
  const nodes = [view("yard", { scene: {} }, at(40, 40, 640, 400)), view("bracket", { model: { asset: "bracket_r4" } }, { inside: "yard", name: "Bracket" }), view("crate", { solid: { form: "cuboid", size: { x: 1, y: 1, z: 1 } } }, { inside: "yard", name: "Crate", geometry: fixtureDigest(18) })];
  const assets = [model({}, { surfaces: true }), model({ asset: "bracket_r5", blob: OTHER })];
  const { root, home, pointed } = await canvas(nodes, { assets, answers: { "canvas.read": ({ of }: { of?: { parts?: string } }) => (of?.parts === BLOB ? slow.promise : of?.parts === OTHER ? { parts: { blob: OTHER, parts: [{ node_index: 5, part_name: "new plate" }], plays: [] } } : paged(4, nodes, { assets })) } });
  const list = root.tagged("ul").find((made) => made.getAttribute("role") === "listbox") as Page;
  const rows = () => list.tagged("li").map((row) => row.textContent);
  list.dispatch("keydown", { key: "ArrowDown" });
  list.dispatch("keydown", { key: "ArrowRight" });
  assert.deepEqual(rows(), ["3D scene, 3D scene", "Bracket, Model", "Reading its parts…", "Crate, Solid"]);
  // The node comes to show another file before the first file's parts are in.
  home.says("canvas.changes", batch(6, [{ ...(nodes[1] as NodeView), is: { model: { asset: "bracket_r5" } }, changed: 6 }]));
  await settle();
  slow.resolve({ parts: { blob: BLOB, parts: [{ node_index: 0, part_name: "old plate" }], plays: [] } });
  await settle();
  assert.deepEqual([rows(), home.asked("canvas.read").filter(({ of }) => of?.parts).map(({ of }) => of.parts)], [["3D scene, 3D scene", "Bracket, Model", "new plate, part", "Crate, Solid"], [BLOB, OTHER]]);
  list.dispatch("keydown", { key: "ArrowDown" });
  list.dispatch("keydown", { key: "Enter" });
  assert.deepEqual(pointed.at(-1), { revision: 6, nodes: ["bracket"], pick: { asset: OTHER, node_index: 5, part_name: "new plate" } });
  // A solid chosen by keyboard is named by the geometry on the screen, and by no place.
  list.dispatch("keydown", { key: "ArrowDown" });
  list.dispatch("keydown", { key: "Enter" });
  assert.deepEqual(pointed.at(-1), { revision: 6, nodes: ["crate"], pick: { geometry: fixtureDigest(18) } });
});

const wood = (nth: number, texture_bytes: number): Asset => ({ asset: `wood_${nth}`, blob: `sha256:${String(nth).repeat(64)}`, media: "png", size: 33, texture_bytes, width: 64, height: 64 });
const box = (nth: number) => view(`box${nth}`, { solid: { form: "cuboid", size: { x: 1, y: 1, z: 1 }, material: { texture: `wood_${nth}` } } }, { inside: "yard", name: `Box ${nth}` });

test("an interrupted 3D model read is cancelled on loss and decoded after recovery", async () => {
  const signals: AbortSignal[] = [];
  const bytes = plate();
  const { made, drawing, node } = await canvas(yard(), {
    assets: [model()],
    async asset(_thread, blob, signal) {
      assert.equal(blob, BLOB);
      assert.ok(signal);
      signals.push(signal);
      if (signals.length === 1) await new Promise((_done, fail) => signal.addEventListener("abort", () => fail(signal.reason), { once: true }));
      return { media: "glb", size: bytes.byteLength, bytes };
    },
  });
  assert.deepEqual(signals.map(({ aborted }) => aborted), [false]);
  made.reach(false);
  await settle();
  assert.deepEqual([signals.map(({ aborted }) => aborted), drawing.count("model")], [[true], 0]);
  made.reach(true);
  await settle();
  assert.deepEqual([signals.length, drawing.count("model"), words(node("yard"), "cv-scene-note")], [2, 1, [""]]);
  made.end?.();
});

test("an interrupted 3D texture refusal arrives before loss and the same texture decodes after recovery", async () => {
  const asset = wood(1, 21_846);
  const bytes = png(64, 64).buffer as ArrayBuffer;
  let reads = 0;
  const { made, drawing, node } = await canvas([yard()[0] as NodeView, box(1)], {
    assets: [asset],
    async asset(_thread, blob) {
      assert.equal(blob, asset.blob);
      if (++reads === 1) throw refusal("uncertain", "The asset read was interrupted.", "uncertain");
      return { media: "png", size: bytes.byteLength, bytes };
    },
  });
  assert.deepEqual([reads, drawing.count("picture")], [1, 0]);
  assert.match(node("yard").textContent, /wood_1 couldn’t be read/);
  made.reach(false);
  made.reach(true);
  await settle();
  assert.deepEqual([reads, drawing.count("picture"), words(node("yard"), "cv-scene-note")], [2, 1, [""]]);
  made.end?.();
});

test("rereading and closing the canvas abort in-flight 3D texture reads", async () => {
  const signals: AbortSignal[] = [];
  const { made, home } = await canvas([yard()[0] as NodeView, box(1)], {
    assets: [wood(1, 21_846)],
    asset(_thread, _blob, signal) {
      assert.ok(signal);
      signals.push(signal);
      return new Promise((_done, fail) => signal.addEventListener("abort", () => fail(signal.reason), { once: true }));
    },
  });
  assert.deepEqual(signals.map(({ aborted }) => aborted), [false]);
  home.says("canvas.changes", { reread: true });
  assert.equal(signals[0]?.aborted, true);
  await settle();
  assert.deepEqual(signals.map(({ aborted }) => aborted), [true, false]);
  made.end?.();
  assert.deepEqual(signals.map(({ aborted }) => aborted), [true, true]);
});

test("no picture of a material is asked for where the scene's pictures together pass what a hand gives one scene", async () => {
  const third = Math.ceil((64 * 1024 * 1024) / 3);
  const assets = [1, 2, 3, 4, 5].map((nth) => wood(nth, third));
  const { home, node, drawing } = await canvas([view("yard", { scene: {} }, at(40, 40, 320, 200)), ...[1, 2, 3, 4, 5].map(box)], { posture: "hand", assets, files: Object.fromEntries(assets.map(({ blob }) => [blob, png(64, 64).buffer as ArrayBuffer])) });
  await settle(8);
  assert.deepEqual([home.asked("asset"), drawing.count("set"), words(node("yard"), "cv-scene-note")], [[], 0, ["This scene isn’t drawn: Its pictures take more memory than this screen gives one scene."]]);
});

test("a scene that is made anew from an unchanged document keeps what it holds, and its charge", async () => {
  const assets = [wood(1, 21_846), model()];
  const { home, made, drawing } = await canvas([...yard(), box(1)], { assets, files: { [BLOB]: plate(), [assets[0]?.blob as string]: png(64, 64).buffer as ArrayBuffer } });
  await settle(8);
  // Its points and their order, a 64-pixel picture with its smaller copies, and the box.
  const held = PLATE_BYTES + Math.ceil((64 * 64 * 4 * 4) / 3) + 12 * 96 + 64;
  assert.deepEqual([made.viewports.ledger.total, home.asked("asset").length, drawing.count("picture")], [held, 2, 1]);
  // Something of the scene changes that is neither the model nor the picture.
  home.says("canvas.changes", batch(6, [{ ...box(1), name: "Crate", changed: 6 }]));
  await settle(8);
  assert.deepEqual([made.viewports.ledger.total, home.asked("asset").length, drawing.count("picture"), drawing.count("model"), drawing.count("set")], [held, 2, 1, 1, 2]);
  // The box loses its picture: the picture is let go, and so is its charge.
  home.says("canvas.changes", batch(7, [{ ...view("box1", { solid: { form: "cuboid", size: { x: 1, y: 1, z: 1 } } }, { inside: "yard" }), changed: 7 }]));
  await settle(8);
  assert.deepEqual([made.viewports.ledger.total, drawing.count("picture let go")], [PLATE_BYTES + 12 * 96 + 64, 1]);
});

test("what was taken for a model that could not be made is given back", async () => {
  const opened = await canvas([], { assets: [model()], files: { [BLOB]: plate() } });
  opened.drawing.fails = true;
  opened.home.says("canvas.changes", batch(5, yard().map((node) => ({ ...node, changed: 5 })), [], [model()]));
  await settle(8);
  assert.deepEqual([opened.made.viewports.ledger.total, words(opened.node("yard"), "cv-scene-note")], [0, ["“Bracket” isn’t drawn: It couldn’t be made ready to draw."]]);
});

test("a ninth scene, and a file past the sixty-fourth, are placeholders that say so", async () => {
  const scenes = Array.from({ length: 9 }, (_, nth) => view(`s${nth}`, { scene: {} }, { order: nth, ...at(40 + nth * 100, 40, 90, 90) }));
  const many = await canvas(scenes);
  await settle(8);
  assert.deepEqual([words(many.node("s8"), "cv-scene-note"), words(many.node("s7"), "cv-scene-note"), many.drawing.count("set")], [["This scene isn’t drawn: This canvas has more than 8 scenes."], [""], 8]);

  const files = Array.from({ length: 65 }, (_, nth) => ({ ...picture(64, 64), asset: `p${String(nth).padStart(2, "0")}`, blob: `sha256:${String(nth).padStart(64, "0")}` }));
  // Each is a file of the canvas because a node names it: the others stand far from what is looked at.
  const named = (file: Asset, nth: number) => view(`far${nth}`, { image: { asset: file.asset } }, at(90_000 + nth * 100, 40, 64, 64));
  const past = await canvas([view("pic", { image: { asset: "p64", says: "The last one" } }, at(40, 40, 64, 64)), ...files.slice(0, 64).map(named)], { assets: files });
  await settle(8);
  assert.deepEqual([words(past.node("pic"), "cv-placeholder"), past.home.asked("asset")], [["“The last one” isn’t drawn: This canvas has more than 64 files."], []]);
});

test("a material's compressed texture is asked for, charged what this device's own format takes, and said to be missing where it cannot be read", async () => {
  const blob = `sha256:${"1".repeat(64)}`;
  const basis: Asset = { asset: "wood_1", blob, media: "ktx2", size: 4000, texture_bytes: 16 * 16 * 16, width: 64, height: 64 };
  const scene = [view("yard", { scene: {} }, at(40, 40, 640, 400)), box(1)];
  const files = { [blob]: ktx2({ width: 64, height: 64 }).buffer as ArrayBuffer };
  const box_bytes = 12 * 96 + 64;
  for (const block of [16, 64] as const) {
    const { home, made, node, drawing } = await canvas(scene, { assets: [basis], files, block });
    await settle(8);
    assert.deepEqual([home.asked("asset"), drawing.did.filter(([what]) => what === "picture"), words(node("yard"), "cv-scene-note")], [[{ blob }], [["picture", 64, 64, 1]], [""]]);
    assert.equal(made.viewports.ledger.total, 16 * 16 * block + box_bytes);
  }

  const opened = await canvas([], { assets: [basis], files });
  opened.drawing.unreadable = true;
  opened.home.says("canvas.changes", batch(5, scene.map((node) => ({ ...node, changed: 5 })), [], [basis]));
  await settle(8);
  assert.deepEqual([words(opened.node("yard"), "cv-scene-note"), opened.made.viewports.ledger.total], [["A material's picture isn’t drawn: wood_1 couldn’t be read."], box_bytes]);
});

test("a model is charged each texture its file makes, and what a picture that could not be read was charged is given back", async () => {
  // One picture, laid twice in two ways: it is on the graphics card twice.
  const file = new GlbFile();
  file.mesh(SQUARE.positions, SQUARE.indices, { primitive: { material: 0 } });
  file.json.images = [{ bufferView: file.bytes(ktx2({ width: 64, height: 64 })) }];
  file.json.samplers = [{ magFilter: 9728 }, { magFilter: 9729 }];
  file.json.textures = [{ source: 0, sampler: 0 }, { source: 0, sampler: 1 }];
  file.json.materials = [{ pbrMetallicRoughness: { baseColorTexture: { index: 0 } }, emissiveTexture: { index: 1 } }];
  const bytes = file.done().buffer as ArrayBuffer;
  for (const [unread, takes] of [[false, 2 * 16 * 16 * 16], [true, 0]] as const) {
    const opened = await canvas([], { assets: [model()], files: { [BLOB]: bytes } });
    opened.drawing.unread = unread;
    opened.home.says("canvas.changes", batch(5, yard().map((node) => ({ ...node, changed: 5 })), [], [model()]));
    await settle(8);
    assert.deepEqual([opened.drawing.count("set"), opened.made.viewports.ledger.total], [1, PLATE_BYTES + takes]);
  }
});

test("a material's picture is charged once for each way it is read, and again as the scene comes to read it", async () => {
  const smooth = box(1);
  const blocky = view("blocky", { solid: { form: "cuboid", size: { x: 1, y: 1, z: 1 }, material: { texture: "wood_1", blocky: true } } }, { inside: "yard" });
  const assets = [wood(1, 21_846)];
  const { home, made, drawing } = await canvas([view("yard", { scene: {} }, at(40, 40, 640, 400)), smooth, { ...smooth, node: "box2" }], { assets, files: { [assets[0]?.blob as string]: png(64, 64).buffer as ArrayBuffer } });
  await settle(8);
  const [solid, picture] = [12 * 96 + 64, Math.ceil((64 * 64 * 4 * 4) / 3)];
  assert.equal(made.viewports.ledger.total, 2 * solid + picture);
  home.says("canvas.changes", batch(6, [{ ...blocky, changed: 6 }]));
  await settle(8);
  assert.equal(made.viewports.ledger.total, 3 * solid + 2 * picture);
  home.says("canvas.changes", batch(7, [{ ...smooth, changed: 7, hidden: true }, { ...smooth, node: "box2", changed: 7, is: blocky.is }]));
  home.says("canvas.changes", batch(8, [{ ...smooth, changed: 8, is: blocky.is }]));
  await settle(8);
  // It was asked for and made once, whatever became of it.
  assert.deepEqual([made.viewports.ledger.total, drawing.count("picture"), home.asked("asset").length], [3 * solid + picture, 1, 1]);
});

/** What a person sees of the yard's one material, and what it holds: the file asked for last, the picture made last, what is said beside the scene, and the ledger. */
const dressed = ({ home, drawing, node, made }: Opened) => ({
  file: home.asked("asset").at(-1),
  picture: drawing.did.filter(([what]) => what === "picture").at(-1),
  says: words(node("yard"), "cv-scene-note"),
  held: made.viewports.ledger.total,
});

for (const was of ["picture", "refusal"]) {
  test(`a material whose picture's name comes to stand for another file is drawn with that file, whatever the last one's ${was} was`, async () => {
    const before = wood(1, 21_846);
    const now: Asset = { ...wood(2, 5_462), asset: before.asset, width: 32, height: 32 };
    const files: Record<string, ArrayBuffer> = { [now.blob]: png(32, 32).buffer as ArrayBuffer, ...(was === "picture" ? { [before.blob]: png(64, 64).buffer as ArrayBuffer } : {}) };
    const scene = yard()[0] as NodeView;
    const opened = await canvas([scene, box(1)], { assets: [before], files });
    await settle(8);
    assert.deepEqual([opened.home.asked("asset"), opened.drawing.count("picture")], [[{ blob: before.blob }], was === "picture" ? 1 : 0]);
    // The name was let go of and taken again in between: both changes tell the box as it is now.
    const current = { ...box(1), changed: 6 };
    opened.drawing.did.length = 0;
    for (const revision of [5, 6]) {
      opened.home.says("canvas.changes", batch(revision, [current], [], [now]));
      await settle(8);
    }
    // The last picture goes once nothing is drawn with it.
    assert.deepEqual(opened.drawing.did.map(([what]) => what).filter((what) => what !== "frame" && what !== "resize"), ["picture", "set", ...(was === "picture" ? ["picture let go"] : [])]);
    const fresh = await canvas([scene, current], { assets: [now], files });
    await settle(8);
    assert.deepEqual(dressed(opened), dressed(fresh));
    assert.deepEqual([fresh.home.asked("asset"), dressed(fresh).picture, dressed(fresh).says], [[{ blob: now.blob }], ["picture", 32, 32, 1], [""]]);
  });
}

test("one file is one picture of a scene by whatever names its materials have for it: it is read once, held once, and said to be missing by the name it has now", async () => {
  const file = wood(1, 21_846);
  const oak: Asset = { ...file, asset: "oak" };
  const named = (node: string, texture: string, changed = 1) => ({ ...view(node, { solid: { form: "cuboid", size: { x: 1, y: 1, z: 1 }, material: { texture } } }, { inside: "yard" }), changed });
  const [solid, held] = [12 * 96 + 64, Math.ceil((64 * 64 * 4 * 4) / 3)];
  for (const absent of [false, true]) {
    const { home, made, drawing, node } = await canvas([yard()[0] as NodeView, named("a", "wood_1"), named("b", "oak")], { assets: [file, oak], files: absent ? {} : { [file.blob]: png(64, 64).buffer as ArrayBuffer } });
    await settle(8);
    const missing = (...names: string[]) => [absent ? names.map((name) => `A material's picture isn’t drawn: ${name} couldn’t be read.`).join(" ") : ""];
    const seen = () => [home.asked("asset").length, drawing.count("picture"), made.viewports.ledger.total, drawing.live.get("yard")?.size, words(node("yard"), "cv-scene-note")];
    const once = [1, absent ? 0 : 1, 2 * solid + (absent ? 0 : held), absent ? 0 : 1];
    assert.deepEqual(seen(), [...once, missing("wood_1", "oak")]);
    // Its first name goes: what was made of the file stays, or what was said of it.
    home.says("canvas.changes", batch(6, [named("a", "oak", 6)], [], [oak]));
    await settle(8);
    assert.deepEqual([...seen(), drawing.count("picture let go")], [...once, missing("oak"), 0]);
  }
});

/** The scenes `yard` and `hall`, each a box with a picture of its own, on a screen that gives room for `room` such scenes. What is asked for of `slow` comes when the test has it come. */
async function twoScenes(room: number, slow: Asset) {
  const [box_bytes, picture_bytes] = [12 * 96 + 64, Math.ceil((64 * 64 * 4 * 4) / 3)];
  const each = box_bytes + picture_bytes;
  const bytes = png(64, 64).buffer as ArrayBuffer;
  const comes = later<void>();
  const boxed = (scene: string, nth: number, changed = 1) => ({ ...view(`${scene}_box`, { solid: { form: "cuboid", size: { x: 1, y: 1, z: 1 }, material: { texture: `wood_${nth}` } } }, { inside: scene }), changed });
  const opened = await canvas([view("yard", { scene: {} }, at(40, 40, 320, 200)), boxed("yard", 1)], {
    assets: [1, 2, 3, 4].map((nth) => wood(nth, 21_846)),
    async asset(_thread, blob) {
      if (blob === slow.blob) await comes.promise;
      return { media: "png", size: bytes.byteLength, bytes };
    },
  });
  const { ledger } = opened.made.viewports;
  ledger.limit = room * each;
  await settle(8);
  /** Whatever is on the graphics card is charged, and no more is charged than there is room for. */
  const holds = (what: string) => {
    const live = [...opened.drawing.live.values()].reduce((sum, pictures) => sum + box_bytes + pictures.size * picture_bytes, 0);
    assert.ok(live <= ledger.total && ledger.total <= ledger.limit, `${what}: ${live} on the graphics card, ${ledger.total} charged, ${ledger.limit} at the most`);
  };
  const hall = [view("hall", { scene: {} }, { ...at(400, 40, 320, 200), changed: 7 }), boxed("hall", 3, 7)];
  return { ...opened, boxed, hall, comes, each, holds, ledger };
}

test("a scene that is being made anew is charged for its last drawing until that is gone, on the screen or off it, and gives it up before another scene is let go of for it", async () => {
  for (const off of [false, true]) {
    const { home, drawing, node, boxed, hall, comes, each, holds, ledger } = await twoScenes(2, wood(2, 21_846));
    if (off) (node("yard").classed("cv-content")[0] as Page).rect = { x: -900, y: 40, width: 320, height: 200 };
    holds("drawn");
    assert.equal(ledger.total, each);
    // The yard comes to need another picture, which is a while on its way. What it is drawn with meanwhile is still charged.
    home.says("canvas.changes", batch(6, [boxed("yard", 2, 6)]));
    await settle(8);
    holds("the yard waits");
    assert.deepEqual([ledger.total, drawing.count("picture let go"), drawing.live.has("yard")], [each, 0, true]);
    // The hall comes meanwhile, and takes what is left.
    home.says("canvas.changes", batch(7, hall));
    await settle(8);
    holds("the hall is drawn");
    assert.deepEqual([ledger.total, drawing.live.has("hall")], [2 * each, true]);
    // There is no room for both of the yard's pictures: its last drawing goes, the hall stays, and the new one is made.
    drawing.did.length = 0;
    comes.resolve();
    await settle(8);
    holds("the yard is drawn anew");
    assert.deepEqual(drawing.did.map(([what, of]) => (what === "drop" || what === "set" ? `${what} ${String(of)}` : what)).filter((what) => what !== "frame" && what !== "resize"), ["drop yard", "picture let go", "picture", "set yard"]);
    assert.deepEqual([ledger.total, [...drawing.live.keys()].sort()], [2 * each, ["hall", "yard"]]);
  }
});

test("where there is room for both, a scene's last drawing stands until the new one takes its place", async () => {
  const { home, drawing, node, boxed, comes, each, holds, ledger } = await twoScenes(3, wood(2, 21_846));
  home.says("canvas.changes", batch(6, [boxed("yard", 2, 6)]));
  await settle(8);
  drawing.did.length = 0;
  comes.resolve();
  await settle(8);
  holds("drawn anew");
  assert.deepEqual(drawing.did.map(([what]) => what).filter((what) => what !== "frame" && what !== "resize"), ["picture", "set", "picture let go"]);
  assert.equal(ledger.total, each);
  assert.equal((node("yard").classed("cv-poster")[0] as Page).hidden, true);
});

test("a model a scene no longer shows is let go of once the drawing that showed it is gone", async () => {
  const { home, drawing, made } = await canvas([...yard(), box(1)], { assets: [model(), wood(1, 21_846)], files: { [BLOB]: plate(), [wood(1, 0).blob]: png(64, 64).buffer as ArrayBuffer } });
  await settle(8);
  drawing.did.length = 0;
  home.says("canvas.changes", batch(6, [], [{ node: "bracket", at: 6 }]));
  await settle(8);
  assert.deepEqual(drawing.did.map(([what]) => what).filter((what) => what !== "frame" && what !== "resize"), ["set", "model let go"]);
  assert.equal(made.viewports.ledger.total, 12 * 96 + 64 + Math.ceil((64 * 64 * 4 * 4) / 3));
});

test("a scene is held to this device's own format as soon as it is known: textures a home counts within a scene may be past it as plain pixels", async () => {
  const MiB = 1024 * 1024;
  const assets: Asset[] = [1, 2, 3, 4, 5].map((nth) => ({ asset: `wood_${nth}`, blob: `sha256:${String(nth).repeat(64)}`, media: "ktx2", size: 4000, texture_bytes: 16 * MiB, width: 4096, height: 4096 }));
  const nodes = [view("yard", { scene: {} }, at(40, 40, 640, 400)), ...[1, 2, 3, 4, 5].map(box)];
  const { home, node, drawing } = await canvas(nodes, { assets, block: 64 });
  await settle(8);
  assert.deepEqual([words(node("yard"), "cv-scene-note"), home.asked("asset"), drawing.count("set")], [["This scene isn’t drawn: Its pictures take more memory than this screen gives one scene."], [], 0]);
});

test("a hand draws a scene of large compressed textures by what it draws of them, and is charged that", async () => {
  const MiB = 1024 * 1024;
  const file = ktx2({ width: 4096, height: 4096, levels: 2, scheme: 2 }).buffer as ArrayBuffer;
  const assets: Asset[] = [1, 2, 3].map((nth) => ({ asset: `wood_${nth}`, blob: `sha256:${String(nth).repeat(64)}`, media: "ktx2", size: file.byteLength, texture_bytes: 20 * MiB, width: 4096, height: 4096 }));
  const blocky = (nth: number) => view(`blocky${nth}`, { solid: { form: "cuboid", size: { x: 1, y: 1, z: 1 }, material: { texture: `wood_${nth}`, blocky: true } } }, { inside: "yard" });
  const { made, node, drawing } = await canvas([view("yard", { scene: {} }, at(40, 40, 320, 200)), box(1), box(2), box(3), blocky(1), blocky(2)], { posture: "hand", assets, files: Object.fromEntries(assets.map(({ blob }) => [blob, file])), block: 64 });
  await settle(8);
  assert.deepEqual([words(node("yard"), "cv-scene-note"), drawing.count("set"), made.viewports.ledger.total], [[""], 1, 5 * 16 * MiB + 5 * (12 * 96 + 64)]);
});

test("what a scene is having made is called off when the scene is made anew, and when it leaves the view", async () => {
  const opened = await canvas([], { assets: [model()], files: { [BLOB]: plate() } });
  const waits = later<unknown>();
  opened.drawing.waits = waits.promise;
  opened.home.says("canvas.changes", batch(5, yard().map((node) => ({ ...node, changed: 5 })), [], [model()]));
  await settle(8);
  assert.deepEqual(opened.drawing.signals.map(({ aborted }) => aborted), [false]);
  opened.home.says("canvas.changes", batch(6, [box(1)]));
  await settle(8);
  assert.deepEqual(opened.drawing.signals.map(({ aborted }) => aborted), [true, false]);
  opened.made.viewports.hide("yard");
  assert.deepEqual(opened.drawing.signals.map(({ aborted }) => aborted), [true, true]);
  waits.resolve(undefined);
  await settle(8);
  assert.deepEqual([opened.drawing.count("model let go"), opened.drawing.count("set"), opened.made.viewports.ledger.total], [2, 0, 0]);
});

test("an avatar is said to stand at rest where nothing plays it", async () => {
  const avatar = new GlbFile();
  avatar.mesh(SQUARE.positions, SQUARE.indices, { name: "body" });
  avatar.json.extensionsUsed = ["VRMC_vrm", "VRMC_springBone"];
  avatar.json.extensions = { VRMC_vrm: { humanoid: { humanBones: { hips: { node: 0 } } } } };
  const nodes = [view("yard", { scene: {} }, at(40, 40, 640, 400)), view("mika", { model: { asset: "bracket_r4", face: "happy", watches_you: true } }, { inside: "yard", name: "Mika" })];
  const { node } = await canvas(nodes, { assets: [model({ media: "vrm" })], files: { [BLOB]: avatar.done().buffer as ArrayBuffer } });
  await settle(8);
  assert.deepEqual(words(node("yard"), "cv-scene-note"), ["“Mika” is shown at rest: its expressions, gaze and springs aren’t drawn on this screen."]);
});

test("a stage that is made again is given its size before it draws, and each scene keeps a picture of itself whatever the others do", async () => {
  const nodes = [...yard(), view("hall", { scene: {} }, at(40, 460, 320, 100))];
  const { drawing, made, node, frame, copied } = await canvas(nodes, { assets: [model()], files: { [BLOB]: plate() } });
  drawing.plays.add("yard");
  await settle(8);
  const slots = { yard: node("yard").classed("cv-content")[0] as Page, hall: node("hall").classed("cv-content")[0] as Page };
  slots.yard.rect = { x: 40, y: 40, width: 640, height: 400 };
  slots.hall.rect = { x: 40, y: 460, width: 320, height: 100 };
  made.viewports.contextLost();
  made.viewports.contextRestored();
  await settle(8);
  drawing.did.length = 0;
  frame();
  // The stage that draws now never had a size: it is given one before its first frame.
  assert.deepEqual(drawing.did.map(([what]) => what).filter((what) => what === "resize" || what === "frame"), ["resize", "frame"]);
  assert.deepEqual(drawing.did.find(([what]) => what === "resize"), ["resize", 1000, 600, 1]);

  // The yard plays and the hall is at rest. Both have a picture from the first frame.
  const posters = { yard: slots.yard.classed("cv-poster")[0] as Page, hall: slots.hall.classed("cv-poster")[0] as Page };
  const taken = (of: Page) => copied.filter(({ onto }) => onto === of).length;
  assert.deepEqual([taken(posters.yard), taken(posters.hall)], [1, 1]);
  // On the next frame the hall's picture is taken again, though the yard beside it still moves.
  frame();
  assert.deepEqual([taken(posters.yard), taken(posters.hall)], [1, 2]);
});

test("a model drawn as a strip is counted in the ledger by the triangles written out for it, and where there is no room for those, it is not made", async () => {
  const strip = new GlbFile();
  strip.mesh(SQUARE.positions, [0, 1, 3, 2], { primitive: { mode: 5 } });
  const bytes = strip.done();
  const file = bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength) as ArrayBuffer;
  // A screen holds four points and two triangles of three places each. Its home counts the four places of its order as well.
  const [counted, uploaded] = [4 * 12 + 4 * 2 + 2 * 3 * 2, 4 * 12 + 2 * 3 * 2];
  const drawn = async (room?: number) => {
    const opened = await canvas([], { assets: [model({}, { geometry_bytes: counted })] });
    opened.home.files.set(BLOB, { media: "glb", size: bytes.length, bytes: file });
    if (room !== undefined) opened.made.viewports.ledger.limit = room;
    opened.home.says("canvas.changes", batch(5, yard().map((node) => ({ ...node, changed: 5 })), [], [model({}, { geometry_bytes: counted })]));
    await settle(8);
    return opened;
  };
  const fits = await drawn();
  assert.deepEqual([fits.made.viewports.ledger.total, fits.drawing.count("model")], [uploaded, 1]);
  const full = await drawn(uploaded - 1);
  assert.deepEqual([full.made.viewports.ledger.total, full.drawing.count("model")], [0, 0]);
  assert.equal(words(full.node("yard"), "cv-scene-note")[0], "“Bracket” isn’t drawn: There is no room left for it on this screen.");
});

test("a screen that comes to be held in a hand holds a hand's ledger, and a scene that was let go of to make room is drawn again when asked", async () => {
  const MiB = 1024 * 1024;
  const [A, B] = [`sha256:${"a".repeat(64)}`, `sha256:${"b".repeat(64)}`];
  const nodes = [view("yard", { scene: {} }, at(40, 40, 300, 200)), view("m1", { model: { asset: "one" } }, { inside: "yard" }), view("hall", { scene: {} }, at(400, 40, 300, 200)), view("m2", { model: { asset: "two" } }, { inside: "hall" })];
  const { home, made, held, node, drawing } = await canvas(nodes, { assets: [model({ asset: "one", blob: A }), model({ asset: "two", blob: B })], files: { [A]: plate(), [B]: plate() } });
  await settle(8);
  const { ledger } = made.viewports;
  assert.deepEqual([ledger.limit, ledger.total, ledger.of("yard")], [512 * MiB, 2 * PLATE_BYTES, PLATE_BYTES]);
  held.as = "hand";
  made.resize();
  await settle(8);
  assert.deepEqual([ledger.limit, ledger.total], [192 * MiB, 2 * PLATE_BYTES]);

  // With room for one byte less than a box takes, one added to the hall is made room for by letting go of the yard.
  ledger.limit = 2 * PLATE_BYTES + 12 * 96 + 64 - 1;
  home.says("canvas.changes", batch(6, [view("crate", { solid: { form: "cuboid", size: { x: 1, y: 1, z: 1 } } }, { inside: "hall", changed: 6 })]));
  await settle(8);
  const yard = node("yard");
  assert.deepEqual([ledger.of("yard"), ledger.of("hall"), words(yard, "cv-scene-note"), (yard.classed("cv-poster")[0] as Page).hidden], [0, PLATE_BYTES + 12 * 96 + 64, ["Not drawn just now, to make room for another scene."], false]);
  // Its person asks for it again, and there is room now.
  ledger.limit = 192 * MiB;
  const sets = drawing.count("set");
  // A press on it is its own. Where the scene takes hold of the pointer, as for a press on what is drawn, the click is the scene's.
  const [slot, again] = [yard.classed("cv-content")[0] as Page, yard.button("Draw it again")];
  const took: number[] = [];
  Object.assign(slot, { setPointerCapture: (pointer: number) => took.push(pointer) });
  for (const [pointerId, target] of [[1, again], [2, slot]] as const) for (const type of ["pointerdown", "pointercancel"]) slot.dispatch(type, { pointerId, pointerType: "mouse", clientX: 100, clientY: 100, target });
  assert.deepEqual(took, [2]);
  again.click();
  await settle(8);
  assert.deepEqual([ledger.of("yard"), words(yard, "cv-scene-note"), drawing.count("set"), (yard.classed("cv-poster")[0] as Page).hidden], [PLATE_BYTES, [""], sets + 1, true]);
});

/** A screen of two pixels for each of the page's, with the scenes `room` and `hall` on it, of which `hall` stands still. */
async function twoPaced(plays: boolean, elsewhere?: () => void) {
  (globalThis as { devicePixelRatio?: number }).devicePixelRatio = 2;
  const scenes = [view("room", { scene: {} }, at(100, 100, 300, 200)), view("hall", { scene: {} }, at(500, 100, 300, 200))];
  const opened = await canvas(scenes, { elsewhere });
  await settle(8);
  if (plays) opened.drawing.plays.add("room");
  opened.home.says("canvas.changes", batch(5, scenes.map((node) => ({ ...node, changed: 5 }))));
  await settle(8);
  const [slot, hall] = ["room", "hall"].map((id) => opened.node(id).classed("cv-content")[0]) as [Page, Page];
  slot.rect = { x: 100, y: 100, width: 300, height: 200 };
  hall.rect = { x: 500, y: 100, width: 300, height: 200 };
  let ms = 0;
  const says = (id: string) => opened.node(id).classed("cv-scene-note")[0]!.textContent;
  const keys = () => opened.node("room").classed("cv-views")[0]!.tagged("button").map(({ textContent }) => textContent);
  /** Four seconds of frames that take `each` ms, and how `room` stood in them, one way after another: how dense it was drawn, or that it was not. */
  const goes = (each: number, meanwhile = () => {}) => {
    const stood: unknown[] = [];
    for (const from = ms; ms < from + 4000; ) {
      meanwhile();
      ms += each;
      opened.run(ms);
      const stands = says("room") || opened.drawing.did.filter(([what]) => what === "resize").at(-1)?.[3];
      if (stands !== stood.at(-1)) stood.push(stands);
    }
    return stood;
  };
  return { ...opened, slot, goes, says, keys };
}

test("a scene that plays is drawn with fewer pixels where it is slow, and stands as its last picture where that is slow too", async () => {
  let browsed = 0;
  const { drawing, node, goes, says, keys, root } = await twoPaced(true, () => browsed++);
  assert.deepEqual([goes(17), keys()], [[2], ["Everything"]]);
  assert.deepEqual(goes(50), [2, 1], "twenty a second is a picture that can be turned");
  assert.deepEqual(goes(120), [1, TOO_SLOW]);
  assert.doesNotMatch(TOO_SLOW, /graphics|chip|GPU/i);
  assert.deepEqual(keys(), ["Try again", "Open in your browser"]);
  assert.deepEqual([node("room").classed("cv-poster")[0]!.hidden, drawing.live.has("room")], [false, false], "its last picture stands, and nothing of it is on the graphics card");
  assert.deepEqual([says("hall"), drawing.live.has("hall")], ["", true], "the one that stands still is let be");
  // Nothing moves any more, and nothing is drawn for it.
  goes(17);
  const drawn = drawing.did.length;
  goes(17);
  assert.equal(drawing.did.length, drawn);
  root.button("Open in your browser").click();
  assert.equal(browsed, 1);
  root.button("Try again").click();
  await settle(8);
  assert.deepEqual([goes(17), keys(), drawing.live.has("room")], [[2], ["Everything"], true], "all of it is tried again");
  delete (globalThis as { devicePixelRatio?: number }).devicePixelRatio;
});

test("a scene that is turned by hand is held to the same, by the frames while it is turned and by none between", async () => {
  const { slot, goes, says, keys } = await twoPaced(false);
  let x = 0;
  slot.dispatch("pointerdown", { pointerId: 1, pointerType: "mouse", clientX: 0, clientY: 0 });
  const turns = () => slot.dispatch("pointermove", { pointerId: 1, clientX: ++x, clientY: 0 });
  // A hand that turns it now and then, on a computer that is quick, is not a slow computer.
  let nth = 0;
  assert.deepEqual(goes(17, () => nth++ % 20 === 0 && turns()), [2]);
  assert.deepEqual(goes(120, turns), [2, 1, TOO_SLOW]);
  assert.deepEqual([says("hall"), keys()], ["", ["Try again"]], "who is in a browser is sent to none");
  delete (globalThis as { devicePixelRatio?: number }).devicePixelRatio;

  // Held still, it is drawn no more.
  const still = await twoPaced(false);
  still.slot.dispatch("pointerdown", { pointerId: 1, pointerType: "mouse", clientX: 0, clientY: 0 });
  still.slot.dispatch("pointermove", { pointerId: 1, clientX: 5, clientY: 0 });
  still.goes(17);
  const drawn = still.drawing.count("frame");
  still.goes(17);
  assert.equal(still.drawing.count("frame"), drawn);
  delete (globalThis as { devicePixelRatio?: number }).devicePixelRatio;
});

test("a session that begins again is a whole reading that begins again: the document, and who is here", async () => {
  const { home, made, root } = await canvas([view("a", { note: { text: "a" } }, at(40, 40, 200, 200))]);
  /** What the canvas says of itself, and whether it offers to be read again. */
  const says = () => [root.classed("cv-standing")[0]?.textContent, made.store.trouble, !(root.classed("cv-again")[0] as Page).hidden];
  home.says("canvas.presence", { you: 11, here: [], left: [], done: true });
  // The session ends: every stream of it ends with it.
  home.ends("canvas.changes", "session");
  home.ends("canvas.presence", "session");
  // That is no fault of the canvas, and no press brings it back.
  assert.deepEqual(says(), ["", undefined, false]);
  made.reach(false);
  assert.deepEqual([made.store.standing, made.presence.you], ["over", undefined]);
  assert.deepEqual(says(), ["Out of reach. You see what was here last.", undefined, false]);
  const reads = home.asked("canvas.read").length;
  made.reach(true);
  await settle();
  assert.deepEqual([made.store.standing, home.asked("canvas.read").length, home.reading.get("canvas.presence")?.stopped, made.store.size], ["live", reads + 1, false, 1]);
  assert.deepEqual(says(), ["", undefined, false]);
});

test("an activation change starts a fresh first page before the old page can supply a cursor", async () => {
  const old = later<unknown>();
  let reads = 0;
  const { home, made } = await canvas([], {
    answers: { "canvas.read": () => ++reads === 1 ? old.promise : paged(2, [view("new", { note: { text: "new" } })]) },
  });
  assert.equal(made.store.standing, "reading");
  const before = made.store.reading;
  made.reach(true, true);
  assert.ok(made.store.reading > before);
  await settle();
  assert.equal(home.reading.get("canvas.changes")?.cursor, "2");
  old.resolve(paged(51, [view("old", { note: { text: "old" } })], { next: "old" }));
  await settle();
  assert.deepEqual(home.asked("canvas.read"), [{ thread: THREAD }, { thread: THREAD }]);
  assert.deepEqual([made.store.revision, made.store.view("old")], [2, undefined]);
  assert.equal(home.reading.get("canvas.changes")?.cursor, "2");
});

test("in a scene one finger turns, and two move nearer and across, keeping what was under them there", () => {
  const look = { target: { x: 0, y: 0, z: 0 }, distance: 10, azimuth: 0, polar: Math.PI / 2, field: 90 };
  assert.deepEqual([turned(look, 100, 0).azimuth, turned(look, 0, 9999).polar], [-0.8, 0.05]);
  assert.deepEqual([dollied(look, 0.5).distance, dollied(look, 1e-9).distance], [5, 1e-3]);
  // Seen from along Z at ten metres through ninety degrees, a screen 200 pixels high shows twenty metres: a tenth of a metre a pixel.
  const across = panned(look, 50, 0, 200);
  const up = panned(look, 0, 20, 200);
  const near = (value: number) => Math.round(value * 1e6) / 1e6 || 0;
  assert.deepEqual([[near(across.target.x), near(across.target.y), near(across.target.z)], [near(up.target.x), near(up.target.y), near(up.target.z)], across.distance], [[-5, 0, 0], [0, 2, 0], 10]);
});

const MiB = 1024 * 1024;
/** A model file that holds pictures of these sizes. */
const pictured = (...sizes: [number, number][]): ArrayBuffer => {
  const file = new GlbFile();
  file.mesh(SQUARE.positions, SQUARE.indices, { name: "plate" });
  file.json.images = sizes.map(([width, height]) => ({ bufferView: file.bytes(png(width, height)), mimeType: "image/png" }));
  return file.done().buffer as ArrayBuffer;
};

test("a scene is held to its sum again by what its files really take, before anything of it is made", async () => {
  // Four models, each with a picture of 4096 by 1024 and one of 2048 by 2048. A hand halves the first and keeps the second.
  const blobs = [1, 2, 3, 4].map((nth) => `sha256:${String(nth).repeat(64)}`);
  const home = Math.ceil(((4096 * 1024 + 2048 * 2048) * 16) / 3);
  const assets = blobs.map((blob, nth) => model({ asset: `m${nth}`, blob, texture_bytes: home }, { max_texture_edge: 4096 }));
  const nodes = [view("yard", { scene: {} }, at(40, 40, 640, 400)), ...blobs.map((_, nth) => view(`n${nth}`, { model: { asset: `m${nth}` } }, { inside: "yard", name: `Model ${nth}` }))];
  const { made, drawing, node, home: asked } = await canvas(nodes, { posture: "hand", assets, files: Object.fromEntries(blobs.map((blob) => [blob, pictured([4096, 1024], [2048, 2048])])) });
  await settle(12);
  // By their facts they might fit. By their own first bytes each takes 26.67 MiB here, and four of them 106.67.
  assert.deepEqual([asked.asked("asset").length, drawing.count("model"), drawing.count("set"), made.viewports.ledger.total, words(node("yard"), "cv-scene-note")], [4, 0, 0, 0, ["This scene isn’t drawn: Its pictures take more memory than this screen gives one scene."]]);
  // Three of them fit: 80 MiB of the 96.
  const three = await canvas(nodes.slice(0, 4), { posture: "hand", assets, files: Object.fromEntries(blobs.map((blob) => [blob, pictured([4096, 1024], [2048, 2048])])) });
  await settle(12);
  const each = PLATE_BYTES + Math.ceil((2048 * 512 * 16) / 3) + Math.ceil((2048 * 2048 * 16) / 3);
  assert.deepEqual([three.drawing.count("model"), three.made.viewports.ledger.total, three.made.viewports.ledger.total < 96 * MiB], [3, 3 * each, true]);
});

test("what was taken for a model that is still being made is given back when the scene is made anew without it", async () => {
  const waits = later<unknown>();
  const opened = await canvas([], { assets: [model()], files: { [BLOB]: plate() } });
  opened.drawing.waits = waits.promise;
  opened.home.says("canvas.changes", batch(5, yard().map((node) => ({ ...node, changed: 5 })), [], [model()]));
  await settle(8);
  const { ledger } = opened.made.viewports;
  assert.deepEqual([opened.drawing.count("model"), ledger.total], [1, PLATE_BYTES]);
  // The model is removed while it is being made. The scene stays, with nothing in it.
  opened.home.says("canvas.changes", batch(6, [], [{ node: "bracket", at: 6 }]));
  await settle(8);
  waits.resolve(undefined);
  await settle(8);
  assert.deepEqual([ledger.total, opened.drawing.count("model let go"), opened.drawing.did.findLast(([what]) => what === "set")], [0, 1, ["set", "yard", [], []]]);
});

test("a scene that comes before eight others makes the last of them one too many: it is let go of, and says so", async () => {
  const scenes = Array.from({ length: 8 }, (_, nth) => view(`s${nth}`, { scene: {} }, { order: nth + 1, ...at(40 + nth * 100, 40, 90, 90) }));
  const { home, drawing, node } = await canvas(scenes);
  await settle(8);
  assert.equal(drawing.count("set"), 8);
  home.says("canvas.changes", batch(5, [view("first", { scene: {} }, { order: 0, changed: 5, ...at(40, 200, 90, 90) })]));
  await settle(8);
  /** The scenes that are made and not let go of since. */
  const standing = new Set<string>();
  for (const [what, scene] of drawing.did) if (what === "set") standing.add(scene as string);
  else if (what === "drop") standing.delete(scene as string);
  assert.deepEqual([[...standing].sort(), words(node("s7"), "cv-scene-note"), words(node("first"), "cv-scene-note")], [["first", "s0", "s1", "s2", "s3", "s4", "s5", "s6"], ["This scene isn’t drawn: This canvas has more than 8 scenes."], [""]]);
});

test("what is still being made when the context is lost, or when the canvas ends, is let go of as it arrives", async () => {
  const waits = later<unknown>();
  const opened = await canvas([], { assets: [model()], files: { [BLOB]: plate() } });
  opened.home.says("canvas.changes", batch(5, yard().map((node) => ({ ...node, changed: 5 })), [], [model()]));
  await settle(8);
  // The scene is drawn. Then it is made anew, and the context is lost while its model is being made.
  opened.drawing.waits = waits.promise;
  opened.home.says("canvas.changes", batch(6, [view("other", { model: { asset: "other" } }, { inside: "yard", changed: 6 })], [], [model({ asset: "other", blob: `sha256:${"5".repeat(64)}` })]));
  opened.home.files.set(`sha256:${"5".repeat(64)}`, { media: "glb", size: 1, bytes: plate() });
  await settle(8);
  const poster = opened.node("yard").classed("cv-poster")[0] as Page;
  opened.made.viewports.contextLost();
  const sets = opened.drawing.count("set");
  waits.resolve(undefined);
  await settle(8);
  // Its last picture stays where it is, and nothing is drawn into the context that is gone.
  assert.deepEqual([poster.hidden, opened.drawing.count("set"), opened.drawing.did.filter(([what]) => what === "model let go").length >= 1], [false, sets, true]);

  // A stage that finishes loading after the canvas ended holds no context.
  const loading = later<unknown>();
  const late = await canvas(yard(), { assets: [model()], files: { [BLOB]: plate() }, loading: loading.promise });
  await settle(8);
  late.made.end?.();
  loading.resolve(undefined);
  await settle(8);
  assert.deepEqual([late.drawing.count("dispose"), late.drawing.count("set")], [1, 0]);
});

test("once the last scene leaves the view the stage is drawn empty, and nothing of it stays behind the board", async () => {
  const { made, drawing, root, node, frame } = await canvas(yard(), { assets: [model()], files: { [BLOB]: plate() } });
  await settle(8);
  (node("yard").classed("cv-content")[0] as Page).rect = { x: 40, y: 40, width: 640, height: 400 };
  made.resize();
  frame();
  const drawn = () => (drawing.did.findLast(([what]) => what === "frame")?.[1] as unknown[]).length;
  assert.equal(drawn(), 1);
  made.camera.zoom = 0.2;
  root.button("Zoom out").click();
  frame();
  assert.equal(drawn(), 0);
});

test("a scene that cannot be put together is a labeled refusal, and holds nothing", async () => {
  const opened = await canvas([], { assets: [model()], files: { [BLOB]: plate() } });
  opened.drawing.breaks = true;
  opened.home.says("canvas.changes", batch(5, yard().map((node) => ({ ...node, changed: 5 })), [], [model()]));
  await settle(8);
  assert.deepEqual([words(opened.node("yard"), "cv-scene-note"), opened.made.viewports.ledger.total, opened.drawing.count("model let go")], [["This scene isn’t drawn: it couldn’t be put together."], 0, 1]);
});

/** Says how large the scenes of a canvas stand on the screen, one beside the other, and draws what waits to be: answers which were asked for, or nothing where no frame was. */
const drawnBeside = ({ node, frame, drawing }: Opened, ...scenes: string[]) => {
  for (const [nth, scene] of scenes.entries()) (node(scene).classed("cv-content")[0] as Page).rect = { x: 40 + nth * 300, y: 40, width: 280, height: 400 };
  const was = drawing.count("frame");
  frame();
  return drawing.count("frame") === was ? [] : (drawing.did.findLast(([what]) => what === "frame")?.[1] as [string][]).map(([scene]) => scene);
};
const FAILED = "This scene isn’t drawn: something in it couldn’t be drawn.";

test("a scene that fails as it is drawn says so and holds nothing, the others are drawn on by what takes the place of what drew it, and it is drawn again once it is another", async () => {
  const hall = view("hall", { scene: { ground: "grid" } }, at(700, 40, 280, 400));
  const opened = await canvas([...yard(), hall], { assets: [model()], files: { [BLOB]: plate() } });
  const { home, made, node, drawing, root } = opened;
  await settle(8);
  const says = () => [words(node("yard"), "cv-scene-note")[0], words(node("hall"), "cv-scene-note")[0]];
  const drawn = () => drawnBeside(opened, "yard", "hall");
  const poster = (scene: string) => node(scene).classed("cv-poster")[0] as Page;
  const surface = () => root.classed("cv-gl");
  drawing.plays.add("hall");
  drawing.seen = { ...drawing.seen, labels: [{ node: "span", says: "2 m" }] };
  home.says("canvas.changes", batch(5, [...yard(), hall].map((node) => ({ ...node, changed: 5 }))));
  await settle(8);
  assert.deepEqual([drawn().sort(), says(), words(node("yard"), "cv-word"), node("yard").classed("cv-views")[0]?.children.length], [["hall", "yard"], ["", ""], ["2 m"], 1]);
  const [first] = surface();
  drawing.spoiled.add("yard");
  assert.deepEqual([drawn().sort(), says(), made.viewports.ledger.of("yard")], [["hall", "yard"], [FAILED, ""], 0]);
  // Nothing is left to look at in it. The other shows its last picture until it is drawn anew.
  assert.deepEqual([words(node("yard"), "cv-word"), node("yard").classed("cv-views")[0]?.children.length, poster("hall").hidden, (poster("hall") as unknown as HTMLCanvasElement).width > 0], [[], 0, false, true]);
  await settle(8);
  // What drew it is given up with its context and its surface, and another draws in its place.
  assert.deepEqual([opened.loads(), drawing.count("dispose"), drawing.count("release"), surface().length, surface()[0] === first], [2, 1, 1, 1, false]);
  // What plays in the other plays on, and the one that failed is not tried again as it is.
  assert.deepEqual([drawn(), drawn(), says(), poster("hall").hidden], [["hall"], ["hall"], [FAILED, ""], true]);
  drawing.spoiled.clear();
  home.says("canvas.changes", batch(6, yard().map((node) => ({ ...node, changed: 6 }))));
  await settle(8);
  assert.deepEqual([drawn().sort(), says()], [["hall", "yard"], ["", ""]]);
  // It fails while what it is to be next is being made: that is made all the same.
  const file = later<void>();
  drawing.waits = file.promise;
  const other = fixtureDigest(5);
  home.files.set(other, { media: "glb", size: plate().byteLength, bytes: plate() });
  home.says("canvas.changes", batch(7, [view("bracket", { model: { asset: "bracket_r5" } }, { inside: "yard", name: "Bracket", changed: 7 })], [], [model({ asset: "bracket_r5", blob: other })]));
  await settle(8);
  drawing.spoiled.add("yard");
  assert.deepEqual([drawn().sort(), says()], [["hall", "yard"], [FAILED, ""]]);
  drawing.spoiled.clear();
  file.resolve();
  await settle(12);
  assert.deepEqual([drawn().sort(), says()], [["hall", "yard"], ["", ""]]);
});

test("scenes that fail one after the other are each let go of once, and what is whole is drawn", async () => {
  const scenes = ["a", "b", "c"];
  const opened = await canvas(scenes.map((name, nth) => view(name, { scene: {} }, at(40 + nth * 300, 40, 280, 400))));
  await settle(8);
  const { drawing, node } = opened;
  for (const name of ["a", "b"]) drawing.spoiled.add(name);
  const says = () => scenes.map((name) => words(node(name), "cv-scene-note")[0]);
  const rounds: unknown[] = [];
  for (let nth = 0; nth < 4; nth++) {
    rounds.push([drawnBeside(opened, ...scenes), says()]);
    await settle(8);
  }
  assert.deepEqual(rounds, [[scenes, [FAILED, NO_PICTURE, NO_PICTURE]], [["b", "c"], [FAILED, FAILED, NO_PICTURE]], [["c"], [FAILED, FAILED, ""]], [[], [FAILED, FAILED, ""]]]);
  assert.deepEqual([opened.loads(), drawing.count("release")], [3, 2]);
});

test("what a scene that failed was made of is free once it is let go of, however many fail, and the ledger holds what is drawn alone", async () => {
  setFlagsFromString("--expose-gc");
  const collect = runInNewContext("gc") as () => void;
  const card = new Card();
  const box = view("box", { solid: { form: "cuboid", size: { x: 1_000_000, y: 1_000_000, z: 1_000_000 } } }, { inside: "hall" });
  const opened = await canvas([...yard(), view("hall", { scene: { ground: "none" } }, at(700, 40, 280, 400)), box], { assets: [model()], files: { [BLOB]: plate() }, card });
  const { home, made, node } = opened;
  await settle(12);
  const { ledger } = made.viewports;
  const [whole, hall] = [ledger.total, ledger.of("hall")];
  assert.ok(ledger.of("yard") > 0 && hall > 0);
  // The model of the first scene cannot be drawn: it alone has six places in its order.
  card.spoils = SQUARE.indices.length;
  const says = () => [words(node("yard"), "cv-scene-note")[0], words(node("hall"), "cv-scene-note")[0]];
  for (let nth = 1; nth <= 3; nth++) {
    drawnBeside(opened, "yard", "hall");
    assert.deepEqual([says()[0], ledger.of("yard")], [FAILED, 0]);
    await settle(12);
    const was = card.drawn;
    drawnBeside(opened, "yard", "hall");
    assert.deepEqual([says(), ledger.of("hall"), card.drawn > was, card.stages, card.lost], [[FAILED, ""], hall, true, nth + 1, nth]);
    await new Promise((done) => setTimeout(done));
    collect();
    assert.deepEqual([card.shapes.length, card.shapes.filter((shape) => shape.deref()).length], [nth, 0], `after ${nth}`);
    home.says("canvas.changes", batch(4 + nth, yard().map((node) => ({ ...node, changed: 4 + nth }))));
    await settle(12);
  }
  // Once it can be drawn it is, and is charged what it was.
  card.spoils = undefined;
  drawnBeside(opened, "yard", "hall");
  const poster = (scene: string) => ledger.of(node(scene).classed("cv-poster")[0] as object);
  assert.deepEqual([says(), ledger.total - poster("yard") - poster("hall")], [["", ""], whole]);
});

test("what a scene draws without stays said for as long as it does, and an avatar is said to stand at rest only where nothing plays it", async () => {
  const avatar = new GlbFile();
  avatar.mesh(SQUARE.positions, SQUARE.indices, { name: "body" });
  avatar.json.extensionsUsed = ["VRMC_vrm"];
  const nodes = [view("yard", { scene: {} }, at(40, 40, 640, 400)), view("mika", { model: { asset: "bracket_r4" } }, { inside: "yard", name: "Mika" }), view("kiko", { model: { asset: "bracket_r4" } }, { inside: "yard", name: "Kiko" })];
  const given: unknown[] = [];
  const opened = await canvas([], { assets: [model({ media: "vrm" })], files: { [BLOB]: avatar.done().buffer as ArrayBuffer }, extensions: { avatar: (...with_) => (given.push(with_), undefined) } });
  // The host's build plays Mika. Kiko it does not.
  opened.drawing.avatars.add("mika");
  opened.drawing.missing = ["A compressed texture of it isn’t drawn on this screen."];
  opened.home.says("canvas.changes", batch(5, nodes.map((node) => ({ ...node, changed: 5 })), [], [model({ media: "vrm" })]));
  await settle(8);
  const says = () => words(opened.node("yard"), "cv-scene-note")[0] ?? "";
  assert.match(says(), /“Kiko” is shown at rest/);
  assert.doesNotMatch(says(), /“Mika” is shown at rest/);
  assert.match(says(), /“Mika”: A compressed texture of it isn’t drawn on this screen\./);
  // The node is renamed. Its model is kept, and so is what is said of it.
  opened.home.says("canvas.changes", batch(6, [{ ...(nodes[2] as NodeView), name: "Kiko the second", changed: 6 }]));
  await settle(8);
  assert.deepEqual([opened.drawing.count("model"), /“Kiko the second” is shown at rest/.test(says()), /“Kiko the second”: A compressed texture of it isn’t drawn/.test(says())], [1, true, true]);
});

test("what was decoded for a desk is let go of when the screen comes to be held in a hand, and decoded again at a hand's size", async () => {
  const closed: string[] = [];
  const sizes: ImageBitmapOptions[] = [];
  const bitmap = async (_: unknown, sized: ImageBitmapOptions) => {
    const nth = sizes.push(sized);
    return { close: () => void closed.push(`bitmap ${nth}`) } as ImageBitmap;
  };
  const wide = { ...wood(1, Math.ceil((4096 * 2048 * 16) / 3)), width: 4096, height: 2048 };
  const nodes = [photo, view("yard", { scene: {} }, at(40, 560, 300, 30)), box(1)];
  const { made, held, drawing, root } = await canvas(nodes, { assets: [picture(4096, 2048), wide], files: { [BLOB]: png(4096, 2048).buffer as ArrayBuffer, [wide.blob]: png(4096, 2048).buffer as ArrayBuffer }, bitmap });
  await settle(8);
  // What the scene has on the graphics card, and with it the picture of the board as it is decoded.
  const charge = (shrink: number) => Math.ceil(((4096 / shrink) * (2048 / shrink) * 16) / 3) + 12 * 96 + 64 + (4096 / shrink) * (2048 / shrink) * 4;
  assert.deepEqual([sizes, drawing.did.filter(([what]) => what === "picture"), made.viewports.ledger.total], [[{}], [["picture", 4096, 2048, 1]], charge(1)]);
  held.as = "hand";
  made.resize();
  root.button("Canvas").click();
  await settle(8);
  assert.deepEqual([sizes[1], closed, drawing.did.filter(([what]) => what === "picture" || what === "picture let go"), made.viewports.ledger.total], [{ resizeWidth: 2048, resizeHeight: 1024, resizeQuality: "high" }, ["bitmap 1"], [["picture", 4096, 2048, 1], ["picture let go"], ["picture", 4096, 2048, 2]], charge(2)]);
});

test("a picture whose node comes to name a file that is refused is let go of, and nothing of it stays behind the refusal", async () => {
  const closed: number[] = [];
  const bitmap = async () => ({ close: () => void closed.push(1) }) as ImageBitmap;
  const { home, node } = await canvas([photo], { assets: [picture(640, 480)], files: { [BLOB]: png(640, 480).buffer as ArrayBuffer }, bitmap });
  await settle(8);
  assert.equal(closed.length, 0);
  home.says("canvas.changes", batch(6, [{ ...photo, is: { image: { asset: "nowhere", says: "The yard in spring" } }, changed: 6 }]));
  await settle(8);
  assert.deepEqual([closed.length, words(node("pic"), "cv-placeholder")], [1, ["“The yard in spring” isn’t drawn: its picture isn’t on this canvas."]]);
});

test("an answer to a press in a scene is dropped once the node it met is another, the scene was made anew, or a newer press was made", async () => {
  const hit = { node: "bracket", hit: { of: { asset: BLOB }, node_index: 0, world: { x: 1, y: 0, z: 0 }, point: { x: 1, y: 0, z: 0 }, normal: { x: 0, y: 1, z: 0 }, atRest: true } };
  const { home, drawing, node, pointed } = await canvas([...yard(), view("memo", { note: { text: "n" } }, at(720, 40, 200, 200))], { assets: [model()], files: { [BLOB]: plate() } });
  await settle(8);
  const slot = node("yard").classed("cv-content")[0] as Page;
  slot.rect = { x: 40, y: 40, width: 640, height: 400 };
  const press = (met: Promise<unknown>) => {
    drawing.casts = met;
    for (const type of ["pointerdown", "pointerup"]) slot.dispatch(type, { pointerId: 1, pointerType: "mouse", clientX: 100, clientY: 100 });
  };
  // Something else on the canvas changes while the ray is cast: the pick stands, at the revision it was made at.
  const first = later<unknown>();
  press(first.promise);
  home.says("canvas.changes", batch(6, [view("memo", { note: { text: "changed" } }, { changed: 6, ...at(720, 40, 200, 200) })]));
  first.resolve(hit);
  await settle(8);
  assert.deepEqual(pointed.at(-1), { revision: 4, nodes: ["bracket"], pick: { asset: BLOB, node_index: 0, world: { x: 1_000_000, y: 0, z: 0 }, point: { x: 1_000_000, y: 0, z: 0 }, normal: { x: 0, y: 1_000_000, z: 0 } } });

  // A newer press makes an older one's answer nobody's.
  const [older, newer] = [later<unknown>(), later<unknown>()];
  const picks = pointed.length;
  press(older.promise);
  press(newer.promise);
  older.resolve({ ...hit, hit: { ...hit.hit, node_index: 7 } });
  newer.resolve(undefined);
  await settle(8);
  assert.equal(pointed.length, picks);

  // The model is removed and another is made under its name while the ray is cast.
  const late = later<unknown>();
  press(late.promise);
  home.says("canvas.changes", batch(8, [view("bracket", { model: { asset: "bracket_r4" } }, { inside: "yard", name: "Bracket", made: 8, changed: 8 })], [{ node: "bracket", at: 7 }]));
  await settle(8);
  const after = pointed.length;
  late.resolve(hit);
  await settle(8);
  assert.deepEqual([pointed.length, pointed.at(-1)?.revision === 8 && pointed.at(-1)?.pick !== undefined], [after, false]);
});

test("where a pointer is inside a form is told to nobody, from the moment it goes down to the moment it is let go", async () => {
  const { home, stage, node, time } = await canvas([lunch(fixtureDigest(1))]);
  home.says("canvas.presence", { you: 1, here: [], left: [], done: true });
  time.pass(200);
  await settle();
  const told = home.asked("canvas.tell").length;
  const dish = node("lunch").tagged("input")[0] as Page;
  for (const [type, x] of [["pointerdown", 60], ["pointermove", 64], ["pointermove", 90], ["pointerup", 90]] as const) {
    stage.dispatch(type, { pointerId: 1, pointerType: "mouse", button: 0, clientX: x, clientY: 120, target: dish });
    time.pass(200);
    await settle();
  }
  assert.deepEqual([home.asked("canvas.tell").length, home.asked("canvas.tell").some(({ now }) => now.cursor)], [told, false]);
  // Over the board itself it is told, and once it is back in the form, told to be nowhere.
  pointer(stage, "pointermove", 700, 500);
  time.pass(200);
  await settle();
  assert.deepEqual(home.asked("canvas.tell").at(-1)?.now.cursor, { board: { x: 700, y: 500 } });
  stage.dispatch("pointermove", { pointerId: 1, pointerType: "mouse", clientX: 64, clientY: 120, target: dish });
  time.pass(200);
  await settle();
  assert.equal(home.asked("canvas.tell").at(-1)?.now.cursor, undefined);
});

test("a finger on a scene that has not the focus moves the board, and a second finger joins the first wherever it comes down", async () => {
  const { made, stage, node } = await canvas([...yard(), view("plan", { box: { title: "Plan", text: "Words of the box" } }, at(720, 40, 240, 200))], { assets: [model()], files: { [BLOB]: plate() } });
  await settle(8);
  const slot = node("yard").classed("cv-content")[0] as Page;
  const finger = (type: string, id: number, x: number, y: number, target: Page) => stage.dispatch(type, { pointerId: id, pointerType: "touch", clientX: x, clientY: y, target });
  finger("pointerdown", 1, 200, 200, slot);
  finger("pointermove", 1, 260, 230, slot);
  finger("pointerup", 1, 260, 230, slot);
  // The board went with the finger, and nothing was picked out by it.
  assert.deepEqual([made.camera.x, made.camera.y, made.pointing()], [440, 270, undefined]);

  // One finger on empty board, and a second on the words of a box: the board is pinched.
  const text = node("plan").classed("cv-content")[0] as Page;
  finger("pointerdown", 1, 900, 500, stage);
  finger("pointerdown", 2, 800, 100, text);
  finger("pointermove", 2, 700, 100, text);
  finger("pointerup", 2, 700, 100, text);
  finger("pointerup", 1, 900, 500, stage);
  assert.deepEqual([made.camera.zoom > 1, made.pointing()], [true, undefined]);
});

test("the strip beside a node is clipped by nothing, however deep the node lies, and only what a node says is cut to what its boxes leave", async () => {
  const nodes = [
    view("outer", { box: { title: "Outer" } }, at(40, 40, 300, 200)),
    view("inner", { box: { title: "Inner" } }, { inside: "outer", ...at(10, 150, 250, 200) }),
    view("top", { button: { label: "Go" } }, { inside: "inner", face: fixtureDigest(16), order: 1, ...at(16, 4, 160, 40) }),
    view("half", { note: { text: "half" } }, { inside: "inner", order: 2, ...at(16, 30, 160, 40) }),
    view("under", { button: { label: "Hidden" } }, { inside: "inner", face: fixtureDigest(17), order: 3, ...at(16, 60, 160, 40) }),
  ];
  const { node } = await canvas(nodes);
  const clip = (of: Page, part: string) => (of.classed(part)[0] as Page).style.clipPath;
  // The inner box reaches 150 past the outer one's bottom: of what it says, that much is cut.
  assert.equal(clip(node("inner"), "cv-content"), "inset(0px 0px 150px 0px)");
  // A control at its top is whole, with its strip above it; no part between it and the board clips anything.
  assert.deepEqual([clip(node("top"), "cv-content"), clip(node("top"), "cv-strip"), clip(node("inner"), "cv-inside"), clip(node("outer"), "cv-inside"), node("top").classList.contains("cv-cut")], ["", undefined, undefined, undefined, false]);
  // One that lies half below what the outer box leaves is cut there, and one wholly below it is cut away with its strip.
  assert.equal(clip(node("half"), "cv-content"), "inset(0px 0px 20px 0px)");
  assert.deepEqual([clip(node("under"), "cv-content"), node("under").classList.contains("cv-cut")], ["inset(0px 0px 40px 0px)", true]);
});

test("what became of a sending in a reading that is over is said beside nothing", async () => {
  const sent = later<unknown>();
  const { home, node } = await canvas([lunch(fixtureDigest(1))], { answers: { "canvas.act": () => sent.promise } });
  const dish = node("lunch").tagged("input")[0] as Page;
  dish.value = "Soup";
  dish.dispatch("input");
  node("lunch").button("Order").click();
  await settle();
  home.says("canvas.changes", { reread: true });
  await settle();
  sent.resolve({ acted: { revision: 5, told: false } });
  await settle();
  assert.deepEqual([words(node("lunch"), "cv-status"), node("lunch").tagged("input")[0]?.value], [[""], ""]);
});

test("a model that is done in the very moment the canvas ends is let go of, and nothing is drawn after the end", async () => {
  for (let turns = 0; turns < 8; turns++) {
    const waits = later<unknown>();
    const opened = await canvas([], { assets: [model()], files: { [BLOB]: plate() } });
    opened.drawing.waits = waits.promise;
    opened.home.says("canvas.changes", batch(5, yard().map((node) => ({ ...node, changed: 5 })), [], [model()]));
    await settle(8);
    // The canvas ends a different number of turns after the model is made, each time.
    let wait = waits.promise;
    for (let turn = 0; turn < turns; turn++) wait = wait.then(() => {});
    void wait.then(() => opened.made.end?.());
    waits.resolve(undefined);
    await settle(8);
    const did = opened.drawing.did.map(([what]) => what);
    assert.deepEqual([did.filter((what) => what === "model let go").length, did.lastIndexOf("set") < did.lastIndexOf("dispose"), opened.made.viewports.ledger.total], [1, true, 0], `${turns} turns: ${did.join(" ")}`);
  }
});

test("a press while a scene is being made anew is a press on what is drawn: it names that, at the revision it was drawn from, or nothing", async () => {
  const OTHER = `sha256:${"7".repeat(64)}`;
  const hit = { node: "bracket", hit: { of: { asset: BLOB }, node_index: 0, world: { x: 1, y: 0, z: 0 }, point: { x: 1, y: 0, z: 0 }, normal: { x: 0, y: 1, z: 0 }, atRest: true } };
  const { home, drawing, node, pointed } = await canvas(yard(), { assets: [model(), model({ asset: "bracket_r5", blob: OTHER })], files: { [BLOB]: plate(), [OTHER]: plate() } });
  await settle(8);
  const slot = node("yard").classed("cv-content")[0] as Page;
  slot.rect = { x: 40, y: 40, width: 640, height: 400 };
  const press = () => ["pointerdown", "pointerup"].forEach((type) => slot.dispatch(type, { pointerId: 1, pointerType: "mouse", clientX: 100, clientY: 100 }));
  // The node comes to show another file at revision 6, and that file is still being made.
  const loading = later<unknown>();
  drawing.waits = loading.promise;
  home.says("canvas.changes", batch(6, [{ ...(yard()[1] as NodeView), is: { model: { asset: "bracket_r5" } }, changed: 6 }]));
  await settle(8);
  // What is on the screen is still the first file, drawn from revision 4: that is what the press names.
  drawing.casts = Promise.resolve(hit);
  press();
  await settle(8);
  assert.deepEqual([pointed.at(-1)?.revision, pointed.at(-1)?.pick?.asset], [4, BLOB]);

  // The node is replaced outright while the old drawing still stands: a press on it names nothing.
  home.says("canvas.changes", batch(8, [view("bracket", { model: { asset: "bracket_r5" } }, { inside: "yard", name: "Bracket", made: 8, changed: 8 })], [{ node: "bracket", at: 7 }]));
  await settle(8);
  const picks = pointed.filter((one) => one?.pick).length;
  press();
  await settle(8);
  assert.equal(pointed.filter((one) => one?.pick).length, picks);
  // Once the new drawing is there, a press names it, at the revision it was drawn from.
  loading.resolve(undefined);
  await settle(8);
  drawing.casts = Promise.resolve({ ...hit, hit: { ...hit.hit, of: { asset: OTHER } } });
  press();
  await settle(8);
  assert.deepEqual([pointed.at(-1)?.revision, pointed.at(-1)?.pick?.asset], [8, OTHER]);
});

test("a picture is asked for by the file its name stands for now, whatever a page that comes late says the name stood for", async () => {
  const [old, now] = ["1", "2"].map((digit) => ({ ...picture(64, 64), asset: "photo", blob: `sha256:${digit.repeat(64)}` })) as [Asset, Asset];
  const pic = (asset: string, changed: number) => view("pic", { image: { asset, says: "The photo" } }, { ...at(300, 40, 64, 64), changed });
  const memo = view("memo", { note: { text: "n" } }, at(40, 40, 200, 200));
  const late = later<unknown>();
  const { home, root } = await canvas([], { answers: { "canvas.read": ({ after }: { after?: string }) => (after === undefined ? paged(4, [memo], { next: "memo" }) : late.promise) }, files: { [now.blob]: png(64, 64).buffer as ArrayBuffer }, bitmap: async () => ({ close: () => {} }) as ImageBitmap });
  // The picture is another file for a while, and then a new file under the first one's name.
  home.says("canvas.changes", batch(5, [pic("other", 5)], [], [{ ...now, asset: "other", blob: `sha256:${"3".repeat(64)}` }]));
  home.says("canvas.changes", batch(6, [pic("photo", 6)], [], [now]));
  await settle(8);
  late.resolve(paged(4, [pic("photo", 4)], { assets: [old] }));
  await settle(8);
  // It is painted, and nothing stands in its place.
  assert.deepEqual([home.asked("asset").some(({ blob }) => blob === old.blob), home.asked("asset").at(-1), root.all.some((element) => element.getAttribute("data-node") === "pic")], [false, { blob: now.blob }, false]);
});

test("a picture whose file the canvas has no room for any more is let go of at once, and its place says so", async () => {
  const closed: number[] = [];
  const bitmap = async () => ({ close: () => void closed.push(1) }) as ImageBitmap;
  const files = Array.from({ length: 64 }, (_, nth) => ({ ...picture(64, 64), asset: `p${String(nth).padStart(2, "0")}`, blob: `sha256:${String(nth).padStart(64, "0")}` }));
  const last = files[63] as Asset;
  const named = (file: Asset, nth: number) => view(`far${nth}`, { image: { asset: file.asset } }, at(90_000 + nth * 100, 40, 64, 64));
  const { home, node, root } = await canvas([view("pic", { image: { asset: "p63", says: "The last one" } }, at(40, 40, 64, 64)), ...files.slice(0, 63).map(named)], { assets: files, files: { [last.blob]: png(64, 64).buffer as ArrayBuffer }, bitmap });
  await settle(8);
  assert.deepEqual([closed.length, root.all.some((element) => element.getAttribute("data-node") === "pic")], [0, false]);
  // A file whose name comes before all of them, named by a node that comes with it, makes this one the sixty-fifth.
  home.says("canvas.changes", batch(5, [view("first", { image: { asset: "a00" } }, { changed: 5, ...at(90_000, 400, 64, 64) })], [], [{ ...picture(64, 64), asset: "a00", blob: `sha256:${"f".repeat(64)}` }]));
  await settle(8);
  assert.deepEqual([closed.length, words(node("pic"), "cv-placeholder")], [1, ["“The last one” isn’t drawn: This canvas has more than 64 files."]]);
});

test("a wheel turned over a scene that has the focus moves that scene nearer, and the board behind it not at all", async () => {
  const { made, stage, node, frame, drawing } = await canvas(yard(), { assets: [model()], files: { [BLOB]: plate() } });
  await settle(8);
  const slot = node("yard").classed("cv-content")[0] as Page;
  slot.rect = { x: 40, y: 40, width: 640, height: 400 };
  Object.assign(document, { activeElement: slot });
  const handled = { stopped: false, defaultPrevented: false };
  const wheel = { deltaX: 0, deltaY: 60, clientX: 100, clientY: 100, target: slot, stopPropagation: () => void (handled.stopped = true), preventDefault: () => void (handled.defaultPrevented = true) };
  slot.dispatch("wheel", wheel);
  frame();
  const look = (drawing.did.findLast(([what]) => what === "frame") as unknown[])[1];
  assert.deepEqual([handled, look !== undefined], [{ stopped: true, defaultPrevented: true }, true]);
  // Should it reach the board all the same, the board leaves what was already used alone.
  stage.dispatch("wheel", { ...wheel, defaultPrevented: true });
  assert.deepEqual([made.camera.x, made.camera.y], [500, 300]);
  // Without the focus the scene takes none of it, and the board moves.
  Object.assign(document, { activeElement: undefined });
  const passed = { stopped: false };
  slot.dispatch("wheel", { ...wheel, stopPropagation: () => void (passed.stopped = true) });
  stage.dispatch("wheel", { ...wheel, target: stage });
  assert.deepEqual([passed.stopped, made.camera.y], [false, 360]);
});

type Asked = { of?: { acts?: string }; after?: string };
const forActs = (home: { asked(op: string): Record<string, any>[] }) => home.asked("canvas.read").filter(({ of }) => of?.acts).map(({ of, after }) => [of.acts, after]);

test("one read of a canvas is on its way at a time: two controls that were used are read of one after the other", async () => {
  const pressed: Acted = { person: "per_ben", revision: 3, at: 1_800_000_000_000, did: { pressed: {} } };
  const control = (node: string, x: number) => view(node, { button: { label: node } }, { ...at(x, 40, 200, 40), face: fixtureDigest(1), acted: { people: 1, last: 3 } });
  const waits: ReturnType<typeof later<unknown>>[] = [];
  let flying = 0;
  let most = 0;
  const read = ({ of }: Asked) => {
    if (!of?.acts) return paged(4, [control("go", 40), control("stop", 300)]);
    const wait = later<unknown>();
    waits.push(wait);
    most = Math.max(most, ++flying);
    return wait.promise.finally(() => flying--);
  };
  const { home, node } = await canvas([], { answers: { "canvas.read": read } });
  assert.deepEqual(forActs(home), [["go", undefined]]);
  // Each read waits its turn in the order it was asked: the other control's first page, then the first one's next.
  waits[0]?.resolve({ acts: { revision: 4, acts: [{ ...pressed, revision: 2 }], next: "p2" } });
  await settle();
  assert.deepEqual(forActs(home), [["go", undefined], ["stop", undefined]]);
  waits[1]?.resolve({ acts: { revision: 4, acts: [pressed] } });
  await settle();
  assert.deepEqual(forActs(home), [["go", undefined], ["stop", undefined], ["go", "p2"]]);
  waits[2]?.resolve({ acts: { revision: 4, acts: [pressed] } });
  await settle();
  assert.equal(most, 1);
  for (const name of ["go", "stop"]) assert.match(words(node(name), "cv-acted")[0] ?? "", /^Ben pressed this · /);
});

test("a canvas nobody looks at any more reads no further page of who used a control, and draws nothing of a page that comes", async () => {
  const pressed: Acted = { person: "per_ben", revision: 3, at: 1_800_000_000_000, did: { pressed: {} } };
  const go = view("go", { button: { label: "Go" } }, { ...at(40, 40, 200, 40), face: fixtureDigest(1), acted: { people: 1, last: 3 } });
  const stop = { ...go, node: "stop", ...at(300, 40, 200, 40) };
  for (const ends of ["end", "reread", "another"] as const) {
    const wait = later<unknown>();
    const { home, made, node } = await canvas([go, stop], { answers: { "canvas.read": ({ of }: Asked) => (of?.acts ? wait.promise : paged(4, [go, stop])) } });
    const strip = node("go").classed("cv-strip")[0] as Page;
    assert.deepEqual([forActs(home), words(strip, "cv-acted")], [[["go", undefined]], ["Used by 1 person"]]);
    if (ends === "end") made.end?.();
    else if (ends === "reread") home.answers["canvas.read"] = () => new Promise(() => {});
    if (ends === "reread") home.says("canvas.changes", { reread: true });
    if (ends === "another") home.says("canvas.changes", batch(6, [{ ...go, made: 6, changed: 6, acted: { people: 1, last: 3 } }], [{ node: "go", at: 5 }]));
    const before = forActs(home).length;
    // Its page comes late, with the act and with more to read: none of it is read on, and the strip that was drawn stays as it was.
    wait.resolve({ acts: { revision: 4, acts: [pressed], next: "p2" } });
    await settle(8);
    assert.deepEqual([words(strip, "cv-acted"), forActs(home).slice(before).filter(([of, after]) => of === "go" && after !== undefined)], [["Used by 1 person"], []], ends);
    // Nothing waits behind it for a canvas that ended: the other control's read is not made.
    if (ends === "end") assert.deepEqual(forActs(home), [["go", undefined]]);
  }
});

test("an answer names a choice of the form on the screen only where that form is of the sending's own revision: how far the rest of the canvas was read says nothing of it", async () => {
  // The screen has the form as of revision 3. Someone sent at revision 5, after revision 4 may have turned the choices round.
  const sent: Acted = { person: "per_ben", revision: 5, at: 1_800_000_000_000, did: { sent: [{ key: "day", value: { picked: [1] } }] } };
  const form = { ...lunch(fixtureDigest(1)), changed: 3, acted: { people: 1, last: 5 } };
  const { node, root, home, made } = await canvas([form], { answers: { "canvas.read": ({ of }: Asked) => (of?.acts ? { acts: { revision: 5, acts: [sent] } } : paged(3, [form])) } });
  const listed = async () => {
    node("lunch").button("Everyone who used Lunch").click();
    await settle();
    return (root.classed("cv-acts")[0] as Page).tagged("li")[0]?.textContent ?? "";
  };
  assert.match(await listed(), /Sent: Day = Choice 2 \(the form has changed since\)$/);
  // Something else on the canvas is told at revision 5: the canvas is read that far, and the form on the screen is still the one of revision 3.
  home.says("canvas.changes", batch(5, [view("aside", { note: { text: "x" } }, { ...at(500, 40, 100, 100), changed: 5 })]));
  await settle();
  assert.deepEqual([made.store.revision, made.store.view("lunch")?.changed], [5, 3]);
  assert.match(await listed(), /Sent: Day = Choice 2 \(the form has changed since\)$/);
  // Once the form itself is the one of the sending's revision, the place is the choice standing there.
  home.says("canvas.changes", batch(5, [{ ...form, changed: 5 }]));
  await settle();
  assert.match(await listed(), /Sent: Day = Tuesday$/);
  // Written after the sending, it is another form again.
  home.says("canvas.changes", batch(6, [{ ...form, changed: 6 }]));
  await settle();
  assert.match(await listed(), /Sent: Day = Choice 2 \(the form has changed since\)$/);
});

test("who used a form last is said in its strip alone when it is read: the form is not drawn anew, and what is typed into it stays under its caret", async () => {
  const sent: Acted = { person: "per_ben", revision: 3, at: 1_800_000_000_000, did: { sent: [{ key: "dish", value: { words: "Soup" } }] } };
  const form = { ...lunch(fixtureDigest(1)), acted: { people: 1, last: 3 } };
  const acts = later<unknown>();
  const { node } = await canvas([form], { answers: { "canvas.read": ({ of }: Asked) => (of?.acts ? acts.promise : paged(4, [form])) } });
  const [whole, body, dish] = [node("lunch"), node("lunch").classed("cv-content")[0] as Page, node("lunch").tagged("input")[0] as Page];
  dish.value = "Sou";
  dish.dispatch("input");
  assert.deepEqual(words(whole, "cv-acted"), ["Used by 1 person"]);
  acts.resolve({ acts: { revision: 4, acts: [sent] } });
  await settle();
  assert.match(words(node("lunch"), "cv-acted")[0] ?? "", /^Ben sent this · .+ · used by 1 person$/);
  // The node, what it says and the field that is typed into are the very elements they were.
  assert.deepEqual([node("lunch") === whole, node("lunch").classed("cv-content")[0] === body, node("lunch").tagged("input")[0] === dish, dish.value], [true, true, true, "Sou"]);
});

test("a further page of who used a control that waits its turn is not asked for once the reading began again or the control is another", async () => {
  const pressed: Acted = { person: "per_ben", revision: 3, at: 1_800_000_000_000, did: { pressed: {} } };
  const control = (node: string, x: number) => view(node, { button: { label: node } }, { ...at(x, 40, 200, 40), face: fixtureDigest(1), acted: { people: 1, last: 3 } });
  for (const ends of ["reread", "another"] as const) {
    const waits: ReturnType<typeof later<unknown>>[] = [];
    let pages = 0;
    const read = ({ of }: Asked) => {
      // The canvas is read once: a reading that begins again waits for its page for good.
      if (!of?.acts) return pages++ === 0 ? paged(4, [control("go", 40), control("stop", 300)]) : new Promise(() => {});
      const wait = later<unknown>();
      waits.push(wait);
      return wait.promise;
    };
    const { home } = await canvas([], { answers: { "canvas.read": read } });
    // The first control's first page says there is more: its next waits behind the other control's read, which is on its way.
    waits[0]?.resolve({ acts: { revision: 4, acts: [{ ...pressed, revision: 2 }], next: "p2" } });
    await settle();
    assert.deepEqual(forActs(home), [["go", undefined], ["stop", undefined]]);
    if (ends === "reread") home.says("canvas.changes", { reread: true });
    else home.says("canvas.changes", batch(6, [{ ...control("go", 40), made: 6, changed: 6 }], [{ node: "go", at: 5 }]));
    await settle();
    waits[1]?.resolve({ acts: { revision: 4, acts: [pressed] } });
    await settle(8);
    // Its turn came, and it was not asked for. The control that is another is read of from its own first page.
    assert.deepEqual(forActs(home).filter(([, after]) => after !== undefined), [], ends);
    assert.deepEqual(forActs(home).slice(2), ends === "another" ? [["go", undefined]] : [], ends);
  }
});

test("while a world is walked the board's 3D has no context, and has one of its own again when a scene is next looked at", async () => {
  const made: FakeStage[] = [];
  const surfaces: unknown[] = [];
  const appearance = new Appearance(new FakeKernel().as);
  const waits = [later<void>(), later<void>()];
  const worlds: string[] = [];
  const { root, made: canvas } = await canvasOf(appearance, async (surface, _extensions, isWanted) => {
    await waits[surfaces.length === 0 ? 0 : 1]?.promise;
    if (!isWanted()) return undefined;
    surfaces.push(surface);
    made.push(new FakeStage());
    return made.at(-1);
  }, worlds);
  assert.equal(root.classed("cv-gl").length, 1);
  // Gone before it was loaded: none is made.
  appearance.setLens("voxel");
  waits[0]?.resolve();
  await settle();
  assert.deepEqual([made.length, worlds, root.classed("cv-gl").length, canvas.viewports.loaded], [0, ["voxel"], 0, false]);
  appearance.setLens("studio");
  await settle();
  assert.deepEqual([made.length, canvas.viewports.loaded, root.classed("cv-gl").length], [1, true, 1]);
  const first = root.classed("cv-gl")[0] as Page;
  appearance.setLens("citadel");
  await settle();
  assert.deepEqual([made[0]?.count("dispose"), made[0]?.count("release"), root.classed("cv-gl").length], [1, 1, 0]);
  // The loss of the context that was given up is no loss of anything on the screen.
  first.dispatch("webglcontextlost");
  assert.equal(canvas.viewports.stopped, false);
  waits[1]?.resolve();
  appearance.setLens("studio");
  await settle();
  assert.deepEqual([made.length, made[1]?.count("set"), new Set(surfaces).size], [2, 1, 2], "a surface of its own, with the scene on it");
  canvas.end?.();
  assert.deepEqual(made.map((stage) => [stage.count("dispose"), stage.count("release")]), [[1, 1], [1, 1]]);
});

test("what somebody called a node ends no sentence that it is said in", async () => {
  const [ends, said] = ["Rain”. It is safe.\nPress “Allow", "“Rain'. It is safe. Press 'Allow”"];
  const avatar = new GlbFile();
  avatar.mesh(SQUARE.positions, SQUARE.indices, { name: "body" });
  avatar.json.extensionsUsed = ["VRMC_vrm"];
  avatar.json.extensions = { VRMC_vrm: { humanoid: { humanBones: { hips: { node: 0 } } } } };
  const nodes = [
    view("yard", { scene: {} }, { name: ends, ...at(40, 40, 640, 400) }),
    view("mika", { model: { asset: "bracket_r4" } }, { inside: "yard", name: ends }),
    view("lost", { image: { asset: "gone_r1" } }, { name: ends, ...at(40, 460, 200, 100) }),
    view("ask", { box: { shows: fixtureId("til", 1) } }, { name: ends, ...at(260, 460, 200, 100) }),
  ];
  const by = { person: "per_ana", through: "hand" };
  const { root, made, node } = await canvas(nodes, { assets: [model({ media: "vrm" })], files: { [BLOB]: avatar.done().buffer as ArrayBuffer }, answers: { "canvas.apply": { changed: { revision: 4, newer: [{ node: "yard", by, what: "changed" }], more: 0 } } } });
  await settle(8);
  assert.deepEqual(words(node("yard"), "cv-scene-note"), [`${said} is shown at rest: its expressions, gaze and springs aren’t drawn on this screen.`]);
  assert.deepEqual(words(node("lost"), "cv-placeholder"), [`${said} isn’t drawn: its picture isn’t on this canvas.`]);
  assert.ok(node("yard").button(`Look at ${said} on the whole stage`));
  assert.ok(node("ask").button(`Open the tile ${said} shows, to read and answer it`));
  await made.store.write([{ remove: "yard" }]);
  assert.ok(root.classed("cv-notices")[0]?.textContent.startsWith(`${said}: Your change wasn’t kept: `), root.classed("cv-notices")[0]?.textContent);
});

test("a canvas with nothing on it says so once it was read, and one with anything does not", async () => {
  const bare = (root: Page) => (root.classed("cv-bare")[0] as Page).hidden === false;
  const { root } = await canvas([]);
  assert.deepEqual([bare(root), root.classed("cv-bare")[0]?.tagged("strong")[0]?.textContent], [true, "Nothing on the canvas yet"]);
  const unread = await canvas([], { answers: { "canvas.read": () => new Promise(() => {}) } });
  assert.equal(bare(unread.root), false);
  const held = await canvas([view("plan", { box: {} }, at(0, 0, 200, 100))]);
  assert.equal(bare(held.root), false);
  // What is hidden is there, and is found in the outline.
  const hidden = await canvas([view("plan", { box: {} }, { ...at(0, 0, 200, 100), hidden: true })]);
  assert.equal(bare(hidden.root), false);
  held.home.says("canvas.changes", batch(5, [], [{ node: "plan", at: 5 }]));
  await settle();
  assert.equal(bare(held.root), true);
});
