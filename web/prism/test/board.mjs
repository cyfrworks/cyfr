// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The board of a thread in this machine's Chrome, under a mouse that goes
// from place to place as a hand moves it: what is dragged and by what, when
// words are selected instead, what stays a control's own, where a new note
// comes to stand, and what "Fit" shows.
//
//   node build.mjs && node test/board.mjs

import assert from "node:assert/strict";
import { fileURLToPath } from "node:url";

import { stubHome } from "../kernel/test/stub-home.ts";
import { ME } from "../kernel/test/stub-roster.ts";
import { browser, click, proof, until } from "./browser.mjs";
import { APP, person } from "./person.mjs";

const KERNEL = /^http:\/\/127\.0\.0\.1:\d+\/(login)?(#.*)?$/;
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
let passed = 0;
const step = (what) => console.log(`ok  ${++passed}  ${what}`);

const node = (node, is, x, y, w, h, more = {}) => ({ node, is, order: 0, made: 1, changed: 1, by: { person: ME, through: "hand" }, rect: { x, y, w, h }, ...more });
const face = `sha256:${"ab".repeat(32)}`;
const NODES = [
  node("todo", { note: { text: "Order the rooms by Friday" } }, 0, 0, 200, 200),
  // The line above it is far wider than it is.
  node("slim", { note: { text: "Glue" } }, 560, 20, 60, 160),
  node("plan", { markdown: { text: "Measure the boards, then saw." } }, 240, 0, 280, 80),
  node("costs", { table: { columns: [{ key: "item", label: "Item" }, { key: "eur", label: "EUR", holds: "figure" }], rows: [{ key: "wood", cells: ["Wood", "12.50"] }, { key: "glue", cells: ["Glue", "3.99"] }] } }, 240, 140, 280, 160),
  node("lunch", { form: { title: "Lunch", fields: [{ key: "dish", label: "Dish", asks: "words" }] } }, 0, 240, 200, 180, { face }),
  node("width", { slider: { label: "Width", least: 0, most: 100, value: 20, tells: true } }, 240, 340, 280, 80, { face, acted: { last: 1, people: 1 } }),
  // At the right edge of it all, with a line above it that is wider than it is.
  node("again", { button: { label: "Again" } }, 560, -120, 120, 44, { face, acted: { last: 1, people: 1 } }),
  node("height", { slider: { label: "Height", least: 0, most: 100, value: 20 } }, 240, 436, 280, 80, { face, acted: { last: 1, people: 1 } }),
];

/** In the application: the middle of the first `selector`, or a place within it, on the page's window. */
const placeOf = (selector, across = 0.5, down = 0.5) => {
  const { x, y, width, height } = document.querySelector(selector).getBoundingClientRect();
  const frame = window.frameElement?.getBoundingClientRect();
  return { x: x + width * across + (frame?.x ?? 0), y: y + height * down + (frame?.y ?? 0) };
};
const of = (id, part = "") => `[data-node="${id}"]${part}`;

await proof(async (keep) => {
  const home = keep(await stubHome({ dist: fileURLToPath(new URL("../dist", import.meta.url)) }));
  home.canvas = { revision: 1, nodes: NODES, assets: [] };
  const page = keep(await browser());
  await page.resize(1280, 860);
  await page.goto(`${home.origin}/login`);
  await page.waitFor(KERNEL, "the sign-in button", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
  await page.call(KERNEL, click, "button", "Sign in");
  await person(page, KERNEL).sign();
  await page.waitFor(APP, "the board", () => document.querySelector(".cv-note") !== null);

  // The application's frame begins under the kernel's bar: the mouse is the whole window's.
  const frame = await page.call(KERNEL, () => {
    const { x, y } = document.querySelector("iframe").getBoundingClientRect();
    return { x, y };
  });
  const place = async (...at) => {
    const { x, y } = await page.call(APP, placeOf, ...at);
    return { x: x + frame.x, y: y + frame.y };
  };
  let mouse = { x: 640, y: 700 };
  let held = 0;
  const send = (type, more = {}) => page.devtools("Input.dispatchMouseEvent", { type, ...mouse, button: held ? "left" : "none", buttons: held, ...more });
  /** Goes to a place as a hand does: `by` pixels at a time, from one whole pixel to another, as every mouse stands on one. `each` is asked after every step. */
  const goes = async (place, each, by = 3) => {
    const [from, to] = [mouse, { x: Math.round(place.x), y: Math.round(place.y) }];
    const steps = Math.max(1, Math.ceil(Math.hypot(to.x - from.x, to.y - from.y) / by));
    for (let nth = 1; nth <= steps; nth++) {
      mouse = { x: Math.round(from.x + ((to.x - from.x) * nth) / steps), y: Math.round(from.y + ((to.y - from.y) * nth) / steps) };
      await send("mouseMoved");
      await each?.();
    }
  };
  const presses = async (clickCount = 1) => ((held = 1), await send("mousePressed", { button: "left", clickCount }));
  const lets = async (clickCount = 1) => ((held = 0), await send("mouseReleased", { button: "left", clickCount }));
  const clicks = async (clickCount) => (await presses(clickCount), await lets(clickCount));
  const drags = async (from, by) => {
    await goes(from);
    await presses();
    await goes({ x: mouse.x + by.x, y: mouse.y + by.y });
    await lets();
  };
  /** What the home was asked to write, and what was done with a control. */
  const asked = (op) => home.heard.map((text) => JSON.parse(text)).filter((frame) => frame.op === op).map(({ args }) => args);
  const written = () => asked("canvas.apply").length;
  const zoom = await page.call(APP, () => new DOMMatrix(getComputedStyle(document.querySelector(".cv-plane")).transform).a);
  /** Where the home was last told that a node stands: as far from where it stood as the mouse went. */
  const stands = async (id, was, by, how) => {
    const { set } = (await until(`the drag of ${id} at the home, ${how}`, () => asked("canvas.apply").at(-1)?.ops.length === 1 && asked("canvas.apply").at(-1))).ops[0];
    assert.equal(set.node, id, how);
    for (const side of ["x", "y"]) assert.ok(Math.abs(set.rect[side] - was[side] - by[side] / zoom) <= 1, `${how}: ${JSON.stringify(set.rect)} from ${JSON.stringify(was)}`);
    return set.rect;
  };
  const selected = () => page.call(APP, () => getSelection().toString());

  // The bar is one line at this width, beside the messages and with them over the board, and holds all it has: in a thread of one's own nobody can follow, so there is no key for that.
  const beside = () => page.call(APP, () => document.querySelector('[aria-label="Keep beside the canvas"]').click());
  const bar = () => page.call(APP, () => {
    const seen = (part) => part.checkVisibility() && part.getBoundingClientRect().width > 0;
    const parts = [...document.querySelectorAll(".cv-bar > :not(:empty), .cv-bar > .outline-toggle")].filter(seen);
    return { lines: new Set(parts.map((part) => part.getBoundingClientRect()).map(({ top, height }) => Math.round(top + height / 2))).size, name: document.querySelector(".cv-name").textContent, more: seen(document.querySelector(".cv-more")), last: parts.at(-1).className, zoom: [...document.querySelectorAll('.cv-bar > [aria-label="Zoom in"]')].filter(seen).length, follow: seen(document.querySelector(".cv-follow")) };
  });
  const whole = { lines: 1, name: "Canvas", more: false, last: "outline-toggle", zoom: 1, follow: false };
  assert.deepEqual(await bar(), whole, "beside the messages");
  await beside();
  assert.deepEqual(await bar(), whole, "with the messages over it");
  await beside();
  // A narrower window has no room for all of it in one line: the board's scale, Fit with it, stands in a menu at the bar's far end, which says what it holds and has the sign of a menu.
  await page.resize(1000, 860);
  await page.waitFor(APP, "the menu in a narrower window", () => document.querySelector(".cv-more").checkVisibility());
  assert.deepEqual(await bar(), { lines: 1, name: "Canvas", more: true, last: "cv-more", zoom: 0, follow: false }, "1000 wide");
  assert.deepEqual(await page.call(APP, () => [document.querySelector(".cv-more > summary").title, document.querySelector(".cv-more > summary").textContent, document.querySelector(".cv-more > summary svg") !== null]), ["Zoom", "More", true]);
  await page.call(APP, () => document.querySelector(".cv-more > summary").click());
  const before = await page.call(APP, () => document.querySelector(".cv-zoom").textContent);
  assert.deepEqual(await page.call(APP, () => [...document.querySelectorAll(".cv-more .form-panel > *")].filter((part) => part.checkVisibility()).map((part) => part.getAttribute("aria-label") ?? part.textContent)), ["Zoom out", before, "Zoom in", "Fit"]);
  await page.call(APP, () => document.querySelector('.cv-more [aria-label="Zoom in"]').click());
  await page.waitFor(APP, "the board larger", (before) => document.querySelector(".cv-zoom").textContent !== before, before);
  await page.call(APP, () => document.querySelector('.cv-more [aria-label="Zoom out"]').click());
  await page.waitFor(APP, "the board as it was", (before) => document.querySelector(".cv-zoom").textContent === before, before);
  await page.call(APP, () => document.querySelector(".cv-more > summary").click());
  // The keyboard at the menu as a wider window gives the keys back is at the first of them, and at a key as a narrower one takes it, at the menu.
  const focused = () => page.call(APP, () => document.activeElement?.getAttribute("aria-label") ?? document.activeElement?.textContent);
  await page.call(APP, () => document.querySelector(".cv-more > summary").focus());
  await page.resize(1280, 860);
  await page.waitFor(APP, "the whole bar again", () => !document.querySelector(".cv-more").checkVisibility());
  assert.deepEqual([await bar(), await focused()], [whole, "Zoom out"]);
  await page.resize(1000, 860);
  await page.waitFor(APP, "the menu again", () => document.querySelector(".cv-more").checkVisibility());
  assert.equal(await focused(), "More");
  await page.resize(1280, 860);
  await page.waitFor(APP, "the whole bar once more", () => !document.querySelector(".cv-more").checkVisibility());
  step("the board's bar is one line at 1280 wide with all it holds, and a narrower window puts the board's scale in a menu at its far end");

  // From the middle of a note over the gap to the line above it, which is there all the way, and by that line.
  await goes(await place(of("todo")));
  const line = await place(of("todo", " > .cv-strip"), 0.3);
  const seen = [];
  await goes(line, async () => seen.push(await page.call(APP, (id) => {
    const { opacity, pointerEvents } = getComputedStyle(document.querySelector(`[data-node="${id}"] > .cv-strip`));
    return document.querySelector(`[data-node="${id}"]`).matches(":hover") && opacity !== "0" && pointerEvents !== "none";
  }, "todo")));
  assert.ok(seen.length > 10 && seen.every(Boolean), `the line is there at each of ${seen.length} steps: ${seen}`);
  await drags(line, { x: -30, y: 24 });
  let at = await stands("todo", { x: 0, y: 0 }, { x: -30, y: 24 }, "by the line above it");
  assert.equal(await selected(), "");
  // The line is wider than the note: straight to its far end the mouse goes past the note's corner, and is on the line all the same.
  // It waits 0.4 s for whoever is beside both on the way. A busy machine may take longer over that, and goes it again.
  await until("the mouse on the line's end", async () => {
    await goes({ x: 1240, y: 830 }, undefined, 20);
    await goes(await place(of("slim")), undefined, 20);
    const end = await place(of("slim", " > .cv-strip"), 0.96);
    assert.ok(end.x > (await place(of("slim"), 1)).x + 60, "the line ends beside the note");
    await goes(end, undefined, 12);
    return page.call(APP, () => document.querySelector('[data-node="slim"] > .cv-strip').matches(":hover"));
  });
  step("the mouse goes from a note over the gap to the line above it, and drags the note by it");

  // By its words, twice in a row: it was moved, and not pressed, so its words still move it.
  for (const by of [{ x: 40, y: -20 }, { x: -24, y: 30 }]) {
    const had = written();
    await drags(await place(of("todo", " .cv-text"), 0.4), by);
    await until("the drag at the home", () => written() === had + 1);
    at = await stands("todo", at, by, "by its words");
    assert.equal(await selected(), "", "no word is selected by a drag");
  }
  step("a note is dragged by its words, and again by its words");

  // Clicked, it is picked out, and its very words still move it: once the click is long over, and at once, which a browser takes for the second click of two.
  for (const [how, nth, by] of [["once it was clicked", 1, { x: 44, y: 12 }], ["at once after a click", 2, { x: -36, y: -16 }]]) {
    const had = written();
    await goes(await place(of("todo", " .cv-text"), 0.4));
    await clicks();
    await page.waitFor(APP, "the note picked out", () => document.querySelector('[data-node="todo"].cv-picked') !== null);
    const from = mouse;
    await presses(nth);
    await goes({ x: from.x + by.x, y: from.y + by.y });
    await lets(nth);
    await until(`the drag at the home, ${how}`, () => written() === had + 1);
    at = await stands("todo", at, by, how);
    assert.equal(await selected(), "", `no word is selected ${how}`);
  }
  step("a note that was clicked is dragged by its words too");

  // The keyboard is the board's after a drag, as after any press on it: the arrows pan it.
  const looks = () => page.call(APP, () => new DOMMatrix(getComputedStyle(document.querySelector(".cv-plane")).transform).e);
  const key = async (key) => {
    for (const type of ["keyDown", "keyUp"]) await page.devtools("Input.dispatchKeyEvent", { type, key, code: key, windowsVirtualKeyCode: { ArrowLeft: 37, ArrowRight: 39 }[key] });
  };
  const stood = await looks();
  await key("ArrowLeft");
  assert.ok(Math.abs((await looks()) - stood - 64) < 1, "the board went by a step");
  await key("ArrowRight");
  step("the arrow keys pan the board once something was dragged on it");

  // A double click selects all its words, a drag then selects some of them, wherever in a word it begins, they are copied, and nothing moves.
  let had = written();
  await goes(await place(of("todo", " .cv-text")));
  await clicks(1);
  await clicks(2);
  await page.waitFor(APP, "all its words selected", () => getSelection().toString().trim() === "Order the rooms by Friday");
  const across = await page.call(APP, () => {
    const words = document.createRange();
    words.selectNodeContents(document.querySelector('[data-node="todo"] .cv-text'));
    const [first] = words.getClientRects();
    return { x: first.x, y: first.y + first.height / 2, width: first.width };
  });
  // Each a moment after the one before: at once it were the third click of three.
  let chosen;
  for (const from of [14, 34, across.width / 2]) {
    await sleep(600);
    await drags({ x: frame.x + across.x + from, y: frame.y + across.y }, { x: 34, y: 0 });
    chosen = await selected();
    assert.ok(chosen.length > 1 && chosen.length < 12 && "Order the rooms by Friday".includes(chosen), `"${chosen}" is selected from ${from}`);
  }
  await page.call(APP, () => document.addEventListener("copy", () => void (globalThis.copied = getSelection().toString()), { once: true }));
  await page.devtools("Input.dispatchKeyEvent", { type: "keyDown", key: "c", code: "KeyC", windowsVirtualKeyCode: 67, modifiers: 2, commands: ["copy"] });
  await page.devtools("Input.dispatchKeyEvent", { type: "keyUp", key: "c", code: "KeyC", windowsVirtualKeyCode: 67, modifiers: 2 });
  assert.equal(await page.call(APP, () => globalThis.copied), chosen);
  assert.equal(written(), had, "nothing was moved");
  // Clicked once more, its words move it again.
  await sleep(600);
  await clicks();
  await drags(await place(of("todo", " .cv-text"), 0.4), { x: 20, y: 20 });
  await until("the drag at the home", () => written() === had + 1);
  at = await stands("todo", at, { x: 20, y: 20 }, "clicked once more");
  assert.equal(await selected(), "", "nothing is selected any more");
  had = written();
  step("a double click on a note selects its words, which are copied, and a click has them move it again");

  // A text and a table, by their words. A row that is pressed is still a row.
  await drags(await place(of("plan", " p"), 0.3), { x: 20, y: -30 });
  await until("the text at the home", () => written() === had + 1);
  await stands("plan", { x: 240, y: 0 }, { x: 20, y: -30 }, "a text by its words");
  await drags(await place(of("costs", " tbody tr td")), { x: 30, y: 10 });
  await until("the table at the home", () => written() === had + 2);
  await stands("costs", { x: 240, y: 140 }, { x: 30, y: 10 }, "a table by a row");
  await goes(await place(of("todo", " .cv-text")));
  await presses();
  await lets();
  await page.call(APP, () => document.addEventListener("click", ({ target }) => void (globalThis.row = target.closest("tr")?.dataset.key), { capture: true, once: true }));
  await goes(await place(of("costs", ' tr[data-key="glue"] td')));
  await presses();
  await lets();
  await page.waitFor(APP, "the row that is pressed", () => globalThis.row === "glue" && document.querySelector('[data-node="costs"].cv-picked') !== null);
  assert.equal(written(), had + 2);
  step("a text and a table are dragged by their words, and a row of the table is still pressed");

  // What is typed into a form, and a slider that is held, are never a drag.
  had = written();
  await goes(await place(of("lunch", " input"), 0.2));
  await presses();
  await lets();
  await page.type("Soup of the day");
  await drags(await place(of("lunch", " input"), 0.95), { x: -90, y: 6 });
  assert.ok((await page.call(APP, () => { const { selectionStart, selectionEnd } = document.querySelector('[data-node="lunch"] input'); return selectionEnd - selectionStart; })) > 3, "words in the field are selected");
  await drags(await place(of("lunch", " .cv-content > label > span"), 0.3), { x: 60, y: 30 });
  await drags(await place(of("width", " input"), 0.2), { x: 70, y: 12 });
  const [{ node: moved, did }] = await until("the slider at the home", () => asked("canvas.act").length > 0 && asked("canvas.act"));
  assert.equal(moved, "width");
  assert.ok(did.moved > 30, `the slider went with the mouse to ${did.moved}`);
  assert.equal(written(), had, "neither was dragged");
  step("words are selected in a field, and a slider goes with the mouse, and neither is dragged across the board");

  // At rest the line above a control is one row as wide as the control, whole over what is close above it, and takes no pointer from that. What the control says once it was used is read whole too.
  await page.waitFor(APP, "what the slider says", () => document.querySelector('[data-node="width"] > .cv-status').textContent === "Told your Aqua.");
  await goes({ x: 1240, y: 830 });
  await page.call(APP, () => document.activeElement.blur());
  // Every line that was open has gone by then.
  await sleep(450);
  const lines = await page.call(APP, () => {
    const at = (made) => made.getBoundingClientRect();
    /** What is seen at a place, and what a pointer there meets: a line takes none. */
    const seen = (part, x, y) => {
      Object.assign(part.style, { pointerEvents: "auto", transition: "none" });
      const made = document.elementFromPoint(x, y);
      Object.assign(part.style, { pointerEvents: "", transition: "" });
      return made === part || part.contains(made);
    };
    const told = [...document.querySelectorAll(".cv-plane .cv-told")];
    const meets = told.map((line) => document.elementFromPoint(at(line).x + 20, at(line).y + 2).closest(".cv-node")?.dataset.node);
    return told.map((line, nth) => {
      const [node, says] = [line.parentElement, line.parentElement.querySelector(":scope > .cv-status")];
      const parts = [line, ...(says.textContent ? [says] : [])];
      const whole = parts.every((part) => [0.05, 0.5, 0.95].every((across) => [0.2, 0.8].every((down) => seen(part, at(part).x + at(part).width * across, at(part).y + at(part).height * down))));
      return { node: node.dataset.node, wide: line.offsetWidth === node.offsetWidth, high: line.offsetHeight, whole, isAbove: parts.every((part) => at(part).bottom <= at(node).top), meets: meets[nth] };
    });
  });
  const rests = { wide: true, high: 20, whole: true, isAbove: true };
  // What lies close above two of them is what a pointer meets on their lines.
  const meets = { lunch: "todo", width: "width", again: "again", height: "width" };
  assert.deepEqual(Object.fromEntries(lines.map(({ node, ...line }) => [node, line])), Object.fromEntries(Object.entries(meets).map(([node, meets]) => [node, { ...rests, meets }])));
  // Looked at, it says all of it, with the way to every answer.
  await goes(await place(of("height"), 0.5, 0.8));
  const open = await page.call(APP, () => {
    const [line, all] = [document.querySelector('[data-node="height"] > .cv-strip'), document.querySelector('[data-node="height"] .cv-all')];
    const { x, y, width, height } = all.getBoundingClientRect();
    return { wide: line.offsetWidth <= 352, cut: line.scrollWidth > line.clientWidth, all: document.elementFromPoint(x + width / 2, y + height / 2) === all };
  });
  assert.deepEqual(open, { wide: true, cut: false, all: true });
  step("the line above a control is one whole row at rest, and all of it once the control is looked at");

  // Notes of one's own, one after the other: each has a place of its own, in sight.
  for (const words of ["Call Ana", "Buy glue", "Sweep"]) {
    const count = await page.call(APP, () => document.querySelectorAll(".cv-note").length);
    await page.call(APP, (words) => {
      document.querySelector(".cv-add").open = true;
      document.querySelector(".cv-add textarea").value = words;
      [...document.querySelectorAll(".cv-add button")].find((made) => made.textContent === "Add").click();
    }, words);
    await page.waitFor(APP, `the note "${words}"`, (count) => document.querySelectorAll(".cv-note").length === count + 1, count);
  }
  const overlaps = () => {
    const nodes = [...document.querySelectorAll(".cv-plane > .cv-node")].map((made) => [made.dataset.node, made.getBoundingClientRect()]);
    return nodes.flatMap(([one, a], nth) => nodes.slice(nth + 1).filter(([, b]) => a.left < b.right && b.left < a.right && a.top < b.bottom && b.top < a.bottom).map(([other]) => [one, other]));
  };
  assert.deepEqual((await page.call(APP, overlaps)).filter((pair) => pair.some((id) => id.startsWith("note-"))), []);
  step("three notes that are added one after the other lie on nothing and on none of each other");

  // One of them was a mistake: it is removed by the line above it, comes back by Undo, and goes by Delete.
  const last = await page.call(APP, () => [...document.querySelectorAll(".cv-note")].find((made) => made.textContent.includes("Sweep")).dataset.node);
  const presence = (id) => document.querySelector(`[data-node="${id}"]`) !== null;
  const isGone = (id) => document.querySelector(`[data-node="${id}"]`) === null;
  const hits = async (...at) => {
    await goes(await place(...at));
    await presses();
    await lets();
  };
  await goes(await place(of(last)));
  await hits(of(last, " .cv-remove"));
  await page.waitFor(APP, "the note gone", isGone, last);
  assert.equal(await page.call(APP, () => document.activeElement.className), "cv-stage", "the keyboard is the board's");
  const undo = ".cv-undo";
  await hits(undo);
  await page.waitFor(APP, "the note back", presence, last);
  await hits(of(last, " .cv-text"));
  for (const type of ["keyDown", "keyUp"]) await page.devtools("Input.dispatchKeyEvent", { type, key: "Delete", code: "Delete", windowsVirtualKeyCode: 46 });
  await page.waitFor(APP, "the note gone again", isGone, last);
  await hits(undo);
  await page.waitFor(APP, "the note back again", presence, last);
  step("a note is removed by the line above it and by Delete, and comes back by Undo each time");

  // All of it, and nothing under the bar, on a desk and in a hand, beside the messages and with them over the board.
  const under = () => {
    const bar = document.querySelector(".cv-bar").getBoundingClientRect();
    const stage = document.querySelector(".cv-stage").getBoundingClientRect();
    // Each node, the line above it, and what it says of its last use.
    return [...document.querySelectorAll(".cv-plane > .cv-node")].flatMap((made) => [made, ...made.querySelectorAll(".cv-strip, .cv-status:not(:empty)")].map((part) => [`${made.dataset.node} ${part.className}`, part.getBoundingClientRect()])).filter(([, is]) => is.top < bar.bottom || is.left < bar.left || is.right > stage.right || is.bottom > stage.bottom).map(([id]) => id);
  };
  for (const how of ["beside the messages", "with the messages over it"]) {
    if (how !== "beside the messages") await beside();
    await page.call(APP, click, ".cv-bar button", "Fit");
    assert.deepEqual([await page.call(APP, () => document.querySelectorAll(".cv-plane > .cv-node").length), await page.call(APP, under)], [11, []], how);
  }
  step("Fit shows everything, with the line above each item, beneath the bar, and beside the messages wherever they are");

  // Under a finger: words are read and scrolled, and what is picked out goes by the line above it.
  await beside();
  await page.call(APP, click, ".cv-bar button", "Fit");
  const near = await page.call(APP, () => new DOMMatrix(getComputedStyle(document.querySelector(".cv-plane")).transform).a);
  const finger = async (from, by) => {
    const touch = (type, at) => page.devtools("Input.dispatchTouchEvent", { type, touchPoints: at ? [at] : [] });
    await touch("touchStart", from);
    for (let nth = 1; nth <= 12 && (by.x || by.y); nth++) await touch("touchMove", { x: from.x + (by.x * nth) / 12, y: from.y + (by.y * nth) / 12 });
    await touch("touchEnd");
  };
  had = written();
  const isPicked = (id) => document.querySelector(`[data-node="${id}"]`).matches(".cv-picked");
  await finger(await place(of("plan", " p"), 0.3), { x: 40, y: 20 });
  await page.waitFor(APP, "the text picked out", isPicked, "plan");
  await finger(await place(of("plan", " p"), 0.3), { x: 40, y: 20 });
  await finger(await place(of("lunch", " input"), 0.3), { x: 40, y: 20 });
  assert.equal(written(), had, "words and fields are never dragged by a finger");
  const was = home.canvas.nodes.find(({ node }) => node === "plan").rect;
  await finger(await place(of("plan", " > .cv-strip"), 0.3), { x: 36, y: 24 });
  const { set } = (await until("the text at the home", () => written() === had + 1 && asked("canvas.apply").at(-1))).ops[0];
  assert.deepEqual([set.node, Math.abs(set.rect.x - was.x - 36 / near) <= 1, Math.abs(set.rect.y - was.y - 24 / near) <= 1], ["plan", true, true]);
  step("a finger on the words of an item picks it out, and moves it by the line above it");

  // Picked out before by the line above it, or by a mouse, its words are a finger's all the same: while it is held down on them they may be selected, which this Chrome does under no finger.
  const bare = async () => {
    await finger(await place(".cv-stage", 0.97, 0.97), { x: 0, y: 0 });
    await page.call(APP, () => getSelection().removeAllRanges());
    await page.waitFor(APP, "nothing picked out", () => document.querySelector(".cv-plane .cv-picked") === null);
  };
  for (const [how, picks] of [
    ["the line above it", async () => finger(await place(of("plan", " > .cv-strip"), 0.3), { x: 0, y: 0 })],
    ["a mouse", async () => (await goes(await place(of("plan", " p"), 0.3)), await clicks())],
  ]) {
    await bare();
    await picks();
    await page.waitFor(APP, `the text picked out by ${how}`, isPicked, "plan");
    await page.devtools("Input.dispatchTouchEvent", { type: "touchStart", touchPoints: [await place(of("plan", " p"), 0.3)] });
    await page.waitFor(APP, `words that may be selected once ${how} had picked them out`, () => getComputedStyle(document.querySelector('[data-node="plan"] p')).userSelect === "auto");
    await page.devtools("Input.dispatchTouchEvent", { type: "touchEnd", touchPoints: [] });
  }
  await bare();
  await goes(await place(of("plan", " > .cv-strip"), 0.3));
  await clicks();
  await sleep(600);
  await goes(await place(of("plan", " p"), 0.3));
  await clicks(1);
  await clicks(2);
  await page.waitFor(APP, "all its words selected by a mouse that had pressed the line above it", () => getSelection().toString().trim() === "Measure the boards, then saw.");
  step("a finger on the words of an item may select them, and a mouse does by a double click, whatever had picked it out");

  // The words and the way on, in the panel beside the board: the way keeps its width.
  home.say({ turn: { id: "t1", state: "failed", why: "key_missing" } });
  await page.waitFor(APP, "why there is no answer", () => document.querySelector(".turn button")?.textContent === "Add a credential");
  const way = await page.call(APP, () => {
    const [turn, way] = [document.querySelector(".turn"), document.querySelector(".turn button")];
    const lines = document.createRange();
    lines.selectNodeContents(way);
    return [lines.getClientRects().length, turn.scrollWidth <= turn.clientWidth];
  });
  assert.deepEqual(way, [1, true]);
  step("the button beside why there is no answer says its words on one line");

  assert.deepEqual(page.troubles.filter((trouble) => !/favicon\.ico/.test(trouble)), [], "no error of Prism's own");
  console.log(`\n${passed} steps passed`);
}, 60_000);
