// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a person sees of a drawing as it comes, in this machine's Chrome: the
// first one on an empty canvas stands whole in sight with nothing pressed,
// and so does the next. A room is lit whatever its light leaves unsaid. And
// what they pick out is what the line above it acts on, whatever lies beside.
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
/** In the application: how far each scene stands within what of the stage nothing lies over. */
const standing = () => {
  const [stage, bar] = [".cv-stage", ".cv-bar"].map((one) => document.querySelector(one).getBoundingClientRect());
  return [...document.querySelectorAll('[data-node^="room_"]')].map((made) => {
    const { left, top, right, bottom } = made.getBoundingClientRect();
    return Math.min(left - bar.left, top - bar.bottom, stage.right - right, stage.bottom - bottom);
  });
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

  // Notes side by side, as one after the other is put beside the last. The line above each is wider than it is, and reaches over the next.
  const note = (id, x, y, more) => ({ ...node(id, { note: { text: id } }, { rect: { x, y, w: 200, h: 200 }, by: { person: ME, through: "hand" }, ...more }), made: 1, changed: 1 });
  const { page: board } = await opens([
    note("glue", 0, 0), note("plans", 232, 0),
    { ...node("tray", { box: { title: "Tray" } }, { rect: { x: 0, y: 260, w: 224, h: 260 } }), made: 1, changed: 1 }, note("nails", 12, 50, { inside: "tray" }), note("wood", 240, 260),
    ...[["a_box", { box: { title: "Shed" } }], ["a_text", { markdown: { text: "What we have." } }], ["a_table", { table: { columns: [{ key: "what", label: "What" }], rows: [{ key: "saw", cells: ["Saw"] }] } }]].flatMap(([id, is], nth) => [
      { ...node(id, is, { rect: { x: 520 + nth * 340, y: 0, w: 300, h: 300 } }), made: 1, changed: 1 }, { ...note(`on_${id}`, 610 + nth * 340, 90), rect: { x: 610 + nth * 340, y: 90, w: 120, h: 80 } },
    ]),
  ]);
  const noted = () => board.call(APP, () => [...document.querySelectorAll(".cv-note")].map((note) => note.dataset.node).sort());
  await until("the notes", async () => (await noted()).length === 7);
  const frame = await board.call(KERNEL, () => (({ x, y }) => ({ x, y }))(document.querySelector("iframe").getBoundingClientRect()));
  const middle = (selector) => board.call(APP, (selector) => (({ x, y, width, height }) => ({ x: x + width / 2, y: y + height / 2 }))(document.querySelector(selector).getBoundingClientRect()), selector);
  /** The mouse goes to each of these places, and presses at the last. */
  const presses = async (places) => {
    for (const { x, y } of places) await board.devtools("Input.dispatchMouseEvent", { type: "mouseMoved", x: frame.x + x, y: frame.y + y });
    const at = places.at(-1);
    for (const type of ["mousePressed", "mouseReleased"]) await board.devtools("Input.dispatchMouseEvent", { type, x: frame.x + at.x, y: frame.y + at.y, button: "left", clickCount: 1 });
  };
  const picked = () => board.call(APP, () => document.querySelector(".cv-picked")?.dataset.node);
  const picks = async (id) => {
    await presses([await middle(`[data-node="${id}"] > .cv-content`)]);
    await until(`${id} picked out`, async () => (await picked()) === id);
  };
  /** Presses *Remove* in the line above `id`, which lies above `next`, by way of `over`, and holds that `id` goes and nothing else. */
  const removes = async (id, next, over) => {
    const was = await noted();
    const key = await middle(`[data-node="${id}"] > .cv-strip > .cv-remove`);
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
    const { x, y } = await middle(`[data-node="${under}"]`);
    const to = await middle(`[data-node="${on}"]`);
    await presses([{ x, y: y + 80 }, { x: to.x, y: to.y + 60 }, { x: to.x, y: to.y + 40 }, to]);
    await until(`the note on ${what} picked out`, async () => (await picked()) === on);
  }
  step("a note that lies on a box, on a text or on a table is picked out by the mouse, which comes to it over that");

  for (const { troubles } of [page, board]) assert.deepEqual(troubles.filter((trouble) => !/favicon\.ico|focus-without-user-activation/.test(trouble)), [], "no error of Prism's own");
  console.log(`\n${passed} steps passed`);
}, 60_000);
