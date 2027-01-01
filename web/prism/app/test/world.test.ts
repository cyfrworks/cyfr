// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A thread's canvas as a world: what stands in it and where, what a hand
// and a keyboard do there, the one real control in its panel, and that
// everything it holds is let go of.

import assert from "node:assert/strict";
import { test } from "node:test";
import { Frustum, InstancedMesh, type Material, Matrix4, Mesh, Points, Scene, Sprite, Texture, Vector3 } from "three";

import { BACK_ON_LINUX } from "../../test/pressed.ts";
import { Appearance } from "../src/appearance.ts";
import { type CanvasOptions, type CanvasView, canvasView } from "../src/canvas/board.ts";
import { Palette } from "../src/canvas/colours.ts";
import { undrawn } from "../src/canvas/controls.ts";
import { LIGHTS, type Landmark, STANDING, type Spoken, type Standing, type Survey, laid, people, plain, surveyed } from "../src/canvas/landmarks.ts";
import { CanvasStore } from "../src/canvas/store.ts";
import type { Here, Kinds, NodeView, Pointing } from "../src/canvas/types.ts";
import { LOSSES, type Look, RESTORE_MS, TOO_SLOW } from "../src/canvas/viewport3d.ts";
import type { World, WorldId } from "../src/canvas/world.ts";
import { citadel } from "../src/canvas/citadel3d.ts";
import { voxel } from "../src/canvas/voxel3d.ts";
import { Realm } from "../src/canvas/world3d.ts";
import { Tiles } from "../src/tiles.ts";
import { FakeHome, THREAD, batch, clock, later, page as paged, png, settle, view } from "./canvas.ts";
import { FakeKernel } from "./home.ts";
import { Page, comesToFront, page } from "./page.ts";

const FACE = `sha256:${"ab".repeat(32)}`;
const at = (x: number, y: number, w = 200, h = 100) => ({ rect: { x, y, w, h }, face: FACE });
const NODES: NodeView[] = [
  view("plan", { box: { title: "Plan", text: "Three **steps**" } }, at(0, 0)),
  view("step", { button: { label: "Begin" } }, { inside: "plan", ...at(10, 40, 80, 40) }),
  view("note", { note: { text: "Pack light", fill: "yellow" } }, at(400, 0)),
  view("text", { markdown: { text: "## Route\nBy the [river](https://river.example)" } }, at(800, 0)),
  view("costs", { table: { columns: [{ key: "i", label: "Item" }, { key: "e", label: "Euro" }], rows: [{ key: "a", cells: ["Rooms", "310"] }] } }, { name: "Costs", ...at(0, 300) }),
  view("rain", { chart: { title: "Rain", drawn_as: "bar", series: [{ key: "mm", values: [3, 5, 1] }] } }, at(400, 300)),
  view("go", { button: { label: "Book it" } }, at(800, 300)),
  view("budget", { slider: { label: "Budget", least: 0, most: 200, value: 50 } }, at(1200, 300)),
  view("warn", { toggle: { label: "Remind us", is_on: true } }, at(1200, 0)),
  view("who", { form: { title: "Who?", fields: [{ key: "n", label: "Name", asks: "words" }] } }, at(0, 600)),
  view("square", { scene: {} }, { name: "Square", ...at(400, 600) }),
  view("cube", { solid: { form: "cuboid" } }, { inside: "square" }),
  view("set", { group: { title: "Set" } }, at(800, 600, 400, 300)),
  view("held", { note: { text: "In a group" } }, { inside: "set", ...at(20, 20) }),
  view("ink", { stroke: { points: [0, 0, 5, 5] } }, at(0, 900)),
  view("plate", { shape: { form: "rectangle" } } as never, at(-50, -50, 900, 900)),
  view("ring", { shape: { form: "ellipse", text: "Here" } }, at(1200, 600)),
  view("gone", { note: { text: "Hidden" } }, { hidden: true, ...at(5000, 0) }),
  view("line", { connector: { from: { node: "step" }, to: { node: "note" } } }),
  view("loop", { connector: { from: { node: "plan" }, to: { node: "step" } } }),
];
const says = (count: number): Spoken[] => Array.from({ length: count }, (_, nth) => ({ id: String(nth + 1), who: nth % 2 === 0 ? "You" : "Your Aqua", says: `Message **${nth + 1}**`, ...(nth % 2 === 0 ? {} : { isMarkdown: true }), at: 1_800_000_000_000 }));

async function stored(nodes: NodeView[]): Promise<CanvasStore> {
  const store = new CanvasStore(new FakeHome({ "canvas.read": paged(4, nodes) }), THREAD);
  store.open();
  await settle();
  return store;
}

// ── what stands there ──────────────────────────────────────────

test("each item of a canvas is a landmark of its own form, a box or a scene one with what it holds, and the newest messages light the way in", async () => {
  const survey = surveyed(await stored(NODES), says(12));
  const forms = Object.fromEntries(survey.landmarks.filter(({ node }) => node).map(({ id, form }) => [id, form]));
  assert.deepEqual(forms, { budget: "bench", costs: "frame", go: "bench", note: "sign", plan: "house", rain: "frame", ring: "sign", held: "sign", square: "crystal", text: "house", warn: "bench", who: "bench" });
  const of = (id: string) => survey.landmarks.find((one) => one.id === id) as Landmark;
  assert.deepEqual(["plan", "text", "costs", "note", "square"].map((id) => of(id).title), ["Plan", "Route", "Costs", "Pack light", "Square"]);
  assert.deepEqual([of("plan").words, of("text").words], ["Three steps", "Route By the river"]);
  // What a control shows is how it is set, and what a frame holds is its own figures and rows.
  assert.deepEqual([of("budget").dial, of("warn").dial, of("go").dial], [{ level: 0.25 }, { on: true }, { press: true }]);
  assert.deepEqual([of("costs").rows, of("rain").series], [[["Item", "Euro"], ["Rooms", "310"]], { values: [3, 5, 1], as: "bar" }]);
  // What is joined to something inside a box is joined to the box, and a box to nothing within it.
  assert.deepEqual(survey.links, [{ from: "plan", to: "note" }]);
  const lights = survey.landmarks.filter(({ message }) => message);
  assert.deepEqual([lights.length, lights[0]?.words, lights.at(-1)?.words, lights.at(-1)?.title], [LIGHTS, "Message **5**", "Message 12", "Your Aqua"], "what a person wrote is their own words, marks and all");
});

test("a chart that is not drawn says why and lists its figures, in each world by the very rule and words of the board", async () => {
  const pie = (...values: (number | undefined)[]): Kinds["chart"] => ({ drawn_as: "pie", unit: "EUR", series: values.map((value, nth) => ({ key: `p${nth}`, label: ["Paid", "Refund"][nth] as string, values: value === undefined ? [] : [value] })) });
  const NO_PIE = "These figures cannot be drawn as a pie.";
  const cases: [chart: Kinds["chart"], rows: string[][] | undefined, slices: number][] = [
    [pie(8, -3), [[NO_PIE], ["Paid", "8 EUR"], ["Refund", "-3 EUR"]], 0],
    [pie(0, 0), [[NO_PIE], ["Paid", "0 EUR"], ["Refund", "0 EUR"]], 0],
    [{ drawn_as: "bar", series: [{ key: "a", values: [] }] }, [["This chart has no figures yet."]], 0],
    [pie(8, 3), undefined, 2],
    // The first part has no figure: the others are drawn all the same.
    [pie(undefined, 3), undefined, 2],
  ];
  for (const [chart, rows, slices] of cases) {
    const of = surveyed(await stored([view("one", { chart }, at(0, 0))]), []).landmarks.find(({ id }) => id === "one") as Landmark;
    assert.deepEqual([of.rows, of.series === undefined], [rows, rows !== undefined]);
    assert.equal(undrawn(chart)?.says, rows?.[0]?.[0], "as the board says it");
    for (const world of [voxel, citadel]) {
      page();
      const create = document.createElement.bind(document);
      const [words, arcs]: [string[], unknown[]] = [[], []];
      const ink = new Proxy({}, { get: (_, call) => (call === "measureText" ? (text: string) => ({ width: text.length * 8 }) : call === "fillText" ? (text: string) => void words.push(text) : call === "arc" ? (...to: unknown[]) => void arcs.push(to) : call === "getImageData" || call === "createImageData" ? (_x: number, _y: number, w = 1, h = 1) => ({ data: new Uint8ClampedArray(w * h * 4) }) : () => ({ addColorStop() {} })), set: () => true });
      document.createElement = ((tag: string) => Object.assign(create(tag), tag === "canvas" ? { getContext: () => ink } : {})) as never;
      const made = world(new Scene());
      // What the world is made with is painted too: only what is painted for this one counts.
      [words.length, arcs.length] = [0, 0];
      made.raise(of, new Palette(false));
      const said = new Set(words);
      for (const cell of (rows ?? []).flat()) assert.ok(said.has(cell), `${world.name}: ${cell} among ${[...said]}`);
      // Each frame has two faces, and one arc for a slice on each.
      assert.equal(arcs.length, slices * 2, world.name);
    }
  }
});

test("a canvas with more than a world has room for says how many are left out", async () => {
  const nodes = Array.from({ length: STANDING + 5 }, (_, nth) => view(`n${nth}`, { note: { text: String(nth) } }, at((nth % 10) * 300, Math.floor(nth / 10) * 300)));
  const survey = surveyed(await stored(nodes), []);
  assert.deepEqual([survey.landmarks.length, survey.more], [STANDING, 5]);
});

test("the same items stand in the same places whatever order they are told in, none in another, and in the order they have on the board", async () => {
  const { landmarks } = surveyed(await stored(NODES), says(3));
  const plan = laid(landmarks);
  const lights = landmarks.filter(({ message }) => message);
  assert.deepEqual([...laid([...landmarks.filter(({ node }) => node).reverse(), ...lights]).places].sort(), [...plan.places].sort());
  const places = [...plan.places.values()];
  for (const [nth, one] of places.entries()) for (const other of places.slice(nth + 1)) assert.ok(Math.hypot(one.x - other.x, one.z - other.z) > one.radius + other.radius, "each has its own ground");
  for (const { x, z } of places) assert.ok(Number.isInteger(x) && Number.isInteger(z));
  const place = (id: string) => plan.places.get(id) as { x: number; z: number };
  assert.ok(place("plan").x < place("note").x && place("note").x < place("text").x && place("plan").z < place("who").z);
  // The newest message is nearest to the items, and all of them are before the items.
  const front = Math.max(...landmarks.filter(({ node }) => node).map(({ id }) => place(id).z));
  assert.ok(place("#3").z > front && place("#1").z > place("#3").z);
  assert.ok(places.every(({ x, z }) => Math.abs(x) <= plan.half.x + 1 && Math.abs(z) <= plan.half.z + 1));
});

test("items in one place, a board as wide as it goes, and a board with nothing on it are each still a place", () => {
  const item = (id: string, x: number, y: number): Landmark => ({ id, node: id, form: "house", title: id, kind: "Box", words: "", at: { x, y } });
  const pile = [...laid(Array.from({ length: 30 }, (_, nth) => item(`n${nth}`, 0, 0))).places.values()];
  assert.equal(new Set(pile.map(({ x, z }) => `${x} ${z}`)).size, 30);
  const wide = laid([item("a", -1_000_000, 0), item("b", 1_000_000, 900_000), item("c", 0, 0)]);
  assert.ok(wide.half.x < 60 && wide.half.z < 60);
  assert.deepEqual([laid([]).places.size, laid([]).half], [0, { x: 8, z: 8 }]);
});

test("each person stands by what they point at, picked or see, beside whoever is there already", async () => {
  const store = await stored(NODES);
  const survey = surveyed(store, []);
  const plan = laid(survey.landmarks);
  const here = (screen: number, now: Here["now"]): Here => ({ screen, person: `per_${screen}`, now });
  const others = [here(1, { cursor: { board: { x: 420, y: 20 } } }), here(2, { picked: ["step"] }), here(3, { picked: ["note"] }), here(4, { view: { board: { center: { x: 1300, y: 640 }, zoom: 1000 } } }), here(5, {}), here(6, { picked: ["no such node"] })];
  const standing = people(others, store, survey, plan, (person) => person.toUpperCase(), (nth) => `#00000${nth}`);
  const near = (nth: number, id: string) => {
    const [one, place] = [standing[nth] as Standing, plan.places.get(id) as { x: number; z: number; radius: number }];
    return Math.hypot(one.x - place.x, one.z - place.z) < place.radius + 3.5 && one.z > place.z && one.to.x === place.x;
  };
  assert.deepEqual([near(0, "note"), near(1, "plan"), near(2, "note"), near(3, "ring")], [true, true, true, true]);
  assert.notDeepEqual([standing[0]?.x, standing[0]?.z], [standing[2]?.x, standing[2]?.z]);
  assert.deepEqual([standing[4]?.z, standing[5]?.z, standing[0]?.name, standing[0]?.colour], [plan.gate - 1, plan.gate - 1, "PER_1", "#000000"]);
});

test("Markdown is read as its words alone", () => {
  assert.equal(plain("# A title\n\n> **Bold** and _soft_\n- one\n2. two\n```js\nconst a = 1;\n```\n![a tree](https://x.example/t.png)"), "A title Bold and soft one two const a = 1; a tree");
});

// ── the stage ──────────────────────────────────────────────────

class FakeWorld implements World {
  readonly did: unknown[][] = [];
  survey: Survey = { landmarks: [], links: [], more: 0 };
  standing: readonly Standing[] = [];
  picks: string | undefined;
  looks: Look[] = [];
  disposed = 0;
  readonly id: WorldId;
  readonly canvas: Page;
  constructor(canvas: HTMLCanvasElement, id: WorldId) {
    [this.canvas, this.id] = [canvas as unknown as Page, id];
  }
  resize(...size: number[]): void {
    this.did.push(["resize", ...size]);
  }
  set(survey: Survey): void {
    this.did.push(["set"]);
    this.survey = survey;
  }
  people(standing: readonly Standing[]): void {
    this.standing = standing;
  }
  mark(hovered: string | undefined, chosen: string | undefined): void {
    this.did.push(["mark", hovered, chosen]);
  }
  around(): Look {
    return { target: { x: 0, y: 2, z: 0 }, distance: 50, azimuth: 0.4, polar: 1, field: 42 };
  }
  near(id: string): Look | undefined {
    this.did.push(["near", id]);
    return { target: { x: 5, y: 2, z: 5 }, distance: 14, azimuth: 0.4, polar: 1.1, field: 42 };
  }
  frame(look: Look): void {
    this.looks.push(look);
  }
  at(): { x: number; y: number } {
    return { x: 100, y: 80 };
  }
  pick(): string | undefined {
    return this.picks;
  }
  dispose(): void {
    this.disposed++;
  }
}

async function walked(nodes: NodeView[] = NODES, more: { lens?: "studio" | WorldId; shared?: boolean; posture?: "desk" | "hand"; answers?: Record<string, unknown>; load?: CanvasOptions["loadWorld"]; messages?: Spoken[]; bitmap?: CanvasOptions["bitmap"]; elsewhere?: () => void } = {}) {
  page();
  const home = new FakeHome({ "canvas.read": paged(4, nodes), "canvas.tell": { told: {} }, "canvas.act": { acted: { revision: 5, told: true } }, ...more.answers });
  const appearance = new Appearance(new FakeKernel().as);
  if (more.lens) appearance.setLens(more.lens);
  const frames: ((ms: number) => void)[] = [];
  const time = clock();
  const [pointed, asked, showed]: [(Pointing | undefined)[], Pointing[], string[]] = [[], [], []];
  const worlds: FakeWorld[] = [];
  const messages = more.messages ?? says(2);
  const made: CanvasView = canvasView({
    port: home,
    tiles: new Tiles(home, THREAD),
    thread: THREAD,
    shared: more.shared ?? true,
    name: (person) => (person === "per_ana" ? "Ana" : person),
    asks: { open() {}, copy() {} },
    elsewhere: () => more.elsewhere,
    posture: () => more.posture ?? "desk",
    ...(more.bitmap ? { bitmap: more.bitmap } : {}),
    appearance,
    messages: () => messages,
    showMessage: (id) => void showed.push(id),
    askAqua: (pointing) => void asked.push(pointing),
    pointed: (pointing) => void pointed.push(pointing),
    clock: time.as,
    nextFrame: (run) => void frames.push(run),
    loadWorld: more.load ?? (async (canvas, id) => {
      const world = new FakeWorld(canvas, id);
      worlds.push(world);
      return world;
    }),
  });
  const root = made.element as unknown as Page;
  const part = (name: string) => root.classed(name)[0] as Page;
  for (const name of ["cv-stage", "cv-body", "cv-world-ground"]) part(name).rect = { x: 0, y: 0, width: 1000, height: 600 };
  await settle();
  made.resize();
  let ms = 0;
  /** Draws until nothing is left to ease: `count` frames of the screen, `each` ms after the one before. */
  const frame = (count = 1, each = 33) => {
    for (let nth = 0; nth < count; nth++) {
      ms += each;
      frames.splice(0).forEach((run) => run(ms));
    }
  };
  frame(2);
  const ground = part("cv-world-ground");
  const key = (name: string, extra: object = {}) => {
    let isPrevented = false;
    ground.dispatch("keydown", { key: name, preventDefault: () => void (isPrevented = true), ...extra });
    return isPrevented;
  };
  const press = (id: string | undefined) => {
    (worlds.at(-1) as FakeWorld).picks = id;
    ground.dispatch("pointerdown", { pointerId: 1, clientX: 10, clientY: 10, button: 0 });
    ground.dispatch("pointerup", { pointerId: 1, clientX: 10, clientY: 10, button: 0 });
  };
  return { made, home, appearance, root, part, worlds, frame, key, press, pointed, asked, showed, time, messages, ground, panel: part("cv-world-panel") };
}

test("a view is chosen in the canvas's own bar, takes the place of the board, and lets go of all it had when another is", async () => {
  const { root, part, appearance, worlds, frame } = await walked();
  assert.deepEqual([part("cv-world").hidden, part("cv-stage").hidden, worlds.length], [true, false, 0], "nothing is loaded for the board");
  const picker = part("cv-lens");
  const pressed = () => picker.tagged("button").filter((made) => made.getAttribute("aria-pressed") === "true").map(({ textContent }) => textContent);
  assert.deepEqual([picker.tagged("button").map(({ textContent }) => textContent), pressed()], [["Studio", "Voxel", "Citadel"], ["Studio"]]);
  picker.button("Voxel").click();
  await settle();
  frame(2);
  assert.deepEqual([appearance.get().lens, pressed(), part("cv-world").hidden, part("cv-stage").hidden, worlds.map(({ id }) => id)], ["voxel", ["Voxel"], false, true, ["voxel"]]);
  assert.equal(root.all.some((element) => element.getAttribute("data-node") !== null), false, "no node is drawn twice");
  assert.equal((root.button("Fit") as Page).hidden, false);
  assert.equal(part("cv-follow").hidden, true);
  picker.button("Citadel").click();
  await settle();
  frame(2);
  assert.deepEqual([worlds.map(({ id }) => id), worlds.map(({ disposed }) => disposed)], [["voxel", "citadel"], [1, 0]]);
  assert.equal(worlds[0]?.canvas.parentElement, undefined, "its drawing surface is off the page");
  picker.button("Studio").click();
  frame(2);
  assert.deepEqual([worlds.map(({ disposed }) => disposed), part("cv-stage").hidden, part("cv-world").hidden], [[1, 1], false, true]);
  assert.ok(root.all.some((element) => element.getAttribute("data-node") === "plan"), "the board is drawn again");
  assert.doesNotMatch(picker.textContent, /switch|workspace|role|owner|member/i);
});

test("a world is what the document and the thread say now, and people move about in it as they look elsewhere", async () => {
  const { home, worlds, frame, made, messages, part } = await walked(NODES, { lens: "voxel" });
  const world = worlds[0] as FakeWorld;
  const ids = () => world.survey.landmarks.map(({ id }) => id);
  assert.ok(ids().includes("plan") && ids().includes("#2"));
  home.says("canvas.changes", batch(5, [view("new", { note: { text: "New here" } }, { made: 5, changed: 5, ...at(0, 1200) })], [{ node: "plan", at: 5 }]));
  frame(2);
  assert.deepEqual([ids().includes("new"), ids().includes("plan")], [true, false]);
  messages.push({ id: "3", who: "You", says: "And this" });
  made.spoke();
  frame(2);
  assert.ok(ids().includes("#3"));
  home.says("canvas.presence", { you: 1, done: true, here: [{ screen: 2, person: "per_ana", now: { picked: ["note"] } }], left: [] } as never);
  frame(2);
  assert.deepEqual(world.standing.map(({ name, screen }) => [name, screen]), [["Ana", 2]]);
  assert.equal(part("cv-world-note").textContent, "");
});

test("a press on a landmark opens a panel with the node itself: its control acts for its person as it does on the board", async () => {
  const { home, press, panel, frame, part, pointed, asked, ground, time } = await walked(NODES, { lens: "citadel" });
  home.says("canvas.presence", { you: 1, done: true, here: [], left: [] } as never);
  await settle();
  time.pass(100);
  press("go");
  frame(1);
  assert.deepEqual([panel.hidden, panel.getAttribute("role"), panel.getAttribute("aria-label"), document.activeElement], [false, "dialog", "Book it, Button", panel]);
  // Whoever is on the board sees this person at what they opened.
  await settle();
  assert.deepEqual(home.asked("canvas.tell").at(-1)?.now.cursor, { board: { x: 900, y: 350 } });
  panel.button("Book it").click();
  await settle();
  assert.deepEqual(home.asked("canvas.act"), [{ thread: THREAD, node: "go", seen: FACE, did: { pressed: {} } }]);
  assert.equal(panel.classed("cv-status")[0]?.textContent, "Noted here for everyone. Nobody’s Aqua was started.");

  const point = panel.button("Point in chat");
  assert.equal(point.getAttribute("aria-pressed"), "false");
  point.click();
  assert.deepEqual([pointed.at(-1), point.getAttribute("aria-pressed"), panel.classed("cv-world-pointed")[0]?.textContent], [{ revision: 4, nodes: ["go"] }, "true", "It goes with your next message."]);
  (panel.classed("cv-world-ask")[0] as Page).click();
  assert.deepEqual(asked.at(-1)?.nodes, ["go"]);

  panel.button("Close").click();
  assert.deepEqual([panel.hidden, part("cv-world-slot")?.children.length ?? 0, document.activeElement], [true, 0, ground]);
});

test("the panel is the node as it is now: a slider, a form's answers, and what a panel holds are all there, and it closes with its node", async () => {
  const { home, press, panel, frame } = await walked(NODES, { lens: "voxel", shared: false });
  press("budget");
  const range = panel.tagged("input")[0] as Page;
  range.value = "120";
  range.dispatch("change");
  await settle();
  assert.deepEqual(home.asked("canvas.act")[0]?.did, { moved: 120 });
  home.says("canvas.changes", batch(5, [view("budget", { slider: { label: "Budget", least: 0, most: 200, value: 120 } }, { changed: 5, ...at(1200, 300) })]));
  assert.match(panel.textContent, /120/);

  press("who");
  const field = panel.tagged("input")[0] as Page;
  field.value = "Ana";
  field.dispatch("input");
  panel.button("Send").click();
  await settle();
  assert.deepEqual(home.asked("canvas.act")[1]?.did, { sent: [{ key: "n", value: { words: "Ana" } }] });

  press("plan");
  frame(1);
  assert.match(panel.textContent, /Three \*\*steps\*\*/);
  panel.button("Begin").click();
  await settle();
  assert.equal(home.asked("canvas.act")[2]?.node, "step");
  assert.deepEqual(panel.classed("cv-world-ask"), [], "alone with one's Aqua, nobody else is asked");
  home.says("canvas.changes", batch(6, [], [{ node: "plan", at: 6 }, { node: "step", at: 6 }]));
  assert.equal(panel.hidden, true);
});

/** Everything `of` says, to an eye or to a screen reader: its words, and the names and titles in it. `but` is left out, with all that is in it. */
function wordsIn(of: Page, but?: Page): string[] {
  if (of === but) return [];
  return [...["title", "aria-label", "placeholder"].flatMap((name) => of.getAttribute(name) ?? []), ...of.children.flatMap((child) => (typeof child === "string" ? [child] : wordsIn(child, but)))];
}
const FORBIDDEN = /switch|workspace|role|owner|member/i;

test("nothing a world says speaks of roles, or of another place to be: its bar, its ground, its names, its panels, and what it says when it cannot be drawn", async () => {
  // A control may have a name that is marks alone, or none.
  const { press, panel, worlds, part, frame, ground, key } = await walked([...NODES, view("marks", { toggle: { label: "***", is_on: false } }, at(1600, 0)), view("bare", { toggle: { is_on: false } } as never, at(1600, 300))], { lens: "voxel" });
  const world = worlds[0] as FakeWorld;
  const holds = (words: string[], where: string) => {
    assert.ok(words.length > 0, where);
    for (const one of words) assert.doesNotMatch(one, FORBIDDEN, where);
  };
  holds(wordsIn(part("cv-bar")), "the bar");
  holds(wordsIn(ground), "the ground");
  for (const { id, title, kind, words } of world.survey.landmarks) {
    holds([title, kind, words], id);
    press(id);
    // The panel is the world's: its heading, what it says of the item, what can be done with it, and what became of that. In its slot is the board's own element, as the board has it.
    const slot = panel.classed("cv-world-slot")[0];
    panel.tagged("button").find(({ textContent }) => textContent === "Point in chat")?.click();
    holds(wordsIn(panel, slot), `the panel of ${id}`);
    panel.button("Close").click();
    world.picks = id;
    ground.dispatch("pointermove", { pointerId: 9, clientX: 40, clientY: 40 });
    frame(1);
    assert.equal(part("cv-world-label").hidden, false);
    holds(wordsIn(part("cv-world-label")), `the name of ${id}`);
  }
  // By keyboard each is said aloud as it is come to, there and back.
  key("Escape");
  const announcements: string[] = [];
  for (const way of ["ArrowRight", "ArrowLeft"]) for (let nth = 0; nth < world.survey.landmarks.length; nth++) {
    part("unseen").textContent = "";
    key(way);
    announcements.push(...wordsIn(part("unseen")));
  }
  assert.ok(announcements.length > 0);
  holds(announcements, "what is said aloud");
  assert.equal(announcements.length, 2 * world.survey.landmarks.length, "each of them, each way");
  for (const { title, kind } of world.survey.landmarks) assert.ok(announcements.includes(`${title}, ${kind}`), title);
  const named = Object.fromEntries(world.survey.landmarks.map(({ id, title, kind }) => [id, `${title}, ${kind}`]));
  assert.deepEqual([named.marks, named.bare, named.warn], ["Toggle, Toggle", "Toggle, Toggle", "Remind us, Toggle"]);
  const failed = await walked(NODES, { lens: "citadel", load: async () => Promise.reject(new Error("no WebGL2")) });
  await settle();
  holds(wordsIn(failed.part("cv-world")), "what is said of a world that is not there");
});

test("a message is read in its panel, and shown among the others from there; a scene is looked at on the board", async () => {
  const { press, panel, showed, appearance, part, root } = await walked(NODES, { lens: "citadel" });
  press("#2");
  assert.deepEqual([panel.tagged("h3")[0]?.textContent, panel.tagged("strong")[0]?.textContent], ["Your Aqua", "2"]);
  // What a person wrote is shown as they wrote it.
  press("#1");
  assert.deepEqual([panel.classed("cv-world-said")[0]?.textContent, panel.tagged("strong")], ["Message **1**", []]);
  press("#2");
  panel.button("Show in Messages").click();
  assert.deepEqual(showed, ["2"]);
  press("square");
  // The board's own way to a scene is the same way: it opens it there, and closes nothing.
  assert.equal((panel.classed("cv-inspect-on")[0] as Page).textContent, "Inspect");
  panel.button("Open in Studio").click();
  assert.deepEqual([appearance.get().lens, part("cv-world").hidden, part("cv-alone").hidden], ["studio", true, false]);
  assert.ok(root.button("Back to the board"));
  const again = await walked(NODES, { lens: "voxel" });
  again.press("square");
  const [inspect, open] = [again.panel.classed("cv-inspect-on")[0] as Page, again.panel.button("Open in Studio")];
  inspect.click();
  open.click();
  assert.deepEqual([again.appearance.get().lens, again.part("cv-alone").hidden], ["studio", false]);
});

test("an open panel says what its item says now, and leaves what is typed in it as it is", async () => {
  const { home, press, panel, frame, made, messages, part } = await walked(NODES, { lens: "voxel" });
  press("ring");
  assert.deepEqual([panel.getAttribute("aria-label"), panel.classed("cv-text")[0]?.textContent], ["Here, Shape", "Here"]);
  home.says("canvas.changes", batch(5, [view("ring", { shape: { form: "ellipse", text: "Updated" } }, { changed: 5, ...at(1200, 600) })]));
  assert.deepEqual([panel.getAttribute("aria-label"), panel.tagged("h3")[0]?.textContent, panel.classed("cv-text").map(({ textContent }) => textContent)], ["Updated, Shape", "Updated", ["Updated"]]);

  press("#2");
  messages[1] = { ...(messages[1] as Spoken), who: "Ana’s Aqua", says: "Now **this**" };
  made.spoke();
  assert.deepEqual([panel.tagged("h3")[0]?.textContent, panel.classed("cv-world-said")[0]?.textContent, panel.tagged("strong")[0]?.textContent, panel.getAttribute("aria-label")], ["Ana’s Aqua", "Now this", "this", "Ana’s Aqua, Message"]);
  messages.splice(1, 1);
  made.spoke();
  assert.equal(panel.hidden, true, "a message that is there no more is read no more");

  // A form is filled in by an input method while its canvas goes on changing.
  press("who");
  const [slot, field] = [part("cv-world-slot"), panel.tagged("input")[0] as Page];
  field.value = "あ";
  field.dispatch("input");
  const node = slot.children[0] as Page;
  node.dispatch("compositionstart");
  home.says("canvas.changes", batch(6, [view("who", { form: { title: "Who comes?", fields: [{ key: "n", label: "Name", asks: "words" }] } }, { changed: 6, ...at(0, 600) }), view("note", { note: { text: "Else" } }, { changed: 6, ...at(400, 0) })]));
  frame(1);
  assert.deepEqual([slot.children[0], panel.tagged("input")[0], field.value], [node, field, "あ"], "under the caret nothing is drawn anew");
  assert.equal(panel.getAttribute("aria-label"), "Who comes?, Form");
  // An Escape that gives up what is being composed is the input method's.
  for (const more of [{ isComposing: true }, { keyCode: 229 }]) panel.dispatch("keydown", { key: "Escape", ...more });
  assert.equal(panel.hidden, false);
  node.dispatch("compositionend");
  assert.deepEqual([panel.tagged("h3").some(({ textContent }) => textContent === "Who comes?"), panel.tagged("input")[0]?.value], [true, "あ"]);
  panel.dispatch("keydown", { key: "Escape" });
  assert.equal(panel.hidden, true);
});

test("what is left out of the next message, or went with the last, is no more said to go with it", async () => {
  const { press, panel, made } = await walked(NODES, { lens: "voxel" });
  press("go");
  const says = () => [panel.button("Point in chat").getAttribute("aria-pressed"), panel.classed("cv-world-pointed")[0]?.textContent];
  panel.button("Point in chat").click();
  assert.deepEqual(says(), ["true", "It goes with your next message."]);
  made.attached(false);
  assert.deepEqual(says(), ["false", ""]);
  // Closed and opened again it says the same, until it is pointed at again.
  panel.button("Close").click();
  press("go");
  assert.deepEqual(says(), ["false", ""]);
  panel.button("Point in chat").click();
  assert.deepEqual(says(), ["true", "It goes with your next message."]);
});

test("a change that is met first by the outline is drawn in the world all the same", async () => {
  const { home, root, panel, worlds, frame } = await walked(NODES, { lens: "voxel" });
  const world = worlds[0] as FakeWorld;
  const sets = () => world.did.filter(([what]) => what === "set").length;
  frame(2);
  const before = sets();
  home.says("canvas.changes", batch(5, [view("go", { button: { label: "Changed" } }, { changed: 5, ...at(800, 300) })]));
  (root.tagged("li").find(({ textContent }) => textContent === "Changed, Button") as Page).click();
  assert.equal(panel.getAttribute("aria-label"), "Changed, Button");
  frame(1);
  assert.deepEqual([sets() - before, world.survey.landmarks.find(({ id }) => id === "go")?.title], [1, "Changed"]);
});

test("a world reads the pictures that stand in it alone, and holds what a hand holds once its screen is held in one", async () => {
  const MiB = 1024 * 1024;
  const assets = ["a", "b", "c", "d", "e"].map((of) => ({ asset: of, blob: `sha256:${of.repeat(64)}`, media: "png" as const, size: 33, texture_bytes: Math.ceil((4096 * 4096 * 16) / 3), width: 4096, height: 4096 }));
  const image = (of: string, more: Partial<NodeView>) => view(`pic_${of}`, { image: { asset: of, says: of } }, more);
  const nodes = [...["a", "b", "c", "d"].map((of, nth) => image(of, at(nth * 400, 0))), view("album", { box: { title: "Album" } }, at(0, 400)), image("e", { inside: "album", ...at(10, 10, 50, 50) })];
  const decodes: { wide: number | undefined; isClosed: boolean }[] = [];
  const more: NonNullable<Parameters<typeof walked>[1]> = {
    lens: "voxel",
    answers: { "canvas.read": paged(4, nodes, { assets }) },
    bitmap: async (_, { resizeWidth }) => {
      const decode = { wide: resizeWidth, isClosed: false };
      decodes.push(decode);
      return { width: resizeWidth ?? 4096, height: resizeWidth ?? 4096, close: () => void (decode.isClosed = true) } as ImageBitmap;
    },
  };
  const { made, home, worlds, frame, press } = await walked(nodes, more);
  for (const { blob } of assets) home.files.set(blob, { media: "png", size: 33, bytes: png(4096, 4096).buffer as ArrayBuffer });
  // The files are there from now on: the canvas is read anew.
  home.says("canvas.changes", { reread: true });
  await settle(8);
  frame(2);
  const { ledger } = made.viewports;
  const pictured = () => (worlds[0] as FakeWorld).survey.landmarks.flatMap(({ id, picture }) => (picture ? [[id, picture.image.width]] : []));
  assert.deepEqual([ledger.limit, ledger.total, pictured()], [512 * MiB, 256 * MiB, ["a", "b", "c", "d"].map((of) => [`pic_${of}`, 4096])]);
  press("album");
  await settle(8);
  assert.equal(decodes.length, 4, "what a box holds is said in words there");
  more.posture = "hand";
  made.resize();
  await settle(8);
  frame(2);
  assert.deepEqual([ledger.limit, ledger.total, pictured()], [192 * MiB, 64 * MiB, ["a", "b", "c", "d"].map((of) => [`pic_${of}`, 2048])]);
  assert.deepEqual(decodes.map(({ wide, isClosed }) => [wide, isClosed]), [...Array(4).fill([undefined, true]), ...Array(4).fill([2048, false])]);
});

test("the keyboard goes from landmark to landmark, opens one, closes it, and leaves", async () => {
  const { key, panel, worlds, frame, part, ground } = await walked(NODES, { lens: "voxel" });
  const world = worlds[0] as FakeWorld;
  const order = world.survey.landmarks.map(({ id }) => id);
  const chosen = () => (frame(1), world.did.findLast(([what]) => what === "mark")?.[2]);
  assert.equal(key("Tab"), true);
  assert.equal(chosen(), order[0]);
  key("ArrowRight");
  assert.equal(chosen(), order[1]);
  assert.equal(part("unseen").textContent, `${world.survey.landmarks[1]?.title}, ${world.survey.landmarks[1]?.kind}`);
  assert.equal(part("cv-world-label").hidden, false);
  key("ArrowLeft");
  key("ArrowLeft");
  assert.equal(chosen(), order.at(-1), "the arrows go round");
  assert.equal(key("Tab"), false, "past the last, Tab leaves the world");
  key("Tab", { shiftKey: true });
  assert.equal(chosen(), order.at(-2));
  key(BACK_ON_LINUX.key, BACK_ON_LINUX);
  assert.equal(chosen(), order.at(-3));
  key("Enter");
  assert.equal(panel.hidden, false);
  panel.dispatch("keydown", { key: "Escape" });
  assert.deepEqual([panel.hidden, document.activeElement], [true, ground]);
  key("Escape");
  assert.equal(chosen(), undefined);
  assert.equal(key("Tab"), false, "after Escape, Tab leaves at once");
  assert.equal(key("a"), false);
});

test("a hand turns, moves and nears the world, and Fit gives back the whole of it", async () => {
  const { ground, worlds, frame, root } = await walked(NODES, { lens: "voxel" });
  const world = worlds[0] as FakeWorld;
  const look = () => (frame(50), world.looks.at(-1) as Look);
  const first = look();
  const drag = (more: object, dx: number, dy: number) => {
    ground.dispatch("pointerdown", { pointerId: 1, clientX: 100, clientY: 100, button: 0, ...more });
    ground.dispatch("pointermove", { pointerId: 1, clientX: 100 + dx, clientY: 100 + dy });
    ground.dispatch("pointerup", { pointerId: 1, clientX: 100 + dx, clientY: 100 + dy, button: 0, ...more });
  };
  drag({}, 50, 0);
  const turned = look();
  assert.ok(turned.azimuth < first.azimuth && turned.target.x === first.target.x);
  for (const more of [{ shiftKey: true }, { button: 2 }]) {
    const before = look();
    drag(more, 60, 0);
    assert.ok(look().target.x < before.target.x && look().azimuth === before.azimuth);
  }
  drag({}, 0, -5000);
  assert.ok(look().polar <= 1.48, "nobody looks from under the ground");
  let isPrevented = false;
  const before = look();
  ground.dispatch("wheel", { deltaY: -300, preventDefault: () => void (isPrevented = true) });
  assert.ok(isPrevented && look().distance < before.distance);
  // Two fingers: their spread nears it.
  const wide = look();
  ground.dispatch("pointerdown", { pointerId: 1, clientX: 100, clientY: 100, button: 0 });
  ground.dispatch("pointerdown", { pointerId: 2, clientX: 200, clientY: 100, button: 0 });
  ground.dispatch("pointermove", { pointerId: 2, clientX: 300, clientY: 100 });
  for (const pointerId of [1, 2]) ground.dispatch("pointerup", { pointerId, clientX: 0, clientY: 0, button: 0 });
  assert.ok(look().distance < wide.distance);
  assert.equal((root.classed("cv-world-panel")[0] as Page).hidden, true, "none of it was a press");
  root.button("Fit").click();
  assert.deepEqual(look(), world.around());
});

test("a world this computer draws too slowly stands still as a picture, with why, and the ways on from it", async () => {
  (globalThis as { devicePixelRatio?: number }).devicePixelRatio = 2;
  let browsed = 0;
  const { worlds, frame, part, root, appearance } = await walked(NODES, { lens: "citadel", elsewhere: () => browsed++ });
  const world = worlds[0] as FakeWorld;
  const dense = (of = world) => of.did.filter(([what]) => what === "resize").at(-1)?.[3];
  const failed = part("cv-world-failed");
  const seen = () => failed.tagged("button").filter((made) => !made.hidden).map(({ textContent }) => textContent);
  // It moves by itself thirty times a second at the most, which is nothing against it.
  frame(130, 17);
  assert.equal(dense(), 2);
  frame(25, 50);
  assert.deepEqual([dense(), failed.hidden, world.disposed], [1, true, 0], "fewer pixels first");
  frame(60, 50);
  assert.deepEqual([dense(), failed.hidden, world.disposed], [1, true, 0], "twenty a second is a world to walk");
  frame(20, 120);
  assert.deepEqual([failed.hidden, failed.tagged("p")[0]?.textContent, world.disposed], [false, `${TOO_SLOW} Everything here is on the board in Studio too.`, 1]);
  assert.deepEqual(seen(), ["Try 3D again", "Open in your browser", "Back to Studio"]);
  const picture = part("cv-world-ground").tagged("canvas");
  assert.deepEqual([picture.length, picture[0] === world.canvas, failed.getAttribute("data-over")], [1, false, ""], "what was on the screen stands there");
  root.button("Open in your browser").click();
  assert.equal(browsed, 1);
  root.button("Try 3D again").click();
  await settle();
  frame(70, 17);
  assert.deepEqual([failed.hidden, worlds.length, dense(worlds[1] as FakeWorld), part("cv-world-ground").tagged("canvas").length], [true, 2, 2, 1]);
  appearance.setLens("studio");
  delete (globalThis as { devicePixelRatio?: number }).devicePixelRatio;
});

test("what is under the pointer is lifted and named", async () => {
  const { ground, worlds, frame, part } = await walked(NODES, { lens: "citadel" });
  const world = worlds[0] as FakeWorld;
  world.picks = "rain";
  ground.dispatch("pointermove", { pointerId: 9, clientX: 40, clientY: 40 });
  frame(1);
  const label = part("cv-world-label");
  assert.deepEqual([world.did.findLast(([what]) => what === "mark")?.[1], label.hidden, label.textContent, label.style.transform], ["rain", false, "Rain · Chart", "translate(100px, 80px) translate(-50%, -100%)"]);
  ground.dispatch("pointerleave");
  frame(1);
  assert.equal(label.hidden, true);
});

test("the outline reaches what stands in a world, and what is inside a box by its box", async () => {
  const { root, panel } = await walked(NODES, { lens: "voxel" });
  const row = root.tagged("li").find(({ textContent }) => textContent === "Begin, Button") as Page;
  row.click();
  assert.deepEqual([panel.hidden, panel.getAttribute("aria-label")], [false, "Plan, Box"]);
});

test("a screen with no 3D says so, with the way back to the board and to try again", async () => {
  let tries = 0;
  const { part, root, appearance } = await walked(NODES, { lens: "voxel", load: async () => (tries++, Promise.reject(new Error("no WebGL2"))) });
  await settle();
  const failed = part("cv-world-failed");
  assert.deepEqual([failed.hidden, failed.getAttribute("role")], [false, "alert"]);
  assert.match(failed.textContent, /^3D cannot be drawn on this screen\. Everything here is on the board in Studio too\./);
  // What lies under it is reached by no key and no pointer.
  const ground = part("cv-world-ground");
  const isOut = () => [ground.inert, ground.getAttribute("tabindex"), part("cv-world-panel").hidden];
  assert.deepEqual(isOut(), [true, "-1", true]);
  for (const key of ["ArrowRight", "Enter", "Tab", " "]) ground.dispatch("keydown", { key });
  ground.dispatch("pointerdown", { pointerId: 1, clientX: 10, clientY: 10, button: 0 });
  ground.dispatch("pointerup", { pointerId: 1, clientX: 10, clientY: 10, button: 0 });
  (root.tagged("li").find(({ textContent }) => textContent === "Book it, Button") as Page).click();
  assert.deepEqual(isOut(), [true, "-1", true]);
  root.button("Try 3D again").click();
  assert.deepEqual([ground.inert, ground.getAttribute("tabindex"), document.activeElement], [false, "0", ground]);
  await settle();
  assert.deepEqual([tries, failed.hidden, isOut(), document.activeElement], [2, false, [true, "-1", true], failed.button("Back to Studio")]);
  root.button("Back to Studio").click();
  assert.deepEqual([appearance.get().lens, part("cv-stage").hidden, part("cv-world").hidden], ["studio", false, true]);
});

test("whoever asks for a world this screen cannot draw is taken to the way back from it, and nobody from what they are writing", async () => {
  for (const name of ["Voxel", "Citadel"]) {
    const { part } = await walked(NODES, { load: async () => Promise.reject(new Error("no WebGL2")) });
    const lens = part("cv-lens").button(name);
    // A press of a pointer gives a button the focus before it is a click.
    lens.focus();
    lens.click();
    assert.equal(document.activeElement, lens);
    await settle();
    assert.deepEqual([part("cv-world-failed").hidden, document.activeElement], [false, part("cv-world-failed").button("Back to Studio")], name);
  }
  // Under a card of the kernel's the way back waits: it has the focus once the page does.
  const under = await walked(NODES, { load: async () => Promise.reject(new Error("no WebGL2")) });
  const lens = under.part("cv-lens").button("Voxel");
  lens.focus();
  lens.click();
  comesToFront(false);
  await settle();
  assert.deepEqual([under.part("cv-world-failed").hidden, document.activeElement], [false, lens]);
  comesToFront(true);
  assert.equal(document.activeElement, under.part("cv-world-failed").button("Back to Studio"));
  const writing = later<never>();
  const { part, appearance } = await walked(NODES, { load: () => writing.promise });
  appearance.setLens("voxel");
  const composer = document.createElement("textarea");
  composer.focus();
  writing.promise.catch(() => {});
  writing.resolve(Promise.reject(new Error("no WebGL2")) as never);
  await settle();
  assert.deepEqual([part("cv-world-failed").hidden, document.activeElement], [false, composer]);

  // Typing outside the world stays focused even when an inspector is open, on both context loss and lens reload failure.
  {
    const { worlds, time, part: p, press, panel } = await walked(NODES, { lens: "voxel" });
    press("who");
    assert.equal(panel.hidden, false);
    const outside = document.createElement("textarea");
    outside.focus();
    worlds.at(-1)?.canvas.dispatch("webglcontextlost", { preventDefault() {} });
    time.pass(5000);
    assert.deepEqual([panel.hidden, p("cv-world-failed").hidden, document.activeElement], [true, false, outside]);
  }
  {
    let first: FakeWorld | undefined;
    const second = later<never>();
    const { part: p, panel, ground, appearance } = await walked(NODES, {
      lens: "voxel",
      load: async (canvas, id) => (!first ? (first = new FakeWorld(canvas, id)) : second.promise),
    });
    assert.ok(first);
    first.picks = "who";
    ground.dispatch("pointerdown", { pointerId: 1, clientX: 10, clientY: 10, button: 0 });
    ground.dispatch("pointerup", { pointerId: 1, clientX: 10, clientY: 10, button: 0 });
    assert.equal(panel.hidden, false);
    const outside = document.createElement("textarea");
    outside.focus();
    second.promise.catch(() => {});
    appearance.setLens("citadel");
    second.resolve(Promise.reject(new Error("no WebGL2")) as never);
    await settle();
    assert.deepEqual([panel.hidden, p("cv-world-failed").hidden, document.activeElement], [true, false, outside]);
  }
  {
    const { worlds, time, part: p, press, panel } = await walked(NODES, { lens: "voxel" });
    press("who");
    const inside = panel.tagged("input")[0];
    assert.ok(inside);
    inside.focus();
    worlds.at(-1)?.canvas.dispatch("webglcontextlost", { preventDefault() {} });
    time.pass(5000);
    assert.deepEqual([panel.hidden, p("cv-world-failed").hidden, document.activeElement], [true, false, p("cv-world-failed").button("Back to Studio")]);
  }
});

test("a lost context is waited for and the world built again in a new one; one that keeps being lost, or never comes back, says so", async () => {
  const { worlds, time, part, press, frame, panel, ground, key } = await walked(NODES, { lens: "voxel" });
  const lose = () => {
    let isPrevented = false;
    worlds.at(-1)?.canvas.dispatch("webglcontextlost", { preventDefault: () => void (isPrevented = true) });
    return isPrevented;
  };
  assert.equal(lose(), true, "or no context would come back");
  assert.equal(part("cv-world-note").textContent, "3D stopped. It starts again by itself.");
  // Nothing is drawn into a context that is gone, whatever a hand does meanwhile.
  const drawn = worlds[0]?.looks.length;
  ground.dispatch("wheel", { deltaY: 100 });
  frame(5);
  assert.equal(worlds[0]?.looks.length, drawn);
  worlds[0]?.canvas.dispatch("webglcontextrestored");
  await settle();
  assert.deepEqual([worlds.length, worlds[0]?.disposed, worlds[1]?.disposed, part("cv-world-failed").hidden], [2, 1, 0, true]);
  // What the first one's surface says now is of nothing on the screen.
  worlds[0]?.canvas.dispatch("webglcontextlost", { preventDefault() {} });
  assert.equal(part("cv-world-note").textContent, "");
  frame(1);
  assert.ok((worlds[1]?.looks.length ?? 0) > 0, "it is drawn again in the new one");
  press("go");
  assert.equal(panel.hidden, false);
  lose();
  assert.equal(panel.hidden, false, "what is read is read on while it is waited for");
  time.pass(RESTORE_MS);
  assert.deepEqual([part("cv-world-failed").hidden, worlds[1]?.disposed], [false, 1]);
  assert.deepEqual([panel.hidden, panel.children.length, ground.inert, ground.getAttribute("tabindex"), document.activeElement], [true, 0, true, "-1", part("cv-world-failed").button("Back to Studio")]);
  key("ArrowRight");
  key("Enter");
  assert.equal(panel.hidden, true, "nothing opens behind what is said");
  part("cv-world-failed").button("Try 3D again").click();
  await settle();
  for (let nth = 0; nth < LOSSES - 2; nth++) lose();
  assert.equal(part("cv-world-failed").hidden, false);
  assert.ok(worlds.every(({ disposed }) => disposed === 1));
});

test("a world that is ready only once its person looks another way, or has left, draws nothing and holds nothing", async () => {
  const first = later<void>();
  const made: FakeWorld[] = [];
  const { appearance, part } = await walked(NODES, {
    lens: "voxel",
    load: async (canvas, id) => {
      const world = new FakeWorld(canvas, id);
      made.push(world);
      await first.promise;
      return world;
    },
  });
  appearance.setLens("studio");
  first.resolve();
  await settle();
  assert.deepEqual([made.map(({ disposed }) => disposed), made[0]?.looks, part("cv-world").hidden], [[1], [], true]);

  const gone = await walked(NODES, { lens: "citadel" });
  gone.made.end?.();
  assert.equal(gone.worlds[0]?.disposed, 1);
  gone.appearance.setLens("voxel");
  await settle();
  gone.frame(3);
  assert.equal(gone.worlds.length, 1, "a canvas nobody looks at hears of no other view");
});

test("whoever goes from one view to the next before the first is loaded has no context made for it", async () => {
  const loaded = later<void>();
  const contexts: WorldId[] = [];
  const { appearance, frame } = await walked(NODES, {
    load: async (canvas, id, isWanted) => {
      await loaded.promise;
      if (!isWanted()) return undefined;
      contexts.push(id);
      return new FakeWorld(canvas, id);
    },
  });
  for (const lens of ["voxel", "citadel", "studio"] as const) appearance.setLens(lens);
  loaded.resolve();
  await settle();
  frame(2);
  assert.deepEqual(contexts, []);
  for (const lens of ["voxel", "citadel"] as const) appearance.setLens(lens);
  await settle();
  assert.deepEqual(contexts, ["citadel"]);
});

test("another theme repaints the board in its own colours, and what an element shows in one is drawn anew, with nothing read of the home", async () => {
  const COLOURS: Record<string, Record<string, string>> = {
    none: { "--canvas-yellow": "light-dark(#f4dd7a, #6f6222)", "--canvas-grid": "#dfe2db", "--ink-primary": "#212821", "--canvas-grid-form": "dots", "color-scheme": "light dark" },
    "grand-line": { "--canvas-yellow": "#f0cf7c", "--canvas-grid": "#cdb581", "--ink-primary": "#172536", "--canvas-grid-form": "chart", "color-scheme": "light" },
    citadel: { "--canvas-yellow": "#6a5722", "--canvas-grid": "#35322a", "--ink-primary": "#ebe5d5", "--canvas-grid-form": "paving", "color-scheme": "dark" },
  };
  Object.assign(globalThis, { getComputedStyle: () => ({ getPropertyValue: (name: string) => COLOURS[(document.documentElement as unknown as Page).getAttribute("data-theme") ?? "none"]?.[name] ?? "" }) });
  const drawn: unknown[] = [];
  try {
    const { root, appearance, frame, home } = await walked(NODES);
    for (const canvas of root.tagged("canvas")) Object.assign(canvas, { getContext: () => new Proxy({}, { get: (_, call) => (call === "measureText" ? () => ({ width: 0 }) : () => {}), set: (_, name, value) => (name === "fillStyle" && drawn.push(value), true) }) });
    const note = () => (root.all.find((element) => element.getAttribute("data-node") === "note")?.classed("cv-content")[0] as Page).style;
    assert.deepEqual([note().background, note().color], ["#f4dd7a", "#212821"]);
    const read = home.calls.length;
    for (const [theme, fill, ink] of [["grand-line", "#f0cf7c", "#172536"], ["citadel", "#6a5722", "#ebe5d5"], ["system", "#f4dd7a", "#212821"]] as const) {
      drawn.length = 0;
      appearance.setTheme(theme);
      frame(1);
      assert.deepEqual([note().background, note().color], [fill, ink], theme);
      assert.ok(drawn.includes(COLOURS[theme === "system" ? "none" : theme]?.["--canvas-grid"]), `the grid in ${theme}`);
    }
    assert.equal(home.calls.length, read);
  } finally {
    Reflect.deleteProperty(globalThis, "getComputedStyle");
  }
});

// ── what is drawn ──────────────────────────────────────────────

/** Gives every canvas made here a pen that takes whatever is drawn with it. */
function pens(): void {
  page();
  inks();
}
function inks(): void {
  const create = document.createElement.bind(document);
  document.createElement = ((tag: string) => {
    const made = create(tag) as unknown as Page;
    if (tag === "canvas") Object.assign(made, { getContext: () => new Proxy({}, { get: (_, call) => (call === "measureText" ? (text: string) => ({ width: text.length * 20 }) : String(call).startsWith("create") ? () => ({ addColorStop() {} }) : () => {}), set: () => true }) });
    return made;
  }) as never;
}

for (const id of ["voxel", "citadel"] as const) {
  test(`${id}: every landmark is built where it stands, is found by a ray, stays while it says the same, and everything built is let go of`, async () => {
    pens();
    const store = await stored(NODES);
    const palette = new Palette(false);
    const realm = new Realm(id);
    const held = new Map<{ dispose(): void }, boolean>();
    const collect = () => {
      const hold = (one: unknown) => {
        const made = one as { dispose(): void; addEventListener(type: string, run: () => void): void };
        if (held.has(made)) return;
        held.set(made, false);
        made.addEventListener("dispose", () => void held.set(made, true));
      };
      const materials = (of: Material) => (hold(of), Object.values(of).filter((value) => value instanceof Texture).forEach(hold));
      realm.scene.traverse((part) => {
        if (part instanceof InstancedMesh) hold(part);
        // Every sprite is drawn on the one square the engine has for them all.
        if (part instanceof Mesh || part instanceof Points) hold(part.geometry);
        if (part instanceof Mesh || part instanceof Points || part instanceof Sprite) ([part.material].flat() as Material[]).forEach(materials);
      });
      if (realm.scene.background instanceof Texture) hold(realm.scene.background);
    };
    const lay = (survey: Survey) => (realm.set(survey, laid(survey.landmarks), palette), collect());
    const survey = surveyed(store, says(3), (node) => (node === "photo" ? { of: "x", image: document.createElement("canvas") } : undefined));
    realm.resize(800, 600);
    lay(survey);
    realm.people([{ screen: 1, name: "Ana", colour: "#6c3fc4", x: 2, z: 2, to: { x: 0, z: 0 } }]);
    collect();
    const stands = () => new Map(realm.scene.children.flatMap((group) => (typeof group.userData.landmark === "string" ? [[group.userData.landmark as string, group] as const] : [])));
    const first = stands();
    assert.deepEqual([...first.keys()].sort(), survey.landmarks.map(({ id }) => id).sort());
    const plan = laid(survey.landmarks);
    for (const [name, group] of first) assert.deepEqual([group.position.x, group.position.z], [plan.places.get(name)?.x, plan.places.get(name)?.z], name);

    // All of it is on the screen as it opens, and each landmark is what a ray at its own middle meets, seen from before it.
    const whole = realm.around();
    realm.update(whole, 0.016, true);
    for (const name of first.keys()) {
      const seen = realm.at(name);
      assert.ok(seen && seen.x >= 0 && seen.x <= 800 && seen.y >= 0 && seen.y <= 600, name);
    }
    for (const name of first.keys()) {
      const look = realm.near(name, whole) as Look;
      realm.update(look, 0.016, true);
      // Where everything stands is worked out as it is drawn.
      realm.scene.updateMatrixWorld(true);
      assert.equal(realm.pick({ x: 400, y: 300 }), name);
    }

    // One is lit under a pointer, and put back as it was: what many are built with is never changed.
    const mesh = () => {
      const found: Mesh[] = [];
      first.get("plan")?.traverse((part) => part instanceof Mesh && found.push(part));
      return found.map(({ material }) => material);
    };
    const was = mesh();
    realm.mark("plan", undefined);
    collect();
    assert.ok(mesh().every((material, nth) => material !== was[nth]));
    realm.mark(undefined, "plan");
    assert.deepEqual(mesh(), was);

    // What says the same stands as it stood, though the thread was read again; what says another thing is built again.
    const again = surveyed(store, says(3));
    const changed: Survey = { ...again, landmarks: again.landmarks.map((one) => (one.id === "warn" ? { ...one, dial: { on: false } } : one)).filter(({ id }) => id !== "note") };
    lay(changed);
    const second = stands();
    assert.deepEqual([second.get("plan") === first.get("plan"), second.get("warn") === first.get("warn"), second.has("note")], [true, false, false]);
    for (const still of [false, true]) for (let nth = 0; nth < 3; nth++) realm.update(whole, 0.05, still);
    realm.people([]);

    assert.ok(held.size > 60);
    realm.dispose();
    assert.equal([...held.values()].filter((isGone) => !isGone).length, 0, "nothing is left on the graphics card");
    assert.equal(realm.scene.children.length, 0);
  });
}

test("Fit has every landmark in sight, however they stand and whatever the shape of the screen", async () => {
  pens();
  const notes = (count: number, place: (nth: number) => [number, number]) => Array.from({ length: count }, (_, nth) => view(`n${String(nth).padStart(2, "0")}`, { note: { text: String(nth) } }, at(...place(nth))));
  const boards: [name: string, nodes: NodeView[]][] = [
    ["a column", notes(20, (nth) => [0, nth * 300])],
    ["a row", notes(20, (nth) => [nth * 300, 0])],
    ["all there is room for", notes(STANDING, (nth) => [(nth % 9) * 240, Math.floor(nth / 9) * 180])],
    ["a long column", notes(STANDING, (nth) => [0, nth * 300])],
    ["two far apart", notes(2, (nth) => [nth * 900_000, nth * -700_000])],
    ["one", notes(1, () => [5000, 5000])],
    ["one of each", NODES],
  ];
  boards.push(["messages alone", []]);
  for (const id of ["voxel", "citadel"] as const) for (const [name, nodes] of boards) for (const spoken of nodes.length === 0 ? [1, 8] : [0, 8]) {
    const survey = surveyed(await stored(nodes), says(spoken));
    const plan = laid(survey.landmarks);
    const realm = new Realm(id);
    // It is asked for before it is known how large the screen is, and again each time that is another.
    realm.set(survey, plan, new Palette(false));
    for (const [width, height] of [[700, 816], [390, 640], [1440, 850], [1600, 400], [320, 900]] as const) {
      realm.resize(width, height);
      const look = realm.around();
      // Twice, as a person who asks for it twice has it.
      assert.deepEqual(realm.around(), look);
      realm.update(look, 0.016, true);
      realm.scene.updateMatrixWorld(true);
      const seen = new Frustum().setFromProjectionMatrix(new Matrix4().multiplyMatrices(realm.camera.projectionMatrix, realm.camera.matrixWorldInverse));
      const where = `${id}, ${name}, ${spoken} messages, ${width} by ${height}`;
      for (const group of realm.scene.children.filter(({ userData }) => typeof userData.landmark === "string")) {
        const { x, z } = group.position;
        const top = realm.at(group.userData.landmark as string);
        // Every corner of everything that is painted or written on: the light over a control alone goes on into the sky.
        group.traverse((part) => {
          if (!(part instanceof Mesh) || !(part.material as { map?: unknown }).map) return;
          const corners = part.geometry.getAttribute("position");
          for (let nth = 0; nth < corners.count; nth++) {
            const { x, y, z } = new Vector3().fromBufferAttribute(corners, nth).applyMatrix4(part.matrixWorld).project(realm.camera);
            if (Math.abs(x) <= 1 && Math.abs(y) <= 1 && Math.abs(z) <= 1) continue;
            assert.fail(`${group.userData.landmark} at ${x.toFixed(3)}, ${y.toFixed(3)} in ${where}`);
          }
        });
        assert.ok(seen.containsPoint(new Vector3(x, 0, z)) && top !== undefined, `the foot and the name of ${group.userData.landmark} in ${where}`);
        const { radius } = plan.places.get(group.userData.landmark as string) as { radius: number };
        for (const dx of [-radius, radius]) for (const dz of [-radius, radius]) assert.ok(seen.containsPoint(new Vector3(x + dx, 0, z + dz)), `all of ${group.userData.landmark} in ${where}`);
      }
      // And it is as near as that allows, but for one that stands almost alone: something reaches near an edge.
      if (nodes.length > 2) {
        const reach = Math.max(...[...plan.places.values()].flatMap(({ x, z, radius }) => [-radius, radius].flatMap((dx) => [-radius, radius].map((dz) => new Vector3(x + dx, 0, z + dz).project(realm.camera)))).flatMap(({ x, y }) => [Math.abs(x), Math.abs(y)]));
        assert.ok(reach > 0.55, `${where} reaches ${reach.toFixed(2)}`);
      }
    }
    realm.dispose();
  }
});

test("the outline goes to where an item stands now, though it moved since anything was drawn", async () => {
  for (const id of ["voxel", "citadel"] as const) {
    let realm: Realm | undefined;
    const button = (node: string, label: string, x: number, changed: number) => view(node, { button: { label } }, { changed, ...at(x, 0) });
    const { home, root, frame, part } = await walked([button("go", "Book it", 0, 1), button("other", "Other", 900, 1)], {
      lens: id,
      messages: [],
      load: async () => {
        inks();
        const made = (realm = new Realm(id));
        return {
          resize: (width, height) => made.resize(width, height),
          set: (survey, plan, palette) => made.set(survey, plan, palette),
          people: (standing) => made.people(standing),
          mark: (hovered, chosen) => made.mark(hovered, chosen),
          around: () => made.around(),
          near: (one, from) => made.near(one, from),
          frame: (look, seconds, still) => made.update(look, seconds, still),
          at: (one) => made.at(one),
          pick: (point) => made.pick(point),
          dispose: () => made.dispose(),
        };
      },
    });
    frame(5);
    const made = realm as unknown as Realm;
    const stands = () => made.scene.children.find(({ userData }) => userData.landmark === "go")?.position.clone() as Vector3;
    const was = stands();
    home.says("canvas.changes", batch(5, [button("go", "Changed", 1800, 5)]));
    (root.tagged("li").find(({ textContent }) => textContent === "Changed, Button") as Page).click();
    assert.equal(part("cv-world-panel").getAttribute("aria-label"), "Changed, Button");
    frame(60);
    const now = stands();
    assert.ok(now.x > was.x + 5, "it stands elsewhere now");
    const seen = new Frustum().setFromProjectionMatrix(new Matrix4().multiplyMatrices(made.camera.projectionMatrix, made.camera.matrixWorldInverse));
    for (const high of [0, 2, 4]) assert.ok(seen.containsPoint(new Vector3(now.x, high, now.z)), `${id}: ${high} metres up`);
    // It is what is looked at, and not only somewhere in sight.
    assert.ok(Math.abs(new Vector3(now.x, 2, now.z).project(made.camera).x) < 0.6, id);
  }
});

test("what a landmark is lit with under a pointer goes with it each time it is built anew, and when it is gone", async () => {
  pens();
  for (const id of ["voxel", "citadel"] as const) {
    const realm = new Realm(id);
    const lit = new Set<Material>();
    let gone = 0;
    const lay = async (text: string | undefined) => {
      const survey = surveyed(await stored(text === undefined ? [] : [view("note", { note: { text } }, at(0, 0))]), []);
      realm.set(survey, laid(survey.landmarks), new Palette(false));
    };
    const built = () => {
      const materials = new Set<Material>();
      realm.scene.children.find(({ userData }) => userData.landmark === "note")?.traverse((part) => part instanceof Mesh && ([part.material].flat() as Material[]).forEach((material) => materials.add(material)));
      return materials;
    };
    for (let nth = 0; nth < 12; nth++) {
      await lay(`Note ${nth}`);
      const plain = built();
      // Over and off and over again: it is lit with the same each time.
      realm.mark("note", undefined);
      const first = built();
      realm.mark(undefined, undefined);
      realm.mark("note", undefined);
      assert.deepEqual([...built()], [...first]);
      for (const material of first) {
        assert.ok(!plain.has(material) && !lit.has(material));
        lit.add(material);
        material.addEventListener("dispose", () => void gone++);
      }
      assert.equal(gone, lit.size - first.size, "the ones before it are let go of");
    }
    await lay(undefined);
    assert.ok(lit.size >= 12);
    assert.equal(gone, lit.size, `${id}: all of them, with the world still there`);
    realm.dispose();
  }
});

test("a world with nothing in it, and one with all a world has room for, can both be looked at", async () => {
  pens();
  for (const id of ["voxel", "citadel"] as const) for (const count of [0, STANDING]) {
    const nodes = Array.from({ length: count }, (_, nth) => view(`n${nth}`, { note: { text: String(nth) } }, at((nth % 9) * 240, Math.floor(nth / 9) * 180)));
    const survey = surveyed(await stored(nodes), []);
    const realm = new Realm(id);
    realm.resize(390, 600);
    realm.set(survey, laid(survey.landmarks), new Palette(false));
    const look = realm.around();
    realm.update(look, 0.016, false);
    assert.ok(Number.isFinite(look.distance) && look.distance >= 16);
    realm.dispose();
  }
});
