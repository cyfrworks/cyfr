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
  await page.waitFor(APP, "the empty canvas", () => document.querySelector(".cv-stage")?.checkVisibility());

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

  // Notes in a row, as one after the other is put beside the last. The line above each is wider than it is, and reaches over the next.
  const NOTES = ["Order the glue", "Bring the plans", "Call the mill"];
  const { page: board } = await opens(NOTES.map((text, nth) => ({ ...node(`note_${nth}`, { note: { text } }, { rect: { x: nth * 232, y: 0, w: 200, h: 200 }, by: { person: ME, through: "hand" } }), made: 1, changed: 1 })));
  const noted = () => board.call(APP, () => [...document.querySelectorAll(".cv-note .cv-text")].map((note) => note.textContent).sort());
  await board.waitFor(APP, "the notes", (many) => document.querySelectorAll(".cv-note").length === many, NOTES.length);
  /** Presses the middle of `selector`, which they come to from below, as from the item under it. */
  const presses = async (selector) => {
    const to = await middle(board, selector);
    for (const below of [48, 24, 12, 0]) await board.devtools("Input.dispatchMouseEvent", { type: "mouseMoved", x: to.x, y: to.y + below });
    await board.press(to.x, to.y);
  };
  await presses('[data-node="note_0"]');
  await board.waitFor(APP, "the first note picked out", () => document.querySelector(".cv-picked")?.dataset.node === "note_0");
  const beside = await board.call(APP, () => {
    const [key, next] = [".cv-picked .cv-remove", '[data-node="note_1"]'].map((one) => document.querySelector(one).getBoundingClientRect());
    return (key.left + key.right) / 2 > next.left;
  });
  assert.ok(beside, "its Remove is above the note beside it");
  await presses(".cv-picked .cv-remove");
  await until("one note less", async () => (await noted()).length === 2);
  assert.deepEqual(await noted(), ["Bring the plans", "Call the mill"], "the one that was picked out is gone, and not the one beside it");
  step("Remove takes away the note that is picked out, though they come to it over the one beside it");

  for (const { troubles } of [page, board]) assert.deepEqual(troubles.filter((trouble) => !/favicon\.ico|focus-without-user-activation/.test(trouble)), [], "no error of Prism's own");
  console.log(`\n${passed} steps passed`);
}, 60_000);
