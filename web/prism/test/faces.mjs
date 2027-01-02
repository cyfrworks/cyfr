// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The faces of a crew in a real browser: each is a picture that is drawn, the
// same wherever its name stands, beside the name and over nothing. What they
// are drawn from is read only once one of the crew is on the screen.
//
//   node build.mjs && node test/faces.mjs [folder for pictures]

import assert from "node:assert/strict";
import { writeFile } from "node:fs/promises";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

import { stubHome } from "../kernel/test/stub-home.ts";
import { ME } from "../kernel/test/stub-roster.ts";
import { browser, click, proof } from "./browser.mjs";
import { APP, person, say } from "./person.mjs";

const KERNEL = /^http:\/\/127\.0\.0\.1:\d+\/(login)?(#.*)?$/;
const CREW = ["Scout", "Writer", "Reviewer", "Planner"];
const pictures = process.argv[2];
let passed = 0;
const step = (what) => console.log(`ok  ${++passed}  ${what}`);
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/** In the application: every face within `selector` that is on the screen, by whose it is, whether it is drawn, and whether it stands clear of every word beside it. */
const faces = (selector) =>
  [...document.querySelectorAll(`${selector} .face`)].filter((face) => face.checkVisibility()).map((face) => {
    const { x, y, width, height } = face.getBoundingClientRect();
    const words = document.createTreeWalker(face.parentElement, NodeFilter.SHOW_TEXT);
    let isClear = true;
    while (words.nextNode()) {
      const range = document.createRange();
      range.selectNodeContents(words.currentNode);
      for (const at of range.getClientRects()) if (at.width > 0 && at.left < x + width - 1 && at.right > x + 1 && at.top < y + height - 1 && at.bottom > y + 1) isClear = false;
    }
    const isAqua = face.classList.contains("aqua-face");
    return { of: isAqua ? "aqua" : face.getAttribute("src"), drawn: width > 0 && (isAqua || (face.complete && face.naturalWidth > 0)), clear: isClear, retired: face.classList.contains("retired") };
  });
const areDrawn = (selector, count) => {
  const found = [...document.querySelectorAll(`${selector} img.face`)].filter((face) => face.checkVisibility());
  return found.length === count && found.every((face) => face.complete && face.naturalWidth > 0);
};
/** Whether the drawings were read. */
const wereRead = () => performance.getEntriesByType("resource").some(({ name }) => /\/face-parts-/.test(name));

await proof(async (keep) => {
  const home = keep(await stubHome({ dist: fileURLToPath(new URL("../dist", import.meta.url)), crew: CREW }));
  const page = keep(await browser());
  const { sign, answer } = person(page, KERNEL);
  const shoot = async (name) => {
    if (!pictures) return;
    for (const scheme of ["light", "dark"]) {
      await page.devtools("Emulation.setEmulatedMedia", { features: [{ name: "prefers-color-scheme", value: scheme }] });
      await sleep(150);
      const { data } = await page.devtools("Page.captureScreenshot", { format: "png" });
      await writeFile(join(pictures, `${name}-${scheme}.png`), Buffer.from(data, "base64"));
    }
  };
  const press = async (label, selector = "button") => assert.equal(await page.call(APP, click, selector, label), true, label);
  const areFine = async (selector, of) => {
    const found = await page.call(APP, faces, selector);
    assert.deepEqual(found.map(({ drawn, clear }) => [drawn, clear]), found.map(() => [true, true]), selector);
    assert.deepEqual(found.map(({ of }) => of), of, selector);
  };

  await page.resize(1280, 800);
  await page.goto(`${home.origin}/login`);
  await page.waitFor(KERNEL, "the sign-in button", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
  await page.call(KERNEL, click, "button", "Sign in");
  await sign();
  await page.waitFor(APP, "today's thread", () => document.querySelector(".composer textarea") !== null);
  home.say({ message: { id: "a1", at: Date.now(), author: { aqua: ME }, body: "Good morning." } });
  await page.waitFor(APP, "the message", () => document.querySelectorAll(".said > li").length === 1);
  await areFine(".said", ["aqua"]);
  assert.equal(await page.call(APP, wereRead), false, "nobody of the crew is on the screen");
  step("an Aqua has its own face beside what it says, and what the others are drawn from is not read");

  /** Begins a thread with `name`, as its person does, and answers the face that stood beside the choice. */
  const begins = async (name, title) => {
    await page.call(APP, () => void (document.querySelector(".new-thread").open = true));
    await page.waitFor(APP, "the crew to choose from", (name) => [...document.querySelectorAll('select[aria-label="Which of your crew"] option')].some(({ value }) => value === name), name);
    await page.call(APP, (name, title) => {
      const [kind, whom] = ["What kind of thread", "Which of your crew"].map((label) => document.querySelector(`.new-thread select[aria-label="${label}"]`));
      for (const [select, value] of [[kind, "crew"], [whom, name]]) {
        select.value = value;
        select.dispatchEvent(new Event("change", { bubbles: true }));
      }
      document.querySelector('.new-thread input[aria-label="Title"]').value = title;
    }, name, title);
    await page.waitFor(APP, `the face of ${name}`, areDrawn, ".facing", 1);
    const [face] = await page.call(APP, faces, ".facing");
    if (name === CREW[0]) await shoot("begin");
    await press("New thread", ".new-thread button");
    await page.waitFor(APP, `the thread with ${name}`, (title) => document.querySelector(".thread-head h1")?.textContent === title, title);
    return face.of;
  };
  const its = {};
  for (const [name, title] of [["Reviewer", "Check the sums"], ["Writer", "The letter to the landlord"], ["Scout", "Three quotes for the kitchen"]]) its[name] = await begins(name, title);
  assert.equal(new Set(Object.values(its)).size, 3);
  await page.waitFor(APP, "the threads with the crew", areDrawn, ".threads .thread-link", 3);
  await areFine(".threads .thread-link", ["aqua", its.Scout, its.Writer, its.Reviewer]);
  await areFine(".thread-head", [its.Scout]);
  step("whoever is chosen for a thread is seen as they are chosen, and has that same face in the list of threads and over their own");

  await page.call(APP, say, "Read the three quotes and tell me which one to take.");
  await page.waitFor(APP, "who is asked", () => document.querySelector(".turn")?.getAttribute("data-standing") === "waiting");
  assert.equal(await page.call(APP, () => document.querySelector(".turn .bubbles").checkVisibility()), false, "nothing is on its way while they wait");
  await answer("Send your OpenAI key?", "Allow once");
  await page.waitFor(APP, "the answer", () => document.querySelectorAll(".said > li").length === 2);
  await areFine(".said", [its.Scout]);
  const [{ thread }] = home.heard.map((text) => JSON.parse(text)).filter(({ op, args }) => op === "message.send" && args.body.startsWith("Read the three")).map(({ args }) => args);
  // A turn's ID says when it was begun.
  const now = Date.now().toString(16).padStart(12, "0");
  const turn = (state) => home.say({ turn: { id: `trn_${now.slice(0, 8)}-${now.slice(8)}-7000-8000-000000000001`, state, by: { name: "Scout", title: "Scout", as_aqua: false } } }, thread);
  turn("working");
  await page.waitFor(APP, "who is at work", () => document.querySelector(".turn")?.textContent === "Scout is working…" && document.querySelector(".turn .bubbles").checkVisibility());
  await areFine(".turn", [its.Scout]);
  await shoot("thread");
  await page.resize(900, 640);
  await sleep(100);
  await areFine(".said", [its.Scout]);
  await areFine(".threads .thread-link", ["aqua", its.Scout, its.Writer, its.Reviewer]);
  await shoot("thread-small");
  await page.resize(400, 720);
  await sleep(100);
  await areFine(".said", [its.Scout]);
  assert.deepEqual(await page.call(APP, () => document.documentElement.scrollWidth <= innerWidth), true);
  await shoot("thread-hand");
  await page.resize(1280, 800);
  turn("answered");
  step("an answer has the face of who gave it, and who is at work has it beside the bubbles, in a wide window, a low one and a hand's");

  await press("Settings", ".rail button");
  await page.waitFor(APP, "the settings", () => [...document.querySelectorAll(".sections button")].some((made) => made.textContent === "Your Aqua"));
  await press("Your Aqua", ".sections button");
  await page.waitFor(APP, "the crew", areDrawn, ".row", CREW.length);
  const listed = await page.call(APP, faces, ".row");
  // Whoever is the Aqua is listed by their own face: the role has none among the crew.
  assert.deepEqual(listed.map(({ of, drawn, clear, retired }) => [of === "aqua", drawn, clear, retired]), CREW.map((_, nth) => [false, true, true, nth === CREW.length - 1]));
  assert.equal(new Set(listed.map(({ of }) => of)).size, CREW.length);
  await shoot("crew");
  step("the crew is listed by face and name, and whoever is retired is without their colours");
});
