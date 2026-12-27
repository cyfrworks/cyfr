// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A canvas on a screen: each structured node as elements at the rectangle
// its home gave it, who drew it and who sees it beside it, a press that
// never looks dead and starts nobody's Aqua by itself, an outline that
// reaches everything, a column in a hand, and 3D that is loaded only when a
// scene comes into view.

import assert from "node:assert/strict";
import { test } from "node:test";

import { type CanvasView, canvasView } from "../src/canvas/board.ts";
import { LOSSES, RESTORE_MS, type Region, type Seen, type Staging } from "../src/canvas/viewport3d.ts";
import type { Asset, NodeView, Pointing } from "../src/canvas/types.ts";
import { BLOB, FakeHome, GlbFile, SQUARE, THREAD, batch, clock, model, page as paged, settle, view } from "./canvas.ts";
import { Page, page } from "./page.ts";

const NAMES: Record<string, string> = { per_me: "You", per_ana: "Ana", per_ben: "Ben" };
const at = (x: number, y: number, w: number, h: number) => ({ rect: { x, y, w, h } });

/** What draws, as far as a test needs it: it keeps what it was asked. */
class FakeStage implements Staging {
  readonly did: [string, ...unknown[]][] = [];
  seen: Seen = { bookmarks: [], around: { target: { x: 0, y: 0, z: 0 }, distance: 3, azimuth: 0, polar: 1, field: 45 }, moves: false, labels: [] };
  resize(width: number, height: number, ratio: number): void {
    this.did.push(["resize", width, height, ratio]);
  }
  async model(): Promise<never> {
    this.did.push(["model"]);
    return { instance: () => ({}), missing: [], dispose: () => void this.did.push(["model let go"]) } as never;
  }
  async picture(): Promise<{ dispose(): void }> {
    return { dispose() {} };
  }
  set(scene: string, input: { nodes: readonly NodeView[]; skipped: ReadonlySet<string> }): Seen {
    this.did.push(["set", scene, input.nodes.map(({ node }) => node), [...input.skipped]]);
    return this.seen;
  }
  drop(scene: string): void {
    this.did.push(["drop", scene]);
  }
  frame(shown: readonly Region[]): Map<string, never[]> {
    this.did.push(["frame", shown.map(({ scene, rect }) => [scene, rect.w, rect.h])]);
    return new Map();
  }
  cast(): undefined {
    return undefined;
  }
  dispose(): void {
    this.did.push(["dispose"]);
  }
  count(what: string): number {
    return this.did.filter(([name]) => name === what).length;
  }
}

interface Opened {
  home: FakeHome;
  made: CanvasView;
  root: Page;
  stage: Page;
  asked: Pointing[];
  pointed: (Pointing | undefined)[];
  time: ReturnType<typeof clock>;
  drawing: FakeStage;
  loads: () => number;
  /** Runs what waits for the next repaint. */
  frame(): void;
  node(id: string): Page;
}

async function canvas(nodes: NodeView[], more: { shared?: boolean; posture?: "desk" | "hand"; answers?: Record<string, unknown>; assets?: Asset[]; files?: Record<string, ArrayBuffer> } = {}): Promise<Opened> {
  page();
  const home = new FakeHome({ "canvas.read": paged(4, nodes, { assets: more.assets ?? [] }), "canvas.tell": { told: {} }, ...more.answers });
  for (const [blob, bytes] of Object.entries(more.files ?? {})) home.files.set(blob, { media: "glb", size: bytes.byteLength, bytes });
  const frames: ((ms: number) => void)[] = [];
  const [asked, pointed]: [Pointing[], (Pointing | undefined)[]] = [[], []];
  const time = clock();
  const drawing = new FakeStage();
  let loads = 0;
  const made = canvasView({
    port: home,
    thread: THREAD,
    shared: more.shared ?? true,
    name: (person) => NAMES[person] ?? person,
    asks: { open() {}, copy() {} },
    posture: () => more.posture ?? "desk",
    askAqua: (pointing) => void asked.push(pointing),
    pointed: (pointing) => void pointed.push(pointing),
    clock: time.as,
    load: async () => (loads++, drawing),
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
    if (!found) throw new Error(`${id} is not mounted`);
    return found;
  };
  return { home, made, root, stage, asked, pointed, time, drawing, loads: () => loads, frame: () => frames.splice(0).forEach((run, nth) => run(16 * (nth + 1))), node };
}
const words = (element: Page, name: string) => element.classed(name).map((part) => part.textContent);

test("each structured node is real elements at the rectangle its home resolved, and a painted one is reached through the outline", async () => {
  const nodes = [
    view("plan", { card: { title: "Plan", text: "Three steps", tone: "good" } }, at(40, 40, 320, 200)),
    view("step", { markdown: { text: "**First**, measure." } }, { inside: "plan", ...at(16, 80, 280, 60) }),
    view("costs", { table: { columns: [{ key: "item", title: "Item" }, { key: "eur", title: "EUR", is: "figure", decimals: 2 }], rows: [{ key: "r1", cells: { item: "Wood", eur: 1250 } }, { key: "r2", cells: { item: "Glue", eur: 399 } }], sort_by: "eur" } }, at(400, 40, 480, 320)),
    view("ring", { shape: { form: "ellipse", text: "Here" } }, at(40, 300, 160, 96)),
  ];
  const { node, root, made, loads } = await canvas(nodes);
  const card = node("plan");
  assert.deepEqual([card.style.left, card.style.top, card.style.width, card.style.height], ["40px", "40px", "320px", "200px"]);
  assert.deepEqual([card.tagged("h3")[0]?.textContent, card.classList.contains("cv-good"), card.getAttribute("aria-label")], ["Plan", true, "Plan, Card"]);
  // What a card holds is placed in the card's own space.
  const step = node("step");
  assert.deepEqual([step.parentElement?.parentElement, step.style.left, step.style.top, step.tagged("strong")[0]?.textContent], [card, "16px", "80px", "First"]);
  // A table reads its figures as the home wrote them, in the order the document sorts by.
  assert.deepEqual(node("costs").tagged("td").map((cell) => cell.textContent), ["Glue", "3.99", "Wood", "12.50"]);
  // A shape is painted, not an element: it is reached through the outline.
  assert.equal(root.all.some((element) => element.getAttribute("data-node") === "ring"), false);
  assert.deepEqual(root.tagged("li").map((row) => row.textContent), ["Table, Table", "Plan, Card", "Text, Text", "Here, Shape"]);
  // Nothing of the third layer is loaded for a canvas without a scene.
  assert.deepEqual([made.viewports.loaded, loads()], [false, 0]);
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
  const pressed = { person: "per_ben", revision: 3, at: 1_800_000_000_000, did: { pressed: {} } };
  const go = view("go", { button: { label: "Approve the plan" } }, { ...at(40, 40, 200, 40), face: "face-1", acted: pressed });
  const { home, node, asked } = await canvas([go], { answers: { "canvas.act": { acted: { revision: 5, told: false } }, "canvas.read": ({ of }: { of?: { acts?: string } }) => (of?.acts ? { acts: { revision: 5, acts: [pressed, { ...pressed, person: "per_ana" }] } } : paged(4, [go])) } });
  const strip = node("go").classed("cv-strip")[0] as Page;
  // Who pressed last, and when: the full list is one press away.
  assert.match(words(strip, "cv-acted")[0] ?? "", /^Ben pressed this · /);
  node("go").button("Approve the plan").click();
  await settle();
  assert.deepEqual(home.asked("canvas.act"), [{ thread: THREAD, node: "go", seen: "face-1", did: { pressed: {} } }]);
  assert.deepEqual(words(node("go"), "cv-status"), ["Noted here for everyone. Nobody’s Aqua was started."]);

  // Asking one's own Aqua opens the composer with the control as what is pointed at. Nothing is sent by it.
  const before = home.calls.length;
  strip.button("Ask my Aqua").click();
  assert.deepEqual([asked, home.calls.length], [[{ revision: 4, nodes: ["go"] }], before]);
  strip.button("Everyone who used Approve the plan").click();
  await settle();
  assert.deepEqual(home.asked("canvas.read").at(-1), { thread: THREAD, of: { acts: "go" } });
});

test("in a person's own thread a press tells their Aqua, and the offer to ask it is not shown", async () => {
  const go = view("go", { button: { label: "Go" } }, { ...at(40, 40, 200, 40), face: "face-1" });
  const quiet = view("dim", { slider: { label: "Dim", value: 40, least: 0, most: 100, step: 5, unit: "%" } }, { ...at(40, 120, 320, 64), face: "face-s" });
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
  assert.deepEqual([home.asked("canvas.act")[1], words(node("dim"), "cv-status")], [{ thread: THREAD, node: "dim", seen: "face-s", did: { moved: 65 } }, ["Kept."]]);
});

test("a control that changed since it was drawn is not pressed for its person: it says so, and nothing is said to the home", async () => {
  const go = view("go", { button: { label: "Delete nothing" } }, { ...at(40, 40, 200, 40), face: "face-1" });
  const { home, node } = await canvas([go], { answers: { "canvas.act": { changed: { revision: 9 } }, "canvas.read": ({ of }: { of?: object }) => paged(of ? 9 : 4, [of ? { ...go, face: "face-2", changed: 9, is: { button: { label: "Delete everything" } } } : go]) } });
  node("go").button("Delete nothing").click();
  await settle();
  // The home had another face for it: the act published nothing, and the control is drawn as it is now.
  assert.deepEqual([home.asked("canvas.act").length, node("go").tagged("button").map((made) => made.textContent).includes("Delete everything")], [1, true]);
});

const FORM = { title: "Lunch", fields: [{ key: "dish", label: "Dish", is: "words" as const, needed: true }, { key: "veg", label: "Vegetarian", is: "yes_or_no" as const }, { key: "day", label: "Day", is: "one" as const, choices: [{ key: "mon", label: "Monday" }, { key: "tue", label: "Tuesday" }] }], send: "Order" };
const lunch = (face: string, form = FORM, changed = 1) => view("lunch", { form }, { ...at(40, 40, 360, 400), face, changed });

test("what a person types into a form stays on their screen until they send it, and says who will see it", async () => {
  const { home, node } = await canvas([lunch("face-1")], { answers: { "canvas.act": { acted: { revision: 5, told: false } } } });
  const form = node("lunch");
  assert.deepEqual(words(form, "cv-seen"), ["Sent as you · seen by everyone here · not for secrets"]);
  // No field hides what is typed into it.
  assert.deepEqual(form.tagged("input").map((input) => input.getAttribute("type")), ["text", "checkbox", "radio", "radio"]);
  const before = home.calls.length;
  const [dish, veg, monday] = form.tagged("input") as [Page, Page, Page];
  dish.value = "Soup";
  dish.dispatch("input");
  veg.checked = true;
  veg.dispatch("change");
  monday.checked = true;
  monday.dispatch("change");
  assert.equal(home.calls.length, before);
  form.button("Order").click();
  await settle();
  assert.deepEqual(home.asked("canvas.act"), [{ thread: THREAD, node: "lunch", seen: "face-1", did: { sent: [{ key: "dish", value: { words: "Soup" } }, { key: "veg", value: { yes: true } }, { key: "day", value: { picked: ["mon"] } }] } }]);
});

test("a form that changes under a draft keeps what was typed, says that it changed, and lists what will not be sent", async () => {
  const { home, node } = await canvas([lunch("face-1")], { answers: { "canvas.act": { acted: { revision: 9, told: false } } } });
  const dish = node("lunch").tagged("input")[0] as Page;
  dish.value = "Soup";
  dish.dispatch("input");
  const veg = node("lunch").tagged("input")[1] as Page;
  veg.checked = true;
  veg.dispatch("change");
  home.says("canvas.changes", batch(6, [lunch("face-2", { ...FORM, fields: [{ key: "dish", label: "Main dish", is: "words", needed: true }] }, 6)]));
  await settle();
  const form = node("lunch");
  assert.deepEqual([form.tagged("input").map((input) => input.value), form.tagged("input")[0] === dish], [["Soup"], false]);
  const earlier = form.classed("cv-earlier")[0] as Page;
  assert.match(earlier.textContent, /This form changed while you were filling it in/);
  assert.deepEqual(earlier.tagged("li").map((line) => line.textContent), ["Vegetarian: Yes"]);
  // Sending takes a fresh press, on the form as it is now.
  form.button("Order").click();
  await settle();
  assert.deepEqual(home.asked("canvas.act"), [{ thread: THREAD, node: "lunch", seen: "face-2", did: { sent: [{ key: "dish", value: { words: "Soup" } }] } }]);
});

test("a form is not drawn anew under an input method that is composing", async () => {
  const { home, node } = await canvas([lunch("face-1")]);
  const form = node("lunch");
  const dish = form.tagged("input")[0] as Page;
  form.dispatch("compositionstart");
  home.says("canvas.changes", batch(6, [lunch("face-2", { ...FORM, title: "Lunch on Friday" }, 6)]));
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
  const asset = model({}, { surfaces: true });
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

test("in a hand a canvas opens as one column of its nodes in outline order, with the board one tap away", async () => {
  const nodes = [view("plan", { card: { title: "Plan" } }, { order: 1, ...at(400, 40, 320, 200) }), view("step", { note: { text: "First" } }, { inside: "plan", ...at(16, 60, 200, 100) }), view("ring", { shape: { form: "ellipse", text: "Here" } }, { order: 2, ...at(40, 300, 160, 96) })];
  const { root, stage, node } = await canvas(nodes, { posture: "hand" });
  const stack = root.classed("cv-stack")[0] as Page;
  assert.deepEqual([stage.hidden, stack.hidden, stack.children.map((child) => (child as Page).getAttribute("data-node"))], [true, false, ["plan", "ring"]]);
  // A node flows with the column: no rectangle is put on it, and what a card holds follows inside it.
  assert.deepEqual([node("plan").style.left, node("plan").classList.contains("cv-flowing"), node("step").parentElement?.parentElement === node("plan")], ["", true, true]);
  // What is only painted on the board has a line of its own here, so nothing vanishes.
  assert.match(node("ring").textContent, /Here: shape, on the board\./);
  root.button("Board").click();
  assert.deepEqual([stage.hidden, stack.hidden, node("plan").style.left, root.all.some((element) => element.getAttribute("data-node") === "ring")], [false, true, "400px", false]);
});

test("a hand moves a painted node: it shows at once, others see it held, and letting go writes it against the revision on the screen", async () => {
  const { home, made, stage, time } = await canvas([view("ring", { shape: { form: "ellipse" } }, at(100, 100, 160, 96))], { answers: { "canvas.apply": { applied: { revision: 5, replaced: [], more: 0 } } } });
  home.says("canvas.presence", { you: "scr_me", here: [], left: [], done: true });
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
  const { home, drawing, node } = await canvas(yard(), { assets: [model({}, { triangles: 600_000 })], files: { [BLOB]: plate() } });
  await settle(8);
  assert.deepEqual([home.asked("asset"), drawing.did.find(([what]) => what === "set")], [[], ["set", "yard", ["bracket"], ["bracket"]]]);
  assert.equal(words(node("yard"), "cv-scene-note")[0], "Bracket is not drawn: It has 600,000 triangles, and this screen draws 500,000.");
});

test("a model that fits is read from its bytes, held to its own header, and counted in the ledger until its scene leaves the view", async () => {
  const opened = await canvas([], { assets: [model()] });
  opened.home.files.set(BLOB, { media: "glb", size: 100, bytes: plate() });
  opened.home.says("canvas.changes", batch(5, yard().map((node) => ({ ...node, changed: 5 })), [], [model()]));
  await settle(8);
  const { home, drawing, made, frame, node } = opened;
  assert.deepEqual([home.asked("asset"), drawing.count("model"), drawing.did.findLast(([what]) => what === "set")], [[{ blob: BLOB }], 1, ["set", "yard", ["bracket"], []]]);
  assert.equal(made.viewports.ledger.total, 4 * 12 + 6 * 2);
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
  assert.match(words(node("yard"), "cv-scene-note")[0] ?? "", /^Other is not drawn: It is not a glTF file\.$/);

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
  alone.button("Back to the board").click();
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

test("when the home goes out of reach every other screen is cleared at once, and what is shown is read-only", async () => {
  const { home, made, root } = await canvas([view("a", { note: { text: "a" } }, at(40, 40, 200, 200))]);
  home.says("canvas.presence", { you: "scr_me", here: [{ screen: "scr_ana", person: "per_ana", now: { picked: ["a"] } }], left: [], done: true });
  assert.equal(made.presence.others.length, 1);
  made.reach(false);
  assert.deepEqual([made.presence.others.length, made.store.away, words(root, "cv-standing")], [0, true, ["Out of reach. What you see is as it was."]]);
  made.store.write([{ remove: "a" }]);
  await settle();
  assert.deepEqual([home.asked("canvas.apply"), root.classed("cv-notices")[0]?.textContent], [[], "Your CYFR cannot be reached. Nothing was changed."]);
});
