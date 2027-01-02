// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The walkthrough in this machine's Chrome, against the stub home: whoever is
// new is offered it, by a box that takes no keyboard and stands first for
// whoever has one; each step's box stands within the screen, beside what it
// points at and never over it, with the ring round that, on a desk and at a
// phone's width; it is moved by keys, kept with its person, gone while a card
// of CYFR's own is asked, and drawn without motion for whoever asked for less.
// Every way through is walked: whoever runs the CYFR, somebody who was invited and
// has no key, and somebody with a key that is shared with them and goes to a service. Who is
// done with it starts it again where a page's help is, and is shown nothing before it is read
// how their Aqua stands, on a home that answers late too. Done in one window, it is
// gone in another, and no step is kept over that.
//
//   node build.mjs && node test/walkthrough.mjs [folder for pictures]

import assert from "node:assert/strict";
import { writeFile } from "node:fs/promises";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

import { stubHome } from "../kernel/test/stub-home.ts";
import { browser, click, proof, says, until } from "./browser.mjs";
import { APP, CARD, person } from "./person.mjs";

const KERNEL = /^http:\/\/127\.0\.0\.1:\d+\/(login)?(#.*)?$/;
const pictures = process.argv[2];
let passed = 0;
const step = (what) => console.log(`ok  ${++passed}  ${what}`);
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/** The steps there are in a browser, each by its title and what it points at: the first of these that is on the screen. */
const FIRST = ["This is your Aqua", [".composer"]];
const THREADS = ["Today and your threads", [".thread-rows", ".drawer"]];
const CANVAS = ["Every thread has a canvas", [".board", ".tabs", ".canvas-way"]];
const PAGES = ["Entries, Automation, Files", [".rail"]];
const SECURITY = ["Security", [".secures", ".settings-sections-toggle"]];
const SHARED = "@bob shares a key for OpenAI with you. Use it, and your Aqua can reply.";
/**
 * The ways through, by whom the stub home has there: the steps each is shown, what the first says and what the last says, on which page the walk
 * ends, and what is kept of each step that a press came to, by its place among all the steps there are. Neither has said anything yet, so the thread has
 * no canvas, and no step for one.
 */
const WAYS = [
  {
    name: "own",
    home: { bare: true, unused: true, keyless: true },
    first: "Your assistant. You write to it here once it is set up. The last step shows you where.",
    steps: [FIRST, THREADS, PAGES, SECURITY, ["Set up your Aqua", ["#aqua-connect"]]],
    last: "Connect a program or a key here. One is enough.",
    ends: "settings",
    kept: [1, 3, 5, 6],
  },
  {
    name: "invited",
    home: { bare: true, unused: true, keyless: true, guest: true },
    first: "Your assistant. Ask @bob to share a key, or set up your own (OpenCode is free, no account needed), and it’ll reply here.",
    steps: [FIRST, THREADS, PAGES, ["Your Aqua isn’t set up yet", [".its-aqua .acts button"]]],
    last: "Ask @bob to share a key, or set up your own under Settings → Your Aqua. OpenCode is free and needs no account.",
    ends: "thread",
    kept: [1, 3, 7],
  },
  {
    // They are told what today's thread tells them, at the first step and where the one press for it stands, and to ask nobody.
    name: "shared",
    home: { bare: true, unused: true, shared: true, guest: true },
    first: SHARED,
    steps: [FIRST, THREADS, PAGES, SECURITY, ["Set up your Aqua", ["#aqua-connect"]]],
    last: SHARED,
    ends: "settings",
    kept: [1, 3, 5, 6],
  },
  {
    // A program is ready and nobody is their Aqua: adding the first of the crew is what is left, and the last step rings where that is done.
    name: "ready",
    home: { bare: true, unused: true, programs: [{ program: "claude-code", command: "cyfr-claude-code claude", is: "available", version: "2.1.358", account: { is: "signed_in", plan: "Max" } }] },
    first: "Your assistant. You write to it here once it is set up. The last step shows you where.",
    steps: [FIRST, THREADS, PAGES, SECURITY, ["Set up your Aqua", ["#aqua-crew"]]],
    last: "Add your first crew member here. The first one is your Aqua.",
    ends: "settings",
    kept: [1, 3, 5, 6],
  },
];
const SIZES = [["desk", 1280, 800], ["phone", 390, 844]];

/** In the application: how the walkthrough stands, and where what is named by `targets` is. */
function stands(targets) {
  const box = (made) => {
    if (!made) return null;
    const { left, top, right, bottom } = made.getBoundingClientRect();
    return { left, top, right, bottom };
  };
  const root = document.querySelector(".walkthrough-drawn");
  const [frame, ring] = [".walkthrough-box", ".walkthrough-ring"].map((part) => root.querySelector(part));
  const drawn = (part) => !root.hidden && getComputedStyle(part).visibility === "visible";
  const at = document.activeElement;
  const first = [...document.querySelectorAll("button, input, select, textarea, summary, [tabindex]:not([tabindex='-1'])")].find((made) => made.checkVisibility() && !made.disabled && !made.closest("[inert]"));
  return {
    hidden: root.hidden,
    title: frame.querySelector("h2").textContent,
    words: frame.querySelector("p").textContent,
    count: frame.querySelector(".walkthrough-count").textContent,
    keys: [...frame.querySelectorAll("button")].filter((made) => !made.hidden).map((made) => made.textContent),
    frame: drawn(frame) ? box(frame) : null,
    ring: drawn(ring) ? box(ring) : null,
    target: box(targets.flatMap((selector) => [...document.querySelectorAll(selector)]).find((made) => made.checkVisibility())),
    keyboard: at === document.body || at === null ? "nowhere" : frame.contains(at) ? at.textContent : "elsewhere",
    firstKey: frame.contains(first) ? first.textContent : "elsewhere",
    said: document.querySelector(".walkthrough > [role=status]").textContent,
    help: document.querySelector(".help")?.open ?? false,
    busy: [...document.querySelectorAll("button[aria-busy=true]")].map((made) => made.textContent),
    moves: getComputedStyle(frame).animationName,
    tip: frame.querySelector(".walkthrough-tip").getAttribute("data-side"),
    page: document.body.getAttribute("data-page"),
    view: { left: 0, top: 0, right: innerWidth, bottom: innerHeight },
  };
}

const overlap = (one, other) => one.left < other.right && one.right > other.left && one.top < other.bottom && one.bottom > other.top;
const within = (inner, outer, by = 0) => inner.left >= outer.left - by && inner.top >= outer.top - by && inner.right <= outer.right + by && inner.bottom <= outer.bottom + by;

await proof(async (keep) => {
  {
    // Less motion, for whoever asked for that: the browser is one that says so of itself, to every frame.
    const home = keep(await stubHome({ dist: fileURLToPath(new URL("../dist", import.meta.url)), ...WAYS[0].home }));
    const page = keep(await browser({ flags: ["--force-prefers-reduced-motion"] }));
    await page.goto(`${home.origin}/login`);
    await page.waitFor(KERNEL, "the sign-in button", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
    await page.call(KERNEL, click, "button", "Sign in");
    await person(page, KERNEL).sign();
    await page.waitFor(APP, "the step", () => getComputedStyle(document.querySelector(".walkthrough-box")).visibility === "visible");
    assert.equal((await page.call(APP, stands, [])).moves, "none");
    step("it comes without motion for whoever asked for less");
    await page.close();
    await home.close();
  }
  for (const way of WAYS) {
    for (const [size, width, height] of SIZES) {
      const home = keep(await stubHome({ dist: fileURLToPath(new URL("../dist", import.meta.url)), ...way.home }));
      const page = keep(await browser());
      const { sign, answer } = person(page, KERNEL);
      const shoot = async (name) => {
        if (!pictures) return;
        for (const scheme of ["light", "dark"]) {
          await page.devtools("Emulation.setEmulatedMedia", { features: [{ name: "prefers-color-scheme", value: scheme }] });
          await sleep(150);
          await writeFile(join(pictures, `${way.name}-${size}-${name}-${scheme}.png`), await page.screenshot());
        }
      };
      const at = (targets = []) => page.call(APP, stands, targets);
      /** The step `count`, once it stands: beside what it points at, or in the corner where its page has no such thing. */
      const comes = async (count, targets) => {
        await page.waitFor(APP, `the step ${count}`, (count) => document.querySelector(".walkthrough-count")?.textContent === count && getComputedStyle(document.querySelector(".walkthrough-box")).visibility === "visible", count);
        // What a press goes to is waited for, and the step settles where it stands then.
        let is = await at(targets);
        const settled = ({ target, ring, frame, view }) => (target ? ring !== null : frame !== null && view.bottom - frame.bottom <= 17 && view.right - frame.right <= 17);
        for (let tries = 0; tries < 40 && !settled(is); tries++) {
          await sleep(100);
          is = await at(targets);
        }
        await sleep(250);
        return at(targets);
      };
      /** Holds the step `is` to where a step may stand. */
      const holds = (is, what) => {
        assert.ok(is.frame && within(is.frame, is.view), `${what}: the box is within the screen`);
        assert.ok(is.frame.right - is.frame.left <= is.view.right - 32 + 1, `${what}: and leaves the screen its edges`);
        // What its page does not have has no ring, and the step is in the corner, pointing at nothing.
        if (!is.target) return assert.deepEqual([is.ring, is.tip, Math.round(is.view.bottom - is.frame.bottom), Math.round(is.view.right - is.frame.right)], [null, null, 16, 16], what);
        // What leaves no room beside it has the step in the corner at its foot, over its end.
        if (!is.tip) return assert.deepEqual([Math.round(is.view.bottom - is.frame.bottom), Math.round(is.view.right - is.frame.right)], [16, 16], `${what}: in the corner`);
        // What reaches the screen's edge has the ring just inside it.
        assert.ok(is.ring && within(is.target, is.ring, 4) && within(is.ring, is.view), `${what}: the ring is round what it points at`);
        assert.equal(overlap(is.frame, is.target), false, `${what}: the box is not over it`);
      };
      const writes = () => home.heard.map((text) => JSON.parse(text)).filter(({ t, op }) => t === "call" && op === "file.write").map(({ args }) => JSON.parse(args.content.text).around);

      await page.resize(width, height);
      await page.goto(`${home.origin}/login`);
      await page.waitFor(KERNEL, "the sign-in button", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
      await page.call(KERNEL, click, "button", "Sign in");
      await sign();
      await page.waitFor(APP, "today's thread", () => document.querySelector(".composer textarea") !== null);

      // The offer.
      const of = way.steps.length;
      let is = await comes(`1 of ${of}`, FIRST[1]);
      assert.deepEqual([is.title, is.words, is.keys], ["This is your Aqua", way.first, ["Skip", "Next"]]);
      holds(is, "the offer");
      assert.equal(is.keyboard, "nowhere", "it took no keyboard");
      assert.equal(is.firstKey, "Skip", "whoever moves by the keyboard meets the step first");
      assert.equal(is.said, `${is.title}. ${is.words}`, "what it says is said by a status");
      if (way.name === "shared") assert.equal(await page.call(APP, () => document.querySelector(".its-aqua p:nth-of-type(2)").textContent), SHARED, "as the page under it says it");
      assert.deepEqual(writes(), [], "nothing is kept of a step that nobody pressed");
      step(`${way.name}, ${size}: whoever is new is offered it beside the message box, and it takes no keyboard`);
      await shoot("1");

      if (way.name === "own" && size === "desk") {
        assert.equal(is.moves, "walkthrough-comes");
        // A card of CYFR's own is asked: the walkthrough is not there, and is back once the card is answered.
        const answered = home.raise({ title: "Read this file?", kind: "line", verdicts: ["deny", "allow_once"] });
        await page.waitFor(KERNEL, "the card", says, CARD, "Read this file?");
        await page.waitFor(APP, "the walkthrough gone", () => document.querySelector(".walkthrough-drawn").hidden);
        await answer("Read this file?", "Allow once");
        assert.equal(await answered, "allow_once");
        await page.waitFor(APP, "the walkthrough back", () => !document.querySelector(".walkthrough-drawn").hidden);
        holds(await comes(`1 of ${of}`, FIRST[1]), "back from the card");
        step("it lies over no card of CYFR's own");
      }

      // By the keyboard: Enter on Next, which keeps the keyboard.
      await page.call(APP, () => [...document.querySelectorAll(".walkthrough-box button")].find((made) => made.textContent === "Next").focus());
      for (let nth = 1; nth < of; nth++) {
        await page.type("\n");
        const [title, targets] = way.steps[nth];
        const isLast = nth === of - 1;
        is = await comes(`${nth + 1} of ${of}`, targets);
        assert.deepEqual([is.title, is.keyboard], [title, isLast ? "Done" : "Next"], `step ${nth + 1}`);
        assert.ok(is.target, `step ${nth + 1}: what it points at is on the screen`);
        holds(is, `step ${nth + 1}`);
        // A guest is led to no page of Settings.
        if (way.ends === "thread") assert.equal(is.page, "thread", `step ${nth + 1}`);
        await shoot(`${nth + 1}`);
      }
      assert.deepEqual(writes(), way.kept, "each step that was reached is kept with its person");
      step(`${way.name}, ${size}: each step is come to by the keyboard, stands beside what it points at, and is kept with its person`);

      // The last step says how their Aqua stands: at what sets it up on its own page, or at what today's thread has a guest ask whoever invited them.
      assert.deepEqual([is.words, is.keys, is.page], [way.last, ["Back", "Done"], way.ends]);
      // Done by the keyboard: it is gone, that is kept, and the keyboard is on the page.
      await page.type("\n");
      await page.waitFor(APP, "the walkthrough gone", () => document.querySelector(".walkthrough-drawn").hidden);
      assert.equal(writes().at(-1), "done");
      assert.equal(await page.call(APP, () => document.activeElement?.tagName), "MAIN");
      step(`${way.name}, ${size}: the walk ends ${way.ends === "thread" ? "on today's thread, at whom to ask" : "at what sets their Aqua up"}, and Done ends it for good`);

      if (way.name === "own" && size === "desk") {
        // Opened again, nothing is offered. Show me around starts it again, and Escape in the step leaves it.
        await page.goto(`${home.origin}/`);
        // It opens where its person was: on their Aqua's page, in Settings.
        await page.waitFor(APP, "the page's help", () => document.querySelector(".help summary") !== null);
        await sleep(500);
        assert.equal((await at()).hidden, true);
        // Started from the help of today's thread, which the first step is on: the page stays as it is.
        await page.call(APP, click, ".thread-link", "Today");
        await page.waitFor(APP, "today's thread and its help", () => document.querySelector(".composer textarea") !== null && document.querySelector(".thread-head .help summary") !== null);
        await page.call(APP, () => document.querySelector(".thread-head .help summary").click());
        await page.waitFor(APP, "Show me around", () => [...document.querySelectorAll(".help button")].some((made) => made.textContent === "Show me around" && made.checkVisibility()));
        await shoot("help");
        // By the keyboard alone: Enter at the key.
        await page.call(APP, () => [...document.querySelectorAll(".help button")].find((made) => made.textContent === "Show me around").focus());
        await page.type("\n");
        is = await comes(`1 of ${of}`, FIRST[1]);
        assert.deepEqual([is.title, is.keyboard, is.help, is.page], ["This is your Aqua", "Next", false, "thread"], "the help is closed, and the keyboard is at the step's main key");
        holds(is, "started again");
        assert.equal(writes().at(-1), 0, "begun anew, over “done”");
        await page.devtools("Input.dispatchKeyEvent", { type: "keyDown", key: "Escape", code: "Escape", windowsVirtualKeyCode: 27 });
        await page.devtools("Input.dispatchKeyEvent", { type: "keyUp", key: "Escape", code: "Escape", windowsVirtualKeyCode: 27 });
        await page.waitFor(APP, "the walkthrough gone", () => document.querySelector(".walkthrough-drawn").hidden);
        step("who is done with it is offered nothing, starts it again from the help of the page it begins on, with the keyboard in its box, and leaves it by Escape");
      }
      if (way.name === "invited" && size === "desk") {
        // Started again on a home that answers late: nothing is said of them before it is read how their Aqua stands, and the key that was pressed is busy until then.
        await page.call(APP, () => document.querySelector(".thread-head .help summary").click());
        await page.waitFor(APP, "Show me around", () => [...document.querySelectorAll(".help button")].some((made) => made.textContent === "Show me around" && made.checkVisibility()));
        home.late = 800;
        await page.call(APP, () => {
          // Every sentence that a box was drawn with, from the press on.
          globalThis.drawn = [];
          const box = document.querySelector(".walkthrough-box");
          const looks = () => {
            const words = box.querySelector("p").textContent;
            if (!document.querySelector(".walkthrough-drawn").hidden && getComputedStyle(box).visibility === "visible" && !globalThis.drawn.includes(words)) globalThis.drawn.push(words);
            requestAnimationFrame(looks);
          };
          looks();
          [...document.querySelectorAll(".help button")].find((made) => made.textContent === "Show me around").click();
        });
        await page.waitFor(APP, "the key busy", () => document.querySelector(".help button[aria-busy=true]") !== null);
        is = await at();
        assert.deepEqual([is.hidden, is.busy, is.help], [true, ["Show me around"], true]);
        // After a second it is said why, where the step will stand: with no key, and the keyboard where it was.
        await page.waitFor(APP, "why it waits", () => !document.querySelector(".walkthrough-drawn").hidden && document.querySelector(".walkthrough-box p").textContent === "Checking how your Aqua is set up…");
        is = await at();
        assert.deepEqual([is.title, is.said, is.busy, is.keyboard, await page.call(APP, () => document.querySelector(".walkthrough-box footer").hidden)], ["Show me around", "Show me around. Checking how your Aqua is set up…", ["Show me around"], "elsewhere", true]);
        assert.ok(is.frame && within(is.frame, is.view) && Math.round(is.view.bottom - is.frame.bottom) === 16, "at the foot of the screen");
        await shoot("waits");
        is = await comes(`1 of ${of}`, FIRST[1]);
        home.late = 0;
        assert.deepEqual([is.words, is.keyboard, is.help, is.busy], [way.first, "Next", false, []]);
        assert.deepEqual(await page.call(APP, () => globalThis.drawn), ["Checking how your Aqua is set up…", way.first], "nothing was said of its reader before it was read");
        step("on a home that answers late, the key that starts it again is busy until it is read whom the steps are said to: after a second it is said why, and nothing of its reader before that is known");
      }
      await page.close();
      await home.close();
    }
  }
  {
    // Somebody whose Aqua has a key for its model, who was shown around before: the first step promises nothing, and the last says that it is set up.
    const home = keep(await stubHome({ dist: fileURLToPath(new URL("../dist", import.meta.url)), keyless: true }));
    const page = keep(await browser());
    const { sign, store } = person(page, KERNEL);
    await page.resize(1280, 800);
    await page.goto(`${home.origin}/login`);
    await page.waitFor(KERNEL, "the sign-in button", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
    await page.call(KERNEL, click, "button", "Sign in");
    await sign();
    await store("api_key", "OpenAI", "sk-walkthrough-0123456789", "api.openai.com");
    assert.equal((await page.call(APP, stands, [])).hidden, true, "nothing is offered to who was shown around");
    await page.call(APP, click, ".rail button", "Settings");
    await page.waitFor(APP, "the page's help", () => document.querySelector(".settings .help summary") !== null);
    await page.call(APP, () => document.querySelector(".help summary").click());
    await page.waitFor(APP, "Show me around", () => [...document.querySelectorAll(".help button")].some((made) => made.textContent === "Show me around" && made.checkVisibility()));
    await page.call(APP, click, ".help button", "Show me around");
    /** The step `count`, once its ring is round what it points at. */
    const shown = (count, targets) => until(`the step ${count}`, async () => {
      const is = await page.call(APP, stands, targets);
      return is.count === count && is.target && is.ring && within(is.target, is.ring, 4) && is;
    });
    const shoot = async (name) => {
      if (!pictures) return;
      for (const scheme of ["light", "dark"]) {
        await page.devtools("Emulation.setEmulatedMedia", { features: [{ name: "prefers-color-scheme", value: scheme }] });
        await sleep(150);
        await writeFile(join(pictures, `set-up-desk-${name}-${scheme}.png`), await page.screenshot());
      }
    };
    // Their thread has the way to its canvas, so there is a step for that too.
    const steps = [FIRST, THREADS, CANVAS, PAGES, SECURITY, ["Your Aqua is set up", ["#aqua-connect"]]];
    let is = await shown("1 of 6", FIRST[1]);
    assert.deepEqual([is.title, is.words, is.page], ["This is your Aqua", "Your assistant. Write to it here: it answers, remembers and makes things for you.", "thread"]);
    await shoot("1");
    for (let nth = 1; nth < steps.length; nth++) {
      await page.call(APP, click, ".walkthrough-box button", "Next");
      const [title, targets] = steps[nth];
      is = await shown(`${nth + 1} of 6`, targets);
      assert.equal(is.title, title, `step ${nth + 1}`);
      await shoot(`${nth + 1}`);
    }
    assert.deepEqual([is.words, is.keys, is.keyboard, is.help], ["It’s one of your crew. Make someone else your Aqua here, or look here if it ever doesn’t answer.", ["Back", "Done"], "Done", false]);
    // Begun anew over “done”, which their file said, and each step kept once from there.
    assert.deepEqual(home.heard.map((text) => JSON.parse(text)).filter(({ t, op }) => t === "call" && op === "file.write").map(({ args }) => JSON.parse(args.content.text).around), [0, 1, 2, 3, 5, 6]);
    step("one whose Aqua is set up is told so, and has a step for the canvas of a thread that has one");
    await page.close();
    await home.close();
  }
  {
    // Two windows of one person, both at the offer. Skip in the first is for good: a step that the second presses after it is not kept over it, and the walk ends there too.
    const home = keep(await stubHome({ dist: fileURLToPath(new URL("../dist", import.meta.url)), ...WAYS[0].home }));
    const opens = async () => {
      const page = keep(await browser());
      await page.resize(1280, 800);
      await page.goto(`${home.origin}/login`);
      await page.waitFor(KERNEL, "the sign-in button", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
      await page.call(KERNEL, click, "button", "Sign in");
      await person(page, KERNEL).sign();
      await page.waitFor(APP, "the offer", () => getComputedStyle(document.querySelector(".walkthrough-box")).visibility === "visible");
      return page;
    };
    const [first, second] = [await opens(), await opens()];
    const kept = () => home.heard.map((text) => JSON.parse(text)).filter(({ t, op }) => t === "call" && op === "file.write").map(({ args }) => JSON.parse(args.content.text).around);
    await first.call(APP, click, ".walkthrough-box button", "Skip");
    await first.waitFor(APP, "the walkthrough gone", () => document.querySelector(".walkthrough-drawn").hidden);
    await sleep(500);
    assert.deepEqual(kept(), ["done"]);
    assert.equal((await second.call(APP, stands, [])).count, "1 of 5", "the second has not heard of it");
    await second.call(APP, click, ".walkthrough-box button", "Next");
    await second.waitFor(APP, "the walkthrough gone in the second", () => document.querySelector(".walkthrough-drawn").hidden);
    await sleep(500);
    // The home was asked to keep the step once, over a file that had changed since it was read, and did not: what the file says then is not written over.
    assert.deepEqual(kept(), ["done", 1]);
    for (const page of [first, second]) {
      await page.goto(`${home.origin}/`);
      await page.waitFor(APP, "the page again", () => document.querySelector(".composer textarea") !== null);
      await sleep(800);
      assert.equal((await page.call(APP, stands, [])).hidden, true, "nothing is offered in either, opened again");
    }
    step("Skip in one window is for good: a step pressed in another after it is not kept, and that one's walk ends too");
  }
});
