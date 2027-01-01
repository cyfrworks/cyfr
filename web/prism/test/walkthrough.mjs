// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The walkthrough in this machine's Chrome, against the stub home: whoever is
// new is offered it, by a card that takes no keyboard and stands first for
// whoever has one; each card stands within the screen, beside what it points
// at and never over it, with the ring round that, on a desk and at a phone's
// width; it is moved by keys, kept with its person, gone while a card of
// CYFR's own is asked, and drawn without motion for whoever asked for less. Both ways
// through are walked: whoever runs the CYFR, and somebody who was invited and
// has no key. Who is done with it starts it again where a page's help is.
//
//   node build.mjs && node test/walkthrough.mjs [folder for pictures]

import assert from "node:assert/strict";
import { writeFile } from "node:fs/promises";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

import { stubHome } from "../kernel/test/stub-home.ts";
import { browser, click, proof, says } from "./browser.mjs";
import { APP, CARD, person } from "./person.mjs";

const KERNEL = /^http:\/\/127\.0\.0\.1:\d+\/(login)?(#.*)?$/;
const pictures = process.argv[2];
let passed = 0;
const step = (what) => console.log(`ok  ${++passed}  ${what}`);
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/** Each card of a browser's six but the last, by its title and what it points at, the first of these that is on the screen. */
const CARDS = [
  ["This is your Aqua", [".composer"]],
  ["Today and your threads", [".thread-rows", ".drawer"]],
  ["Every thread has a canvas", [".board", ".tabs", ".canvas-way", ".thread-head"]],
  ["Entries, Automation, Files", [".rail"]],
  ["Security", [".secures", ".settings-sections-toggle"]],
];
/** The two ways through, by whom the stub home has there, and what the first and the last card say to them. */
const WAYS = [
  { name: "own", home: { bare: true, unused: true, keyless: true }, first: /once it is set up, at the end of this tour\.$/, last: ["Set up your Aqua", "Connect a program or a key here. One is enough.", ["#aqua-connect"]] },
  { name: "invited", home: { bare: true, unused: true, keyless: true, guest: true }, first: /once it has a key: the end of this tour says whom to ask\.$/, last: ["Your Aqua needs a key", "Ask @bob to share one with you, or connect a program or a key of your own here.", ["#aqua-connect"]] },
];
const SIZES = [["desk", 1280, 800], ["phone", 390, 844]];

/** In the application: how the walkthrough stands, and where what is named by `targets` is. */
function stands(targets) {
  const box = (made) => {
    if (!made) return null;
    const { left, top, right, bottom } = made.getBoundingClientRect();
    return { left, top, right, bottom };
  };
  const root = document.querySelector(".walkthrough");
  const [card, ring] = [".walkthrough-card", ".walkthrough-ring"].map((part) => root.querySelector(part));
  const drawn = (part) => !root.hidden && getComputedStyle(part).visibility === "visible";
  const at = document.activeElement;
  const first = [...document.querySelectorAll("button, input, select, textarea, summary, [tabindex]:not([tabindex='-1'])")].find((made) => made.checkVisibility() && !made.disabled && !made.closest("[inert]"));
  return {
    hidden: root.hidden,
    title: card.querySelector("h2").textContent,
    words: card.querySelector("p").textContent,
    count: card.querySelector(".walkthrough-count").textContent,
    keys: [...card.querySelectorAll("button")].filter((made) => !made.hidden).map((made) => made.textContent),
    card: drawn(card) ? box(card) : null,
    ring: drawn(ring) ? box(ring) : null,
    target: box(targets.map((selector) => document.querySelector(selector)).find((made) => made?.checkVisibility())),
    keyboard: at === document.body || at === null ? "nowhere" : card.contains(at) ? at.textContent : "elsewhere",
    firstKey: card.contains(first) ? first.textContent : "elsewhere",
    said: card.querySelector("[role=status]")?.textContent,
    moves: getComputedStyle(card).animationName,
    tip: card.querySelector(".walkthrough-tip").getAttribute("data-side"),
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
    await page.waitFor(APP, "the card", () => getComputedStyle(document.querySelector(".walkthrough-card")).visibility === "visible");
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
      /** The card `count`, once it stands: beside what it points at, or in the corner where its page has no such thing. */
      const card = async (count, targets) => {
        await page.waitFor(APP, `the card ${count}`, (count) => document.querySelector(".walkthrough-count")?.textContent === count && getComputedStyle(document.querySelector(".walkthrough-card")).visibility === "visible", count);
        // What a press goes to is waited for, and the card settles where it stands then.
        let is = await at(targets);
        const settled = ({ target, ring, card, view }) => (target ? ring !== null : card !== null && view.bottom - card.bottom <= 17 && view.right - card.right <= 17);
        for (let tries = 0; tries < 40 && !settled(is); tries++) {
          await sleep(100);
          is = await at(targets);
        }
        await sleep(250);
        return at(targets);
      };
      /** Holds the card `is` to where a card may stand. */
      const holds = (is, what) => {
        assert.ok(is.card && within(is.card, is.view), `${what}: the card is within the screen`);
        assert.ok(is.card.right - is.card.left <= is.view.right - 32 + 1, `${what}: and leaves the screen its edges`);
        // What its page does not have has no ring, and the card is in the corner, pointing at nothing.
        if (!is.target) return assert.deepEqual([is.ring, is.tip, Math.round(is.view.bottom - is.card.bottom), Math.round(is.view.right - is.card.right)], [null, null, 16, 16], what);
        // What leaves no room beside it has the card in the corner at its foot, over its end.
        if (!is.tip) return assert.deepEqual([Math.round(is.view.bottom - is.card.bottom), Math.round(is.view.right - is.card.right)], [16, 16], `${what}: in the corner`);
        // What reaches the screen's edge has the ring just inside it.
        assert.ok(is.ring && within(is.target, is.ring, 4) && within(is.ring, is.view), `${what}: the ring is round what it points at`);
        assert.equal(overlap(is.card, is.target), false, `${what}: the card is not over it`);
      };
      const writes = () => home.heard.map((text) => JSON.parse(text)).filter(({ t, op }) => t === "call" && op === "file.write").map(({ args }) => JSON.parse(args.content.text).around);

      await page.resize(width, height);
      await page.goto(`${home.origin}/login`);
      await page.waitFor(KERNEL, "the sign-in button", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
      await page.call(KERNEL, click, "button", "Sign in");
      await sign();
      await page.waitFor(APP, "today's thread", () => document.querySelector(".composer textarea") !== null);

      // The offer.
      let is = await card("1 of 6", CARDS[0][1]);
      assert.deepEqual([is.title, is.keys], ["This is your Aqua", ["Skip", "Next"]]);
      assert.match(is.words, way.first);
      holds(is, "the offer");
      assert.equal(is.keyboard, "nowhere", "it took no keyboard");
      assert.equal(is.firstKey, "Skip", "whoever moves by the keyboard meets the card first");
      assert.equal(is.said, `${is.title}${is.words}`, "what it says is a status");
      assert.deepEqual(writes(), [], "nothing is kept of a card that nobody pressed");
      step(`${way.name}, ${size}: whoever is new is offered it beside the message box, and it takes no keyboard`);
      await shoot("1");

      if (way.name === "own" && size === "desk") {
        assert.equal(is.moves, "walkthrough-comes");
        // A card of CYFR's own is asked: the walkthrough is not there, and is back once the card is answered.
        const answered = home.raise({ title: "Read this file?", kind: "line", verdicts: ["deny", "allow_once"] });
        await page.waitFor(KERNEL, "the card", says, CARD, "Read this file?");
        await page.waitFor(APP, "the walkthrough gone", () => document.querySelector(".walkthrough").hidden);
        await answer("Read this file?", "Allow once");
        assert.equal(await answered, "allow_once");
        await page.waitFor(APP, "the walkthrough back", () => !document.querySelector(".walkthrough").hidden);
        holds(await card("1 of 6", CARDS[0][1]), "back from the card");
        step("it lies over no card of CYFR's own");
      }

      // By the keyboard: Enter on Next, which keeps the keyboard.
      await page.call(APP, () => [...document.querySelectorAll(".walkthrough-card button")].find((made) => made.textContent === "Next").focus());
      for (let nth = 1; nth < CARDS.length; nth++) {
        await page.type("\n");
        const [title, targets] = CARDS[nth];
        is = await card(`${nth + 1} of 6`, targets);
        assert.deepEqual([is.title, is.keyboard], [title, "Next"], `card ${nth + 1}`);
        assert.ok(is.target, `card ${nth + 1}: what it points at is on the screen`);
        holds(is, `card ${nth + 1}`);
        await shoot(`${nth + 1}`);
      }
      // By its place among all the cards there are: the fifth of them is of the app alone.
      assert.deepEqual(writes(), [1, 2, 3, 5], "each card that was reached is kept with its person");
      step(`${way.name}, ${size}: each card is come to by the keyboard, stands beside what it points at, and is kept with its person`);

      // The last card is of their Aqua's own page, at what leads them to set it up.
      await page.type("\n");
      const [title, words, targets] = way.last;
      is = await card("6 of 6", targets);
      assert.deepEqual([is.title, is.words, is.keys, is.keyboard], [title, words, ["Back", "Done"], "Done"]);
      assert.ok(is.target, "the last card: what it points at is on the page");
      holds(is, "the last card");
      assert.equal(await page.call(APP, () => document.body.getAttribute("data-page")), "settings");
      await shoot("6");
      // Done by the keyboard: it is gone, that is kept, and the keyboard is on the page.
      await page.type("\n");
      await page.waitFor(APP, "the walkthrough gone", () => document.querySelector(".walkthrough").hidden);
      assert.equal(writes().at(-1), "done");
      assert.equal(await page.call(APP, () => document.activeElement?.tagName), "MAIN");
      step(`${way.name}, ${size}: the last card says how their Aqua stands, and Done ends it for good`);

      if (way.name === "own" && size === "desk") {
        // Opened again, nothing is offered. Show me around starts it again, and Escape in the card leaves it.
        await page.goto(`${home.origin}/`);
        // It opens where its person was: on their Aqua's page, in Settings, whose help has the way to be shown around again.
        await page.waitFor(APP, "the page's help", () => document.querySelector(".help summary") !== null);
        await sleep(500);
        assert.equal((await at()).hidden, true);
        await page.call(APP, () => document.querySelector(".help summary").click());
        await page.waitFor(APP, "Show me around", () => [...document.querySelectorAll(".help button")].some((made) => made.textContent === "Show me around" && made.checkVisibility()));
        await shoot("help");
        await page.call(APP, () => {
          const starts = [...document.querySelectorAll(".help button")].find((made) => made.textContent === "Show me around");
          starts.focus();
          starts.click();
        });
        is = await card("1 of 6", CARDS[0][1]);
        assert.deepEqual([is.title, is.keyboard], ["This is your Aqua", "Next"]);
        holds(is, "started again");
        await page.devtools("Input.dispatchKeyEvent", { type: "keyDown", key: "Escape", code: "Escape", windowsVirtualKeyCode: 27 });
        await page.devtools("Input.dispatchKeyEvent", { type: "keyUp", key: "Escape", code: "Escape", windowsVirtualKeyCode: 27 });
        await page.waitFor(APP, "the walkthrough gone", () => document.querySelector(".walkthrough").hidden);
        assert.equal(await page.call(APP, () => document.querySelector(".help")?.open ?? false), false, "the help it was pressed in is closed");
        step("who is done with it is offered nothing, starts it again from a page's help, and leaves it by Escape");
      }
      await page.close();
      await home.close();
    }
  }
  {
    // Somebody whose Aqua has a key for its model, who was shown around before: the first card promises nothing, and the last says that it is set up.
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
    const shown = (count) => page.waitFor(APP, `the card ${count}`, (count) => document.querySelector(".walkthrough-count")?.textContent === count && document.querySelector(".walkthrough-ring").hasAttribute("data-placed"), count);
    const shoot = async (name) => {
      if (!pictures) return;
      for (const scheme of ["light", "dark"]) {
        await page.devtools("Emulation.setEmulatedMedia", { features: [{ name: "prefers-color-scheme", value: scheme }] });
        await sleep(150);
        await writeFile(join(pictures, `set-up-desk-${name}-${scheme}.png`), await page.screenshot());
      }
    };
    await shown("1 of 6");
    await sleep(300);
    let is = await page.call(APP, stands, CARDS[0][1]);
    assert.deepEqual([is.title, is.words], ["This is your Aqua", "Your assistant. Write to it here: it answers, remembers and makes things for you."]);
    assert.equal(await page.call(APP, () => document.body.getAttribute("data-page")), "thread", "the press led to the thread's page");
    await shoot("1");
    for (let nth = 2; nth <= CARDS.length; nth++) {
      await page.call(APP, click, ".walkthrough-card button", "Next");
      await shown(`${nth} of 6`);
    }
    await page.call(APP, click, ".walkthrough-card button", "Next");
    await page.waitFor(APP, "the last card", () => document.querySelector(".walkthrough-count")?.textContent === "6 of 6" && document.querySelector(".walkthrough-card h2").textContent === "Your Aqua is set up");
    await sleep(2500);
    is = await page.call(APP, stands, ["#aqua-ready"]);
    assert.deepEqual([is.title, is.words, is.keys], ["Your Aqua is set up", "This says whether it can answer. Write to it in Today.", ["Back", "Done"]]);
    await shoot("6");
    step("one whose Aqua is set up is told so, and is promised nothing at the first card");
  }
});
