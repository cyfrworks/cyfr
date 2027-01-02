// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a home and this application agree on of a canvas: the four vectors
// that the home's own rules write (canvas.md §7), read here by what draws
// them. A reading ends at the document its home has, however its pages and
// items come; a pick says of a file what its home finds in it; and every
// rectangle is drawn where the home put it, with none worked out here.

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import { canvasView } from "../src/canvas/board.ts";
import { ELEMENTS, called, kindName } from "../src/canvas/controls.ts";
import { type GltfPrimitive, type Gltf, inspectGlb } from "../src/canvas/glb.ts";
import { pointing } from "../src/canvas/pick.ts";
import { DESK, preflightScene } from "../src/canvas/preflight.ts";
import { Presence } from "../src/canvas/presence.ts";
import { readTags } from "../src/canvas/sculta.ts";
import { CanvasStore, type Notice, whyNot } from "../src/canvas/store.ts";
import type { Asset, By, CanvasApplyAnswer, Change, Newer, NodeId, NodeView, Op, Part, Placed, Pointing, Present, Revision, Where } from "../src/canvas/types.ts";
import { KINDS, kindOf } from "../src/canvas/types.ts";
import { Tiles } from "../src/tiles.ts";
import { Refused } from "../src/kernel.ts";
import type { Plain } from "../../shared/src/port.ts";
import { FakeHome, THREAD, clock, later, page as paged, settle } from "./canvas.ts";
import { EDGE } from "./card.ts";
import { Page, page } from "./page.ts";

/** A shared vector, from the repository's root. */
const vector = (name: string) => JSON.parse(readFileSync(new URL(`../../../../contracts/vectors/${name}`, import.meta.url), "utf8"));

interface Reads {
  canvas: { revision: Revision; nodes: NodeView[]; assets: Asset[] };
}
type Heard = { has: Record<NodeId, Revision> } & ({ page: NodeView[] } | { change: Change });
type Declined = { refused: { class: string; reason: string } };
interface Step {
  ops: Op[];
  by: By;
  base: Revision;
  came: CanvasApplyAnswer | Declined;
  then?: Extract<Change, { batch: unknown }>;
}
type Files = Record<string, { parts?: [number, string | null][]; picture?: [number, number] }>;

const scene = vector("canvas_scene.json") as {
  whole: { reads: Reads };
  readings: { name: string; hears: Heard[] }[];
  presence: { name: string; hears: { item: Present; there: Record<string, Where> }[] }[];
  refused: ({ name: string } & ({ change: unknown } | { present: unknown }))[];
};
const ops = vector("canvas_ops.json") as { cases: { name: string; steps: Step[] }[] };
const picks = vector("canvas_pointing.json") as {
  files: { file: string; parts: Part[]; surfaces: boolean }[];
  tags: { name: string; mesh: NonNullable<Gltf["meshes"]>[number]; triangles: number[]; whole: boolean }[];
  outcomes: { name: string; pointing: Pointing }[];
};
const layout = vector("canvas_layout.json") as {
  cases: { name: string; files?: Files; draws: Op[][]; rects: Record<NodeId, [number, number, number, number] | null> }[];
  not_done: { name: string; draws: Op[][]; ops: Op[]; came: { refused: string } | { changed: [NodeId, string][] } }[];
};

const WRITER: By = { person: "usr_01a09fee-045b-770b-b745-a62792bb8798", through: "hand" };

/** Every node a store has, by its ID. */
const documentOf = (store: CanvasStore): Record<NodeId, NodeView> => Object.fromEntries([...store.outline()].map(({ view }) => [view.node, view]));

/** The one rule, by itself: of each node, what was told at the highest revision, a removal's among them. */
class Fold {
  readonly #told = new Map<NodeId, { at: Revision; is?: NodeView }>();
  revision: Revision = 0;

  hears({ batch }: NonNullable<Step["then"]>): void {
    for (const is of batch.nodes) if (is.changed > (this.#told.get(is.node)?.at ?? -1)) this.#told.set(is.node, { at: is.changed, is });
    for (const { node, at } of batch.gone) if (at > (this.#told.get(node)?.at ?? -1)) this.#told.set(node, { at });
    this.revision = Math.max(this.revision, batch.revision);
  }

  get document(): Record<NodeId, NodeView> {
    return Object.fromEntries([...this.#told].flatMap(([node, { is }]) => (is ? [[node, is]] : [])));
  }
}

/** A store that has read a canvas in one page and follows it. */
async function following(revision: Revision, nodes: NodeView[]): Promise<{ home: FakeHome; store: CanvasStore; notices: Notice[] }> {
  const home = new FakeHome({ "canvas.read": paged(revision, nodes) });
  const notices: Notice[] = [];
  const store = new CanvasStore(home, THREAD, (notice) => void notices.push(notice));
  store.open();
  await settle();
  assert.equal(store.standing, "live");
  return { home, store, notices };
}

/** What a person is told of each thing their change did not go with. */
const kept = (newer: readonly Newer[]): Notice[] => newer.map(({ node, by, what }) => ({ node, by, says: `Your change wasn’t kept: ${whyNot(what)}.` }));
/** How a home declines: with a class, a reason and a sentence. */
const declined = (reason: string, kind: Plain = "invalid_argument") => new Refused({ class: kind, reason, message: `It was declined as ${reason}.`, stage: "handler" });

/** The space a drawn canvas has, in pixels: all of every case is in view of it, at a zoom of 1. */
const WIDE = 6000;

/** A canvas drawn whole, and the element of each node that is one. */
async function drawn(revision: Revision, nodes: NodeView[], assets: Asset[]) {
  page();
  const home = new FakeHome({ "canvas.read": paged(revision, nodes, { assets }) });
  // A picture stays on its way: nothing here waits for one.
  home.assetAnswer = () => new Promise(() => {});
  const made = canvasView({
    port: home,
    tiles: new Tiles(home, THREAD),
    thread: THREAD,
    shared: true,
    name: (person) => person,
    asks: { open() {}, copy() {} },
    posture: () => "desk",
    askAqua() {},
    clock: clock().as,
    load: () => new Promise(() => {}),
    nextFrame() {},
  });
  const root = made.element as unknown as Page;
  for (const name of ["cv-stage", "cv-body"]) (root.classed(name)[0] as Page).rect = { x: 0, y: 0, width: WIDE, height: WIDE };
  (root.classed("cv-outline")[0] as Page).clientHeight = WIDE;
  await settle();
  made.resize();
  await settle();
  assert.deepEqual([made.store.standing, made.camera.zoom], ["live", 1]);
  const elements = new Map(root.all.flatMap((element) => (element.getAttribute("data-node") ? [[element.getAttribute("data-node") as NodeId, element]] : [])));
  return { made, root, elements };
}

/** The nodes of `nodes` that stand on a board as elements: of a kind that is one, seen, and in no scene. */
function standing(nodes: readonly NodeView[]): NodeId[] {
  const by = new Map(nodes.map((view) => [view.node, view]));
  const seen = (view: NodeView | undefined): boolean => view !== undefined && !view.hidden && view.rect !== undefined && (view.inside === undefined || seen(by.get(view.inside)));
  return nodes.filter((view) => ELEMENTS.includes(kindOf(view)) && seen(view)).map(({ node }) => node);
}

/** The node whose element `element` is in, if it is in one. */
function holderOf(element: Page): NodeId | undefined {
  for (let above = element.parentElement; above; above = above.parentElement) if (above.getAttribute("data-node")) return above.getAttribute("data-node") as NodeId;
  return undefined;
}

// ── canvas_scene ───────────────────────────────────────────────

test("a canvas with a node of every kind is read whole: each node and asset is here just as its home said it", async () => {
  const { nodes, assets, revision } = scene.whole.reads.canvas;
  const store = new CanvasStore(new FakeHome({ "canvas.read": scene.whole.reads }), THREAD);
  store.open();
  await settle();
  assert.deepEqual([store.standing, store.revision, store.size], ["live", revision, nodes.length]);
  assert.deepEqual(documentOf(store), Object.fromEntries(nodes.map((view) => [view.node, view])));
  for (const view of nodes) assert.deepEqual(store.view(view.node), view);
  assert.deepEqual(store.assets(), assets);
});

test("nothing of a canvas with a node of every kind vanishes: each has its line, and each that is an element stands", async () => {
  const { nodes, assets, revision } = scene.whole.reads.canvas;
  assert.deepEqual([...new Set(nodes.map(kindOf))].sort(), Object.keys(KINDS).sort());
  const { root, made, elements } = await drawn(revision, nodes, assets);
  assert.deepEqual([...elements.keys()].sort(), standing(nodes).sort());
  assert.deepEqual(nodes.filter((view) => !called(view) || !kindName(view)).map(({ node }) => node), []);
  const lines = root.classed("cv-outline")[0]?.tagged("li").map((line) => line.getAttribute("id"));
  assert.deepEqual(lines?.sort(), nodes.map(({ node }) => `cv-row-${node}`).sort());
  made.end?.();
});

for (const { name, hears } of scene.readings) {
  test(`a reading takes of each node only what is newer: ${name}`, async () => {
    // Each page waits until it is its turn. One more is asked for as long as the reading has another.
    const waits: ReturnType<typeof later<unknown>>[] = [];
    const home = new FakeHome({
      "canvas.read": () => {
        const page = later<unknown>();
        waits.push(page);
        return page.promise;
      },
    });
    const store = new CanvasStore(home, THREAD);
    store.open();
    await settle();
    for (const [nth, heard] of hears.entries()) {
      if ("page" in heard) {
        const rest = hears.slice(nth + 1);
        const over = rest.findIndex((one) => "change" in one && "reread" in one.change);
        const more = (over < 0 ? rest : rest.slice(0, over)).some((one) => "page" in one);
        const page = waits.shift();
        assert.ok(page, "a page is waited for");
        page.resolve(paged(Math.max(...heard.page.map(({ changed }) => changed)), heard.page, more ? { next: `after-${nth}` } : {}));
      } else home.says("canvas.changes", heard.change);
      await settle();
      assert.deepEqual(Object.fromEntries(Object.values(documentOf(store)).map(({ node, changed }) => [node, changed])), heard.has, `after ${nth + 1} of ${hears.length}`);
    }
    assert.deepEqual([store.standing, waits.length], ["live", 0]);
    store.end();
  });
}

for (const { name, hears } of scene.presence) {
  test(`who is on a canvas is who its home says: ${name}`, () => {
    const home = new FakeHome();
    const presence = new Presence(home, THREAD, () => {}, clock().as);
    presence.open();
    for (const [nth, { item, there }] of hears.entries()) {
      home.says("canvas.presence", item);
      assert.deepEqual(Object.fromEntries(presence.others.map(({ screen, now }) => [String(screen), now])), there, `after ${nth + 1} of ${hears.length}`);
      if (item.you !== undefined) assert.equal(presence.you, item.you);
      if (item.done) assert.equal(presence.complete, true);
    }
    presence.end();
  });
}

for (const refused of scene.refused) {
  test(`a reader takes nothing of what is no item of its stream: ${refused.name}`, async () => {
    const was: NodeView = { node: "a", order: 0, is: { note: { text: "as it was" } }, made: 1, changed: 1, by: WRITER };
    const here = { screen: 3, person: WRITER.person, now: { picked: ["a"] } };
    const home = new FakeHome({ "canvas.read": paged(1, [was]) });
    const store = new CanvasStore(home, THREAD);
    const presence = new Presence(home, THREAD, () => {}, clock().as);
    store.open();
    presence.open();
    await settle();
    // The control: an item that is one is taken, by the same way.
    (home.says as (stream: string, item: unknown) => void)("canvas.presence", { you: 1, here: [here], left: [] });
    assert.deepEqual([documentOf(store), presence.others], [{ a: was }, [here]]);

    (home.says as (stream: string, item: unknown) => void)("change" in refused ? "canvas.changes" : "canvas.presence", "change" in refused ? refused.change : refused.present);
    await settle();
    assert.deepEqual([documentOf(store), store.revision, presence.others], [{ a: was }, 1, [here]]);
    // A reading that was told something that is no change is over: nothing after it could be laid on what it left out, and its person is told.
    if ("change" in refused) assert.deepEqual([store.standing, store.trouble], ["fault", "A change to this canvas couldn’t be read. Read it again."]);
    else assert.equal(store.standing, "live");
    store.end();
    presence.end();
  });
}

// ── canvas_ops ─────────────────────────────────────────────────

for (const { name, steps } of ops.cases) {
  test(`a canvas followed from nothing ends at its home's document: ${name}`, async () => {
    const { home, store } = await following(0, []);
    const fold = new Fold();
    for (const [nth, { then }] of steps.entries()) {
      const before = [store.revision, documentOf(store)];
      if (then) {
        home.says("canvas.changes", then);
        fold.hears(then);
        assert.equal(store.revision, then.batch.revision);
        for (const view of then.batch.nodes) assert.deepEqual(store.view(view.node), view);
        for (const { node } of then.batch.gone) assert.equal(store.view(node), undefined);
        for (const asset of then.batch.assets) assert.deepEqual(store.asset(asset.asset), asset);
      }
      await settle(1);
      if (!then) assert.deepEqual([store.revision, documentOf(store)], before, `step ${nth + 1} changes nothing`);
      assert.deepEqual(documentOf(store), fold.document, `after step ${nth + 1}`);
    }
    store.end();
  });
}

/** The scenes a document has, each with all that is in it, as a desk finds them. */
const scenesOf = (nodes: ReadonlyMap<NodeId, NodeView>, assets: readonly Asset[]) => {
  const isIn = (view: NodeView | undefined, scene: NodeId): boolean => view?.inside !== undefined && (view.inside === scene || isIn(nodes.get(view.inside), scene));
  return [...nodes.values()].filter((view) => kindOf(view) === "scene").map((scene) => preflightScene([...nodes.values()].filter((view) => isIn(view, scene.node)), (id) => assets.find(({ asset }) => asset === id), DESK, 16));
};
/** What a home refuses a scene for, as a desk says the same. */
const TOO_MUCH: Record<string, RegExp> = { scene_textures_too_large: /^Its pictures take more memory than this screen gives one scene/ };

test("a desk draws every scene its home takes, and would draw none that its home refuses for what a scene holds", () => {
  let refused = 0;
  for (const { name, steps } of ops.cases) {
    const fold = new Fold();
    const assets: Asset[] = [];
    for (const { ops: tried, came, then } of steps) {
      if (then) {
        fold.hears(then);
        assets.push(...then.batch.assets.filter(({ asset }) => assets.every((held) => held.asset !== asset)));
        for (const { refused: why } of scenesOf(new Map(Object.entries(fold.document)), assets)) assert.equal(why, undefined, name);
        continue;
      }
      const says = "refused" in came ? TOO_MUCH[came.refused.reason] : undefined;
      if (!says) continue;
      refused++;
      const nodes = new Map(Object.entries(fold.document));
      for (const op of tried) {
        if ("add" in op) nodes.set(op.add.node, { node: op.add.node, is: op.add.is, inside: op.add.at?.inside, order: nodes.size, made: 0, changed: 0, by: WRITER } as NodeView);
        else if ("set" in op) {
          const view = nodes.get(op.set.node) as NodeView;
          const kind = kindOf(view);
          nodes.set(op.set.node, { ...view, is: { [kind]: { ...(view.is as Record<string, object>)[kind], ...(op.set.to as Record<string, object>)[kind] } } } as unknown as NodeView);
        } else assert.fail(`nothing here does ${JSON.stringify(op)}`);
      }
      assert.ok(scenesOf(nodes, assets).some(({ refused: why }) => says.test(why ?? "")), name);
    }
  }
  assert.ok(refused > 0);
});

/** The node an operation is on, where that has to be there already. */
const on = (op: Op): NodeId | undefined => ("set" in op ? op.set.node : "place" in op ? op.place.node : "remove" in op ? op.remove : undefined);

for (const { name, steps } of ops.cases) {
  // A screen writes over what it shows: a step on a node its writer never had in front of them is no hand's.
  const written = steps.flatMap((step, nth) => {
    const read = new Fold();
    const earlier = steps.slice(0, nth).flatMap(({ then }) => then ?? []);
    for (const then of earlier) if (then.batch.revision <= step.base) read.hears(then);
    const unseen = step.ops.some((op) => on(op) !== undefined && !(on(op) as NodeId in read.document));
    return step.by.through === "hand" && !unseen ? [{ nth, step, read, late: earlier.filter(({ batch }) => batch.revision > step.base) }] : [];
  });
  if (written.length === 0) continue;
  test(`what a hand writes comes to what its home answers: ${name}`, async () => {
    for (const { nth, step, read, late } of written) {
      const { came, then, base } = step;
      const what = `step ${nth + 1}`;
      const { home, store, notices } = await following(read.revision, Object.values(read.document));
      // The home is ahead of this screen by what it has not told it yet.
      const ahead = new Fold();
      for (const { then: item } of steps.slice(0, nth)) if (item) ahead.hears(item);
      home.answers["canvas.read"] = ({ of }: { of: { nodes: NodeId[] } }) => paged(ahead.revision, of.nodes.flatMap((node) => ahead.document[node] ?? []));
      home.answers["canvas.apply"] = "refused" in came ? declined(came.refused.reason, came.refused.class as Plain) : came;
      store.write(structuredClone(step.ops));
      await settle();
      const [asked] = home.asked("canvas.apply");
      assert.deepEqual([asked?.thread, asked?.base], [THREAD, Math.min(base, read.revision)], what);
      const sets = step.ops.flatMap((op) => ("set" in op ? [op.set.node] : []));
      if (new Set(sets).size === sets.length) assert.deepEqual(asked?.ops, step.ops, what);
      assert.deepEqual(notices, "refused" in came ? [{ says: `It was declined as ${came.refused.reason}.` }] : "changed" in came ? kept(came.changed.newer) : [], what);
      // Whatever the answer said, the stream brings this screen to the document its home has.
      for (const item of [...late, ...(then ? [then] : [])]) {
        home.says("canvas.changes", item);
        ahead.hears(item);
      }
      assert.deepEqual([store.revision, documentOf(store)], [ahead.revision, ahead.document], what);
      store.end();
    }
  });
}

// ── canvas_pointing ────────────────────────────────────────────

for (const { file, parts, surfaces } of picks.files) {
  test(`the parts a pick can name are those the home finds in ${file.split("/").at(-1)}`, () => {
    const read = inspectGlb(new Uint8Array(readFileSync(new URL(`../../../../${file}`, import.meta.url))), DESK, 16, EDGE);
    assert.ok("ok" in read, "refused" in read ? read.refused : "");
    const found = (read.ok.json.nodes ?? []).flatMap(({ mesh, name }, node_index) => (mesh === undefined ? [] : [{ node_index, ...(name === undefined || name === "" || [...name].length > 128 ? {} : { part_name: name }) }]));
    assert.deepEqual([found, read.ok.tags !== undefined], [parts, surfaces]);
  });
}

for (const { name, mesh, triangles, whole } of picks.tags) {
  test(`face tags are ${whole ? "taken whole" : "taken nowhere"}: ${name}`, () => {
    const count = (primitive: GltfPrimitive) => triangles[mesh.primitives.indexOf(primitive)] ?? assert.fail("a primitive of another mesh");
    assert.equal(readTags({ meshes: [mesh] }, count) !== undefined, whole);
  });
}

for (const { name, pointing: said } of picks.outcomes) {
  test(`what a person points at travels as the home reads it: ${name}`, () => {
    const { revision, nodes, ...more } = said;
    assert.deepEqual(pointing(revision, nodes, more), said);
  });
}

// ── canvas_layout ──────────────────────────────────────────────

/** The nodes and assets that `draws` leave, each node with the rectangle its home worked out, where that is told. */
function left(draws: readonly Op[][], rects: Record<NodeId, [number, number, number, number] | null> = {}, files: Files = {}): { revision: Revision; nodes: NodeView[]; assets: Asset[] } {
  const nodes = new Map<NodeId, NodeView>();
  const assets: Asset[] = [];
  const digest = (nth: number) => `sha256:${String(nth).padStart(64, "0")}`;
  for (const [batch, op] of draws.flatMap((ops, nth) => ops.map((op) => [nth + 1, op] as const))) {
    if ("add" in op) {
      const { node, is, at, name, align_to } = op.add;
      const rect = rects[node];
      nodes.set(node, { node, is, order: nodes.size, made: batch, changed: batch, by: WRITER, ...(at?.inside === undefined ? {} : { inside: at.inside }), ...(name === undefined ? {} : { name }), ...(align_to ? { align_to } : {}), ...(rect ? { rect: { x: rect[0], y: rect[1], w: rect[2], h: rect[3] } } : {}) });
    } else if ("set" in op && op.set.to === undefined && op.set.without === undefined) {
      const { rect: _worked, to: _to, without: _without, ...more } = op.set;
      nodes.set(more.node, { ...(nodes.get(more.node) as NodeView), ...more, changed: batch });
    } else if ("bring" in op) {
      const [width, height] = files[op.bring.file]?.picture ?? assert.fail(`${op.bring.file} is no picture`);
      assets.push({ asset: op.bring.asset, blob: digest(assets.length), media: "png", size: 1000, texture_bytes: Math.ceil((width * height * 16) / 3), width, height });
    } else assert.fail(`nothing here does ${JSON.stringify(op)}`);
  }
  return { revision: draws.length, nodes: [...nodes.values()], assets };
}

for (const { name, draws, rects, files } of layout.cases) {
  test(`every node is drawn at the rectangle its home worked out: ${name}`, async () => {
    const { revision, nodes, assets } = left(draws, rects, files);
    assert.deepEqual(nodes.map(({ node }) => node).sort(), Object.keys(rects).sort());
    const { made, elements } = await drawn(revision, nodes, assets);
    assert.deepEqual([...elements.keys()].sort(), standing(nodes).sort());
    for (const [node, element] of elements) {
      const { style } = element;
      const [x, y, w, h] = rects[node] as [number, number, number, number];
      assert.deepEqual([style.left, style.top, style.width, style.height], [`${x}px`, `${y}px`, `${w}px`, `${h}px`], node);
      // It stands in its container's own space, which is what its rectangle is of.
      assert.equal(holderOf(element), nodes.find((view) => view.node === node)?.inside, node);
    }
    /** Where a node is on the board, by the rectangles of the vector alone. */
    const placed = (node: NodeId): Placed | undefined => {
      const rect = rects[node];
      if (!rect) return undefined;
      const inside = nodes.find((view) => view.node === node)?.inside;
      const above = inside === undefined ? { x: 0, y: 0 } : placed(inside);
      return above && { x: above.x + rect[0], y: above.y + rect[1], w: rect[2], h: rect[3] };
    };
    for (const { node } of nodes) assert.deepEqual(made.store.place(node), placed(node), node);
    made.end?.();
  });
}

for (const { name, draws, ops: tried, came } of layout.not_done) {
  test(`what puts something where nothing can be leaves the canvas as it was, and its person is told: ${name}`, async () => {
    const { revision, nodes } = left(draws);
    const { home, store, notices } = await following(revision, nodes);
    const before = structuredClone(documentOf(store));
    const newer = "changed" in came ? came.changed.map(([node, what]): Newer => ({ node, what, revision, by: WRITER })) : [];
    home.answers["canvas.apply"] = "refused" in came ? declined(came.refused) : { changed: { revision, newer, more: 0 } };
    store.write(structuredClone(tried));
    await settle();
    assert.deepEqual([store.revision, documentOf(store)], [revision, before]);
    assert.deepEqual(notices, "refused" in came ? [{ says: `It was declined as ${came.refused}.` }] : kept(newer));
    assert.deepEqual(home.asked("canvas.apply"), [{ thread: THREAD, base: revision, ops: tried }]);
    store.end();
  });
}
