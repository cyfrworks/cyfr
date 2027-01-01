// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A thread's canvas in this machine's Chrome: with nothing on it the messages
// have the whole width, and its head has the way to an empty one. What is put
// there brings it, and moves nothing that its person reads or types.
//
//   node build.mjs && node test/canvas-opens.mjs [folder for pictures]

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
const LINES = 40;
let passed = 0;
const step = (what) => console.log(`ok  ${++passed}  ${what}`);

/** In the application: how the thread stands, and where what its person reads is. */
const stands = () => {
  const seen = (selector) => document.querySelector(selector)?.checkVisibility() === true;
  const said = document.querySelector(".said");
  const line = [...said.children].find((one) => one.getBoundingClientRect().bottom > said.getBoundingClientRect().top);
  return {
    canvas: seen(".board"),
    way: seen(".canvas-way"),
    waits: seen(".canvas-comes"),
    row: seen(".tabs"),
    wide: Math.round(document.querySelector(".talk").getBoundingClientRect().width),
    reads: [line?.textContent.slice(0, 40), Math.round(line?.getBoundingClientRect().top ?? 0)],
    atEnd: said.scrollHeight - said.scrollTop - said.clientHeight < 48,
    focus: document.activeElement?.getAttribute("aria-label") ?? document.activeElement?.textContent ?? document.activeElement?.tagName,
    typed: document.querySelector(".composer textarea").value,
  };
};

await proof(async (keep) => {
  const home = keep(await stubHome({ dist: fileURLToPath(new URL("../dist", import.meta.url)) }));
  const page = keep(await browser({ flags: ["--enable-unsafe-swiftshader"] }));
  // The kernel's sockets are kept, for what a home says over one that the stub does not.
  await page.devtools("Page.addScriptToEvaluateOnNewDocument", { source: "globalThis.sockets = []; globalThis.WebSocket = class extends WebSocket { constructor(...given) { super(...given); sockets.push(this); } };" });
  const from = Date.now() - LINES * 60_000;
  for (let nth = 0; nth < LINES; nth++) home.say({ message: { id: `msg_${nth}`, at: from + nth * 60_000, author: nth % 3 === 0 ? { person: ME } : { aqua: ME }, body: `Line ${nth}: the shelf is 80 wide and 30 deep, and the wall takes four screws of 6 by 60 where the studs are.` } });
  const shoot = async (name) => folder && writeFile(join(folder, `${name}.png`), await page.screenshot());
  let revision = 1;
  /** Opens the thread anew, on a canvas with nothing on it. */
  const opens = async (width) => {
    home.canvas = { revision: ++revision, nodes: [], assets: [] };
    await page.resize(width, 860);
    await page.goto(`${home.origin}/`);
    await page.waitFor(APP, "the thread, with no canvas", (lines) => document.querySelectorAll(".said > li").length >= lines && document.querySelector(".canvas-way")?.checkVisibility() === true, LINES);
  };
  /** Their Aqua puts a note on the canvas, or takes `gone` off it. */
  const puts = async (name, gone = []) => {
    const { id } = JSON.parse(await until("the canvas being followed", async () => home.heard.findLast((text) => text.includes('"canvas.changes"'))));
    revision++;
    const nodes = name ? [{ node: name, is: { markdown: { text: "**Shelf:** 80 by 30." } }, order: 0, by: { person: ME, through: "aqua" }, rect: { x: 0, y: 0, w: 240, h: 120 }, made: revision, changed: revision }] : [];
    const batch = { revision, by: { person: ME, through: "aqua" }, at: Date.now(), nodes, gone: gone.map((node) => ({ node, at: revision })), assets: [] };
    await page.call(KERNEL, (text) => void sockets.at(-1).dispatchEvent(new MessageEvent("message", { data: text })), JSON.stringify({ t: "ev", id, seq: revision, data: { batch } }));
  };
  /** Its person reads further up. The page hears of a scroll in the frame after it, and has whoever it takes to be at the end there until then. */
  const goesUp = () => until("a place further up that is kept", () => page.call(APP, async () => {
    const said = document.querySelector(".said");
    said.scrollTop = 600;
    for (let frames = 0; frames < 3; frames++) await new Promise((drawn) => requestAnimationFrame(drawn));
    return said.scrollTop === 600;
  }));
  const settled = (what, is) => until(what, async () => {
    const now = await page.call(APP, stands);
    return is(now) && now;
  });

  await page.resize(1280, 860);
  await page.goto(`${home.origin}/login`);
  await page.waitFor(KERNEL, "the sign-in button", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
  await page.call(KERNEL, click, "button", "Sign in");
  await person(page, KERNEL).sign();
  await opens(1280);
  const bare = await page.call(APP, stands);
  assert.deepEqual([bare.canvas, bare.way, bare.waits, bare.atEnd], [false, true, false, true]);
  assert.ok(bare.wide > 600, `the messages are ${bare.wide} wide`);
  await shoot("1-no-canvas");
  // The way in the head opens an empty one, with its bath and the keyboard at the first thing to do, and puts it away again.
  await page.call(APP, click, ".thread-head button", "Canvas");
  const byHand = await settled("an empty canvas", ({ canvas }) => canvas);
  assert.deepEqual([byHand.focus, await page.call(APP, () => document.querySelector(".cv-bare").checkVisibility()), await page.call(APP, () => document.querySelector(".cv-name").checkVisibility() && document.querySelector(".cv-name").textContent)], ["Add a note", true, "Canvas"]);
  await shoot("2-opened-by-hand");
  await page.call(APP, click, ".thread-head button", "Canvas");
  const away = await settled("no canvas again", ({ canvas }) => !canvas);
  assert.deepEqual([away.wide, away.focus], [bare.wide, "Canvas"]);
  step("a thread with nothing on its canvas has the whole width, and its head opens an empty canvas and puts it away");

  // Reading further up: what their Aqua puts there moves nothing. A line says so, and the canvas comes at their press.
  await goesUp();
  const reading = await settled("a place further up", ({ atEnd }) => !atEnd);
  await puts("shelf");
  const waits = await settled("the word that something lies there", ({ waits }) => waits);
  await new Promise((resolve) => setTimeout(resolve, 300));
  assert.deepEqual(await page.call(APP, stands), { ...reading, waits: true }, "nothing its person reads has moved, and the keyboard is where it was");
  assert.equal(waits.canvas, false);
  await shoot("3-waits-for-its-reader");
  await page.call(APP, click, ".canvas-comes button", "Show canvas");
  const shown = await settled("the canvas", ({ canvas }) => canvas);
  assert.equal(await page.call(APP, () => document.querySelector('[data-node="shelf"]')?.checkVisibility()), true);
  assert.ok(shown.wide < bare.wide);
  // It does not go again as the last thing goes.
  await puts(undefined, ["shelf"]);
  const emptied = await settled("an empty canvas that stays", ({ way }) => way);
  assert.equal(emptied.canvas, true);
  step("what is put there while its person reads further up moves nothing, comes at their press, and stays as the last thing goes");

  // At the end with nothing typed it comes at once, the end stays the end, and the keyboard stays where it was.
  await opens(1280);
  await page.call(APP, () => document.querySelector(".composer textarea").focus());
  const idle = await page.call(APP, stands);
  await puts("shelf");
  const came = await settled("the canvas by itself", ({ canvas }) => canvas);
  assert.deepEqual([came.atEnd, came.focus, came.waits, came.way], [true, idle.focus, false, false]);
  await shoot("4-came-by-itself");
  // Opened again, it is there from the first.
  home.canvas = { revision: ++revision, nodes: [{ node: "shelf", is: { markdown: { text: "**Shelf:** 80 by 30." } }, order: 0, by: { person: ME, through: "aqua" }, rect: { x: 0, y: 0, w: 240, h: 120 }, made: 2, changed: 2 }], assets: [] };
  await page.goto(`${home.origin}/`);
  await page.waitFor(APP, "the thread with its canvas", (lines) => document.querySelectorAll(".said > li").length >= lines && document.querySelector('[data-node="shelf"]')?.checkVisibility() === true, LINES);
  await new Promise((resolve) => setTimeout(resolve, 400));
  // It stands at its end, as a thread without one does, and nothing is said to be new further down.
  const anew = await page.call(APP, stands);
  assert.deepEqual([anew.atEnd, await page.call(APP, () => document.querySelector(".said-below").checkVisibility())], [true, false]);
  step("at the thread's end with nothing typed the canvas comes at once and takes no keyboard, and a thread with something on it opens with it");

  // In a hand: no row to choose from until something lies there, and the window stays on the messages.
  await opens(400);
  const hand = await page.call(APP, stands);
  assert.deepEqual([hand.row, hand.canvas, hand.way], [false, false, true]);
  await shoot("5-hand-no-canvas");
  await puts("shelf");
  const row = await settled("the row of the two", ({ row }) => row);
  assert.deepEqual([row.canvas, row.atEnd, await page.call(APP, () => document.querySelector(".talk").checkVisibility())], [false, true, true]);
  // In the narrowest window its way in is whole, keeps its name, and nothing is pushed sideways.
  await opens(320);
  const slim = await page.call(APP, () => {
    const way = document.querySelector(".canvas-way");
    return { within: way.getBoundingClientRect().right <= innerWidth && way.getBoundingClientRect().left >= 0, name: way.textContent, still: document.documentElement.scrollWidth <= innerWidth && document.querySelector(".thread").scrollWidth <= document.querySelector(".thread").clientWidth };
  });
  assert.deepEqual(slim, { within: true, name: "Canvas", still: true });
  await shoot("5b-hand-320");
  await opens(400);
  await puts("shelf");
  await settled("the row of the two again", ({ row }) => row);
  // The way to it is marked as a thread with something new is, until they have looked there.
  const marked = () => page.call(APP, () => [...document.querySelectorAll(".tabs button")].find((one) => one.textContent === "On the canvas").getAttribute("data-news"));
  assert.equal(await marked(), "new");
  await shoot("6-hand-something-lies-there");
  await page.call(APP, click, ".tabs button", "On the canvas");
  await page.waitFor(APP, "the note in a hand", () => document.querySelector(".board").checkVisibility() && document.querySelector(".cv-name")?.textContent === "Canvas");
  assert.equal(await marked(), null);
  await shoot("7-hand-on-the-canvas");
  step("a narrow window has the messages alone, and gets the row of the two once something lies there, marked until it was looked at, staying on the messages");

  // Made wide and narrow again from there, it shows the one of the two that they write in.
  const before = () => page.call(APP, () => {
    const [box, at] = [document.querySelector(".composer textarea"), document.activeElement];
    return { typed: box.value, messages: box.checkVisibility(), canvas: document.querySelector(".board").checkVisibility(), keyboard: at === box ? "box" : document.querySelector(".board").contains(at) ? "canvas" : "" };
  });
  const sized = async (width) => {
    await page.resize(width, 860);
    await settled("the width", ({ row }) => row === width < 720);
    // What is asked of a page meanwhile sees it at its new width before it was told of it, which comes before its next frame.
    await page.call(APP, () => new Promise((then) => requestAnimationFrame(() => requestAnimationFrame(() => then(true)))));
    return before();
  };
  await sized(1280);
  await page.call(APP, () => document.querySelector(".composer textarea").focus());
  await page.type("is it");
  assert.deepEqual(await sized(400), { typed: "is it", messages: true, canvas: false, keyboard: "box" });
  await page.type(" dry");
  // Also where the page's layout is asked for before it hears that it is narrow: the browser takes the keyboard from what is hidden then.
  await page.call(APP, () => {
    const { port1, port2 } = new MessageChannel();
    port1.onmessage = () => port2.postMessage(document.body.offsetWidth);
    port2.postMessage(0);
    globalThis.calm = () => port1.close();
  });
  for (let nth = 0; nth < 8; nth++) {
    await sized(1280);
    await page.call(APP, () => {
      document.querySelector(".panes").setAttribute("data-shows", "board");
      document.querySelector(".composer textarea").focus();
    });
    assert.deepEqual(await sized(400), { typed: "is it dry", messages: true, canvas: false, keyboard: "box" }, `time ${nth + 1}`);
  }
  await page.call(APP, () => calm());
  await sized(1280);
  await page.call(APP, () => {
    document.querySelector(".cv-add summary").click();
    document.querySelector(".cv-add textarea").focus();
  });
  assert.deepEqual(await sized(400), { typed: "is it dry", messages: false, canvas: true, keyboard: "canvas" });
  await sized(1280);
  await page.call(APP, () => {
    const box = document.querySelector(".composer textarea");
    box.value = "";
    box.dispatchEvent(new Event("input", { bubbles: true }));
  });
  step("a window that is made narrow shows the messages or the canvas, whichever is being written in");

  // With something typed it waits too, and comes as that is sent.
  await opens(1280);
  await page.call(APP, () => document.querySelector(".composer textarea").focus());
  await page.type("is the wall");
  const typing = await page.call(APP, stands);
  await puts("shelf");
  await settled("the word over the box", ({ waits }) => waits);
  await page.type(" dry");
  const typed = await page.call(APP, stands);
  assert.deepEqual([typed.canvas, typed.typed, typed.focus, typed.wide], [false, "is the wall dry", typing.focus, typing.wide]);
  await page.type("\n");
  const sent = await settled("the canvas, as the words are sent", ({ canvas }) => canvas);
  assert.equal(sent.typed, "");
  step("what is put there while its person types waits for the words to be sent");


  assert.deepEqual(page.troubles.filter((trouble) => !/favicon\.ico|focus-without-user-activation/.test(trouble)), [], "no error of Prism's own");
  console.log(`\n${passed} steps passed`);
}, 180_000);
