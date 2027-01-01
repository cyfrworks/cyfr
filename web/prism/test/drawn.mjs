// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a person sees of a drawing as it comes, in this machine's Chrome: the
// first one on an empty canvas stands whole in sight with nothing pressed,
// and so does the next. A room is lit whatever its light leaves unsaid. And
// what they pick out is what the line above it acts on, whatever lies beside.
// A drawing that they turned goes back by the button that lies in it.
//
//   node build.mjs && node test/drawn.mjs [folder for pictures]

import assert from "node:assert/strict";
import { writeFile } from "node:fs/promises";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

import { stubHome } from "../kernel/test/stub-home.ts";
import { ME } from "../kernel/test/stub-roster.ts";
import { browser, click, proof, until } from "./browser.mjs";
import { APP, person } from "./person.mjs";

const KERNEL = /^http:\/\/127\.0\.0\.1:\d+\/(login)?(#.*)?$/;
const folder = process.argv[2];
let passed = 0;
const step = (what) => console.log(`ok  ${++passed}  ${what}`);

const node = (node, is, more) => ({ node, is, order: 0, by: { person: ME, through: "aqua" }, ...more });
/** A room at `x` by `y` on the board, whose one light says no more than its `form`, as a model may leave it. */
const room = (form, x, y) => {
  const solid = (name, form, [x, y, z], [w, h, d], color) => node(`${id}_${name}`, { solid: { form, size: { x: w, y: h, z: d }, pose: { at: { x, y, z } }, material: { color } } }, { inside: id });
  const id = `room_${form}`;
  return [
    node(id, { scene: {} }, { rect: { x, y, w: 480, h: 300 } }),
    solid("floor", "cuboid", [0, -50_000, 0], [5_000_000, 100_000, 4_000_000], "#c8b08a"),
    solid("table", "cuboid", [0, 700_000, 0], [1_600_000, 100_000, 900_000], "#8a5a3a"),
    solid("lamp", "cone", [200_000, 1_000_000, 0], [400_000, 500_000, 400_000], "#d8a020"),
    node(`${id}_light`, { light: { form } }, { inside: id }),
  ];
};
/** In the application: what the picture of the scene `node` has on its floor, before the table: red, green and blue. Nothing until it is drawn. */
const floorOf = (node) => {
  const poster = document.querySelector(`[data-node="${node}"] canvas.cv-poster`);
  if (!poster?.width || !poster.height) return undefined;
  const ink = poster.getContext("2d");
  if (ink.getImageData(4, 4, 1, 1).data[3] !== 255) return undefined;
  return [...ink.getImageData(Math.round(poster.width * 0.5), Math.round(poster.height * 0.72), 1, 1).data.subarray(0, 3)];
};
/** In the application: the picture that the scene `node` has now. */
const pictureOf = (node) => document.querySelector(`[data-node="${node}"] canvas.cv-poster`).toDataURL();
/** In the application: how far each scene stands within what of the stage nothing lies over. */
const standing = () => {
  const [stage, bar] = [".cv-stage", ".cv-bar"].map((one) => document.querySelector(one).getBoundingClientRect());
  return [...document.querySelectorAll('[data-node^="room_"]')].map((made) => {
    const { left, top, right, bottom } = made.getBoundingClientRect();
    return Math.min(left - bar.left, top - bar.bottom, stage.right - right, stage.bottom - bottom);
  });
};

/** Where the middle of the application's `selector` is in the window of `page`. */
const middle = async (page, selector) => {
  const frame = await page.call(KERNEL, () => (({ x, y }) => ({ x, y }))(document.querySelector("iframe").getBoundingClientRect()));
  const to = await page.call(APP, (selector) => (({ x, y, width, height }) => ({ x: x + width / 2, y: y + height / 2 }))(document.querySelector(selector).getBoundingClientRect()), selector);
  return { x: frame.x + to.x, y: frame.y + to.y };
};

await proof(async (keep) => {
  /** A CYFR on whose canvas are `nodes`, and its person at it. */
  const opens = async (nodes) => {
    const home = keep(await stubHome({ dist: fileURLToPath(new URL("../dist", import.meta.url)) }));
    home.canvas = { revision: 1, nodes, assets: [] };
    const page = keep(await browser({ flags: ["--enable-unsafe-swiftshader"] }));
    // The kernel's sockets are kept, for what a home says over one that the stub does not.
    await page.devtools("Page.addScriptToEvaluateOnNewDocument", { source: "globalThis.sockets = []; globalThis.WebSocket = class extends WebSocket { constructor(...given) { super(...given); sockets.push(this); } };" });
    await page.resize(1280, 860);
    await page.goto(`${home.origin}/login`);
    await page.waitFor(KERNEL, "the sign-in button", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
    await page.call(KERNEL, click, "button", "Sign in");
    await person(page, KERNEL).sign();
    return { home, page };
  };
  const { home, page } = await opens([]);
  const { id } = JSON.parse(await until("the canvas being followed", async () => home.heard.findLast((text) => text.includes('"canvas.changes"'))));
  // Nothing lies on it yet: the thread has the whole width, and what their Aqua draws brings the canvas.
  await page.waitFor(APP, "a thread without a canvas", () => document.querySelector(".canvas-way")?.checkVisibility() === true && document.querySelector(".cv-stage")?.checkVisibility() === false);

  let revision = 1;
  /** Their Aqua draws `nodes`, which come in one batch. */
  const draws = async (nodes) => {
    revision++;
    const batch = { revision, by: { person: ME, through: "aqua" }, at: Date.now(), nodes: nodes.map((one) => ({ ...one, made: revision, changed: revision })), gone: [], assets: [] };
    await page.call(KERNEL, (text) => void sockets.at(-1).dispatchEvent(new MessageEvent("message", { data: text })), JSON.stringify({ t: "ev", id, seq: revision, data: { batch } }));
  };
  const shoot = async (name) => folder && writeFile(join(folder, `${name}.png`), await page.screenshot());
  const isLit = async (form) => {
    const [r, g, b] = await until(`the room lit by a ${form}`, () => page.call(APP, floorOf, `room_${form}`));
    // The floor is of the colour of wood, with nothing of the sky's behind it.
    assert.ok(r > 90 && r > g && g > b, `the floor under a ${form} that says nothing more is seen: ${[r, g, b]}`);
  };

  await draws(room("sun", 0, 0));
  await until("the room", () => page.call(APP, floorOf, "room_sun"));
  await shoot("first");
  const [first] = await page.call(APP, standing);
  assert.ok(first >= 0, `the first drawing hangs out of sight by ${-first} pixels`);
  step("the first drawing on an empty canvas stands whole in sight, with nothing pressed");
  await isLit("sun");
  step("a room is lit by a sun that says no more than that it is one");

  await draws([...room("sky", 520, 0), ...room("point", 0, 340), ...room("spot", 520, 340)]);
  for (const form of ["sky", "point", "spot"]) await isLit(form);
  await shoot("four");
  const all = await page.call(APP, standing);
  assert.ok(all.length === 4 && all.every((within) => within >= 0), `what comes after it hangs out of sight: ${all}`);
  step("what is drawn beside it is in sight too, lit by a sky, a point and a spot that say as little");

  // Their hand is on the drawing itself: what they press in it is seen by what is drawn.
  const [scene, everything] = ['[data-node="room_sun"] .cv-content', '[data-node="room_sun"] .cv-views button'];
  assert.equal(await page.call(APP, (key) => document.querySelector(key).textContent, everything), "Everything");
  const whole = await page.call(APP, pictureOf, "room_sun");
  const mouse = (type, { x, y }) => page.devtools("Input.dispatchMouseEvent", { type, x, y, button: "left", buttons: type === "mouseReleased" ? 0 : 1, clickCount: 1 });
  const finger = (type, at) => page.devtools("Input.dispatchTouchEvent", { type, touchPoints: type === "touchEnd" ? [] : [at] });
  const key = async (key, code) => {
    for (const type of ["keyDown", "keyUp"]) await page.devtools("Input.dispatchKeyEvent", { type, key, code: key, windowsVirtualKeyCode: code, ...(key === "Enter" && type === "keyDown" ? { text: "\r" } : {}) });
  };
  /** Goes down at `from`, to the right by `by`, and up again there once it has come to rest: after a flick the browser takes the next tap to end that, and for no press. */
  const strokes = async (hand, [down, moves, up], from, by) => {
    await hand(down, from);
    for (let gone = 20; gone <= by; gone += 20) await hand(moves, { x: from.x + gone, y: from.y });
    await new Promise((resolve) => setTimeout(resolve, 100));
    await hand(up, { x: from.x + by, y: from.y });
  };
  const [MOUSE, FINGER] = [["mousePressed", "mouseMoved", "mouseReleased"], ["touchStart", "touchMove", "touchEnd"]];
  await page.devtools("Emulation.setTouchEmulationEnabled", { enabled: true });
  // Each frame says that it came 16 ms after the last: a computer that is slow while they turn it is shown a still picture, with Try again in the place of Everything.
  await page.call(APP, () => {
    const asks = requestAnimationFrame;
    let [last, now] = [0, performance.now()];
    globalThis.requestAnimationFrame = (then) => asks((at) => {
      if (at !== last) [last, now] = [at, now + 16];
      then(now);
    });
  });
  for (const [by, turns, presses] of [
    ["the mouse", async () => strokes(mouse, MOUSE, await middle(page, scene), 60), async () => strokes(mouse, MOUSE, await middle(page, everything), 0)],
    ["a finger", async () => strokes(finger, FINGER, await middle(page, scene), 60), async () => strokes(finger, FINGER, await middle(page, everything), 0)],
    ["the keys", () => key("ArrowRight", 39), async () => (await key("Tab", 9), await key("Enter", 13))],
  ]) {
    await turns();
    await until(`the room turned by ${by}`, async () => (await page.call(APP, pictureOf, "room_sun")) !== whole);
    await shoot(`turned by ${by}`);
    await presses();
    await until(`all of the room again, by ${by}`, async () => (await page.call(APP, pictureOf, "room_sun")) === whole);
  }
  step("a drawing that was turned is whole in sight again by its Everything, pressed with the mouse, a finger and the keys");

  // Notes side by side, as one after the other is put beside the last. The line above each is wider than it is, and reaches over the next.
  const note = (id, x, y, more) => ({ ...node(id, { note: { text: id } }, { rect: { x, y, w: 200, h: 200 }, by: { person: ME, through: "hand" }, ...more }), made: 1, changed: 1 });
  const opened = await opens([
    note("glue", 0, 0), note("plans", 232, 0),
    { ...node("tray", { box: { title: "Tray" } }, { rect: { x: 0, y: 260, w: 224, h: 260 } }), made: 1, changed: 1 }, note("nails", 12, 50, { inside: "tray" }), note("wood", 240, 260),
    ...[["a_box", { box: { title: "Shed" } }], ["a_text", { markdown: { text: "What we have." } }], ["a_table", { table: { columns: [{ key: "what", label: "What" }], rows: [{ key: "saw", cells: ["Saw"] }] } }]].flatMap(([id, is], nth) => [
      { ...node(id, is, { rect: { x: 520 + nth * 340, y: 0, w: 300, h: 300 } }), made: 1, changed: 1 }, { ...note(`on_${id}`, 610 + nth * 340, 90), rect: { x: 610 + nth * 340, y: 90, w: 120, h: 80 } },
    ]),
    // The line of what their Aqua drew is longer: it breaks, and what it has at its end stands above its beginning.
    note("early", 0, 600), note("fine", 232, 600, { by: { person: ME, through: "aqua" } }),
    { ...node("shelf", { box: { title: "Shelf" } }, { rect: { x: 520, y: 600, w: 420, h: 260 } }), made: 1, changed: 1 }, { ...note("hook", 0, 0, { inside: "shelf" }), rect: { x: 20, y: 50, w: 180, h: 70 } },
    { ...node("lamp", { toggle: { label: "Lamp", on: true } }, { rect: { x: 20, y: 180, w: 200, h: 50 }, inside: "shelf", face: `sha256:${"ab".repeat(32)}`, acted: { last: 1, people: 1 } }), made: 1, changed: 1 },
    { ...note("free", 0, 0), rect: { x: 1100, y: 640, w: 120, h: 80 } },
    // Newer and larger than the tray, and right beside it.
    { ...node("zone", { markdown: { text: "What comes next." } }, { rect: { x: -240, y: 260, w: 224, h: 300 } }), made: 1, changed: 1 },
  ]);
  const { home: its, page: board } = opened;
  const noted = () => board.call(APP, () => [...document.querySelectorAll(".cv-note")].map((note) => note.dataset.node).sort());
  await until("the notes", async () => (await noted()).length === 11);
  const frame = await board.call(KERNEL, () => (({ x, y }) => ({ x, y }))(document.querySelector("iframe").getBoundingClientRect()));
  const centre = (selector) => board.call(APP, (selector) => (({ x, y, width, height }) => ({ x: x + width / 2, y: y + height / 2 }))(document.querySelector(selector).getBoundingClientRect()), selector);
  /** The mouse goes to each of these places, and presses at the last. */
  const presses = async (places) => {
    for (const { x, y } of places) await board.devtools("Input.dispatchMouseEvent", { type: "mouseMoved", x: frame.x + x, y: frame.y + y });
    const at = places.at(-1);
    for (const type of ["mousePressed", "mouseReleased"]) await board.devtools("Input.dispatchMouseEvent", { type, x: frame.x + at.x, y: frame.y + at.y, button: "left", clickCount: 1 });
  };
  /** The mouse takes hold of what is at `from`, and lets go of it `by` further on. */
  const drags = async (from, by) => {
    const [x, y] = [frame.x + from.x, frame.y + from.y];
    await board.devtools("Input.dispatchMouseEvent", { type: "mouseMoved", x, y });
    await board.devtools("Input.dispatchMouseEvent", { type: "mousePressed", x, y, button: "left", buttons: 1, clickCount: 1 });
    for (const part of [0.3, 0.7, 1]) await board.devtools("Input.dispatchMouseEvent", { type: "mouseMoved", x: x + by.x * part, y: y + by.y * part, button: "left", buttons: 1 });
    await board.devtools("Input.dispatchMouseEvent", { type: "mouseReleased", x: x + by.x, y: y + by.y, button: "left", clickCount: 1 });
  };
  const picked = () => board.call(APP, () => document.querySelector(".cv-picked")?.dataset.node);
  const picks = async (id) => {
    await presses([await centre(`[data-node="${id}"] > .cv-content`)]);
    await until(`${id} picked out`, async () => (await picked()) === id);
  };
  /** Presses *Remove* in the line above `id`, which lies above `next`, by way of `over`, and holds that `id` goes and nothing else. */
  const removes = async (id, next, over) => {
    const was = await noted();
    const key = await centre(`[data-node="${id}"] > .cv-strip > .cv-remove`);
    assert.ok(key.x > (await board.call(APP, (next) => document.querySelector(`[data-node="${next}"]`).getBoundingClientRect().left, next)), `the Remove of ${id} is above ${next}`);
    await presses([...over(key), key]);
    await until(`${id} gone`, async () => (await noted()).length < was.length);
    assert.deepEqual(await noted(), was.filter((one) => one !== id), `${id} is gone, and nothing beside it`);
  };
  const fromBelow = ({ x, y }) => [48, 24, 12].map((below) => ({ x, y: y + below }));
  await picks("glue");
  await removes("glue", "plans", fromBelow);
  step("Remove takes away the note that is picked out, though they come to it over the one beside it");
  await picks("nails");
  await removes("nails", "wood", fromBelow);
  step("and so it does of a note in a box, over the one beside the box");
  // A note lies on something large: to come to it the mouse goes over that first.
  for (const [under, what] of [["a_box", "a box"], ["a_text", "a text"], ["a_table", "a table"]]) {
    const on = `on_${under}`;
    const { x, y } = await centre(`[data-node="${under}"]`);
    const to = await centre(`[data-node="${on}"]`);
    await presses([{ x, y: y + 80 }, { x: to.x, y: to.y + 60 }, { x: to.x, y: to.y + 40 }, to]);
    await until(`the note on ${what} picked out`, async () => (await picked()) === on);
  }
  step("a note that lies on a box, on a text or on a table is picked out by the mouse, which comes to it over that");

  // Nothing is picked out. The hand rests on a note, sees its Remove, and goes there straight, over the next note.
  await board.devtools("Input.dispatchMouseEvent", { type: "mouseMoved", x: frame.x + 900, y: frame.y + 560 });
  await presses([await board.call(APP, () => (({ right, bottom }) => ({ x: right - 20, y: bottom - 20 }))(document.querySelector(".cv-stage").getBoundingClientRect()))]);
  await until("nothing picked out", async () => (await picked()) === undefined);
  const rested = await centre('[data-node="early"] > .cv-content');
  await board.devtools("Input.dispatchMouseEvent", { type: "mouseMoved", x: frame.x + rested.x, y: frame.y + rested.y });
  await until("its line over the next one's", () => board.call(APP, () => getComputedStyle(document.querySelector('[data-node="early"] > .cv-strip')).zIndex === "2"));
  await removes("early", "fine", (key) => [0.25, 0.5, 0.75, 0.9].map((part) => ({ x: rested.x + (key.x - rested.x) * part, y: rested.y + (key.y - rested.y) * part })));
  step("with nothing picked out, Remove is that of the note the hand came from, straight over the next one");

  // A line that is always there is met in its place, also while something else in the box is picked out.
  await picks("hook");
  const line = await board.call(APP, () => (({ x, top, width, height }) => ({ x: x + width * 0.3, y: top - height * 0.25 }))(document.querySelector('[data-node="lamp"]').getBoundingClientRect()));
  await board.devtools("Input.dispatchMouseEvent", { type: "mouseMoved", x: frame.x + line.x, y: frame.y + line.y });
  // Longer than an order stays after the mouse went on.
  await new Promise((over) => setTimeout(over, 600));
  assert.deepEqual([await board.call(APP, (x, y) => document.elementFromPoint(x, y)?.closest("[data-node]")?.dataset.node, line.x, line.y), await picked()], ["lamp", "hook"]);
  step("the line of a control in a box is met while something else in the box is picked out");

  // The note is older than the box it is brought onto, which would lie over it once something else is picked out.
  const written = () => its.heard.map((text) => JSON.parse(text)).filter(({ op }) => op === "canvas.apply").map(({ args }) => args.ops);
  const [held, onto] = [await centre('[data-node="free"]'), await centre('[data-node="tray"]')];
  let had = written().length;
  // What the home says is heard only after the next two presses: a home may be far away.
  await board.call(KERNEL, () => {
    const [socket, late] = [sockets.at(-1), []];
    const hears = socket.onmessage;
    socket.onmessage = (event) => void late.push(event);
    globalThis.hearsAll = () => ((socket.onmessage = hears), late.splice(0).forEach((event) => hears.call(socket, event)));
  });
  await drags(held, { x: onto.x - held.x, y: onto.y - held.y });
  await until("the drag at the home", () => written().length > had);
  assert.deepEqual([written().length - had, written().at(-1).map((op) => Object.keys(op)[0]), written().at(-1)[1].place], [1, ["set", "place"], { node: "free", at: { after: "tray" } }], "where it stands and what it lies over are one change");
  await picks("wood");
  await picks("free");
  const order = () => board.call(APP, () => [...document.querySelectorAll(".cv-plane > [data-node]")].map((made) => made.dataset.node).filter((id) => ["free", "tray"].includes(id)));
  assert.deepEqual(await order(), ["tray", "free"], "before the home has said so");
  await board.call(KERNEL, () => hearsAll());
  // The box is taken by its edge and moved a little, into what is beside it: what lies on it still does.
  had = written().length;
  const edge = await board.call(APP, () => (({ x, bottom }) => ({ x: x + 12, y: bottom - 12 }))(document.querySelector('[data-node="tray"]').getBoundingClientRect()));
  await drags(edge, { x: -14, y: 4 });
  await until("the box's drag at the home", () => written().length > had);
  const [tray, zone] = await board.call(APP, () => ["tray", "zone"].map((id) => (({ left, right }) => ({ left, right }))(document.querySelector(`[data-node="${id}"]`).getBoundingClientRect())));
  assert.ok(tray.left < zone.right, "the box reaches into what is beside it");
  assert.deepEqual(written().at(-1).map((op) => Object.keys(op)[0]), ["set"], "the box comes over nothing");
  await picks("wood");
  await picks("free");
  // One Undo for each drag: the note is back where it was, and under the box in the board's order.
  assert.deepEqual(await order(), ["tray", "free"]);
  const back = async (what, is) => {
    await board.call(APP, () => [...document.querySelectorAll("button")].find((made) => made.textContent.trim() === "Undo").click());
    await until(what, is);
  };
  await back("the box back", async () => Math.abs((await centre('[data-node="tray"]')).x - onto.x) < 1);
  await back("the note back", async () => Math.abs((await centre('[data-node="free"]')).x - held.x) < 1);
  assert.deepEqual(await order(), ["free", "tray"]);
  step("a note that is brought onto a newer box stays in reach, also as the box is moved, and one Undo takes that back");

  for (const { troubles } of [page, board]) assert.deepEqual(troubles.filter((trouble) => !/favicon\.ico|focus-without-user-activation/.test(trouble)), [], "no error of Prism's own");
  console.log(`\n${passed} steps passed`);
}, 60_000);
