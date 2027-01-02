// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The application as it stands on a host with no bar of its own, as the CYFR
// app is: the name of the CYFR leads to its person's others, and the cards that
// wait are in its strip. Each of its pages has its name there. The host here is the kernel over the stub home, which keeps to
// itself that it has a bar. And what the thread says of an Aqua that has no
// key, to whoever runs the CYFR and to a guest, and where the keyboard is once
// a file was attached.
//
//   node build.mjs && node test/ways.mjs [folder for pictures]

import assert from "node:assert/strict";
import { writeFile } from "node:fs/promises";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

import { stubHome } from "../kernel/test/stub-home.ts";
import { browser, click, proof, says } from "./browser.mjs";
import { APP, CARD, person, say } from "./person.mjs";

const KERNEL = /^http:\/\/127\.0\.0\.1:\d+\/(login)?(#.*)?$/;
const CARD_TITLE = "Send your OpenAI key?";
const pictures = process.argv[2];
let passed = 0;
const step = (what) => console.log(`ok  ${++passed}  ${what}`);
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/** In the kernel, before anything of it: its first word to the application says nothing of a bar, and none is seen. */
const barless = () => {
  const { postMessage } = MessagePort.prototype;
  MessagePort.prototype.postMessage = function (message, ...more) {
    if (message?.t !== "home") return postMessage.call(this, message, ...more);
    const { bar: _bar, ...rest } = message;
    return postMessage.call(this, rest, ...more);
  };
  addEventListener("DOMContentLoaded", () => {
    const look = new CSSStyleSheet();
    look.replaceSync("body > header { display: none !important; }");
    document.adoptedStyleSheets = [...document.adoptedStyleSheets, look];
  });
};

/** The ways in the order the keyboard comes to them, each by its words, with where it stands. */
const ways = () =>
  [...document.querySelectorAll(".strip button")]
    .filter((made) => made.checkVisibility() && made.matches(".host-waits, .home-way"))
    .map((made) => {
      const { left, right, top, bottom } = made.getBoundingClientRect();
      const at = document.elementFromPoint((left + right) / 2, (top + bottom) / 2);
      return { says: made.getAttribute("aria-label"), seen: left >= 0 && right <= innerWidth && top >= 0 && bottom <= innerHeight && made.contains(at), cut: made.scrollWidth > made.clientWidth + 1, reached: made.tabIndex >= 0 };
    });
/** Where each of the pages' own buttons stands. */
const rail = () => [...document.querySelectorAll(".rail button")].map((made) => JSON.stringify(made.getBoundingClientRect())).join();
/** The pages' own buttons that are seen, each by the word that is drawn on it. */
const words = () => [...document.querySelectorAll(".rail button")].filter((made) => made.checkVisibility() && parseFloat(getComputedStyle(made).fontSize) >= 11 && made.scrollWidth <= made.clientWidth + 1).map((made) => made.textContent);
/** What is wider than the screen that shows it. */
const wide = () => [document.documentElement, ...document.querySelectorAll(".page, .strip, .threads, .rail")].filter((made) => made.checkVisibility() && made.scrollWidth > made.clientWidth + 1).map((made) => made.className || made.tagName);

const SIZES = [[1440, 900], [900, 860], [720, 640], [400, 640], [360, 640]];

await proof(async (keep) => {
  const home = keep(await stubHome({ dist: fileURLToPath(new URL("../dist", import.meta.url)) }));
  /** What the name of the home is called to whoever hears it. */
  const NAME = `${new URL(home.origin).host}, your CYFRs`;
  const page = keep(await browser({ flags: ["--enable-unsafe-swiftshader"] }));
  await page.devtools("Page.addScriptToEvaluateOnNewDocument", { source: `if (top === self) (${barless})();` });
  const { sign, pressOnceFree } = person(page, KERNEL);
  const shoot = async (name, of = page) => {
    if (!pictures) return;
    for (const scheme of ["light", "dark"]) {
      await of.devtools("Emulation.setEmulatedMedia", { features: [{ name: "prefers-color-scheme", value: scheme }] });
      await sleep(150);
      const { data } = await of.devtools("Page.captureScreenshot", { format: "png" });
      await writeFile(join(pictures, `${name}-${scheme}.png`), Buffer.from(data, "base64"));
    }
  };
  const stands = async (what, expected) => {
    const found = await page.call(APP, ways);
    assert.deepEqual(found, expected.map((says) => ({ says, seen: true, cut: false, reached: true })), what);
    assert.deepEqual(await page.call(APP, wide), [], what);
  };

  await page.goto(`${home.origin}/login`);
  await page.waitFor(KERNEL, "the sign-in button", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
  await page.call(KERNEL, () => [...document.querySelectorAll("button")].find((made) => made.textContent === "Sign in").click());
  await sign();
  await page.waitFor(APP, "today's thread", () => document.querySelector(".composer textarea") !== null && document.querySelector("button.home-way") !== null);
  for (const [width, height] of SIZES) {
    await page.resize(width, height);
    await sleep(80);
    await stands(`${width} by ${height}`, [NAME]);
    assert.deepEqual(await page.call(APP, words), [...(width < 720 ? ["Threads"] : []), "Entries", "Automation", "Files", "Settings"], `${width} by ${height}`);
    await shoot(`${width}x${height}`);
  }
  step("the name of the CYFR and each of its pages, by its word, are in sight at each width, whole, and reached by the keyboard");

  await page.resize(1440, 900);

  // ── a file is attached, and its person types on ───────────
  const file = join(page.folder, "expenses december.txt");
  await writeFile(file, "rent 900\n");
  /** The message box: what is in it, where its caret is, and whether what is typed goes to it. */
  const box = () => page.call(APP, () => {
    const box = document.querySelector(".composer textarea");
    return { value: box.value, caret: box.selectionStart, typed: document.hasFocus() && document.activeElement === box };
  });
  const asks = (is) => page.waitFor(KERNEL, is ? "the host asking for files" : "nothing asked", (is) => {
    const bar = document.querySelector("header aside");
    return (!bar.hidden && bar.textContent.includes("Choose files from this device?")) === is;
  }, is);
  /** Presses a key of the application's with the keyboard on it, as a press leaves it, and says yes to the host. */
  const opens = async (label) => {
    await page.call(APP, (label) => {
      const key = [...document.querySelectorAll("button")].find((made) => (made.getAttribute("aria-label") ?? (made.textContent || made.title)) === label);
      key.focus();
      key.click();
    }, label);
    await asks(true);
    await pressOnceFree("header aside button", "Choose");
    await page.waitFor(KERNEL, "the window of files", () => document.querySelector("body > input[type=file]") !== null);
  };
  /** The files `paths` are chosen in the system's window, or it is put away. */
  const chooses = async (paths) => {
    if (paths.length === 0) return page.call(KERNEL, () => void document.querySelector("body > input[type=file]").dispatchEvent(new Event("cancel")));
    const { result } = await page.devtools("Runtime.evaluate", { expression: "document.querySelector('body > input[type=file]')" });
    await page.devtools("DOM.setFileInputFiles", { files: paths, objectId: result.objectId });
  };
  // A window that is asked for by no press of a person's is not opened by this browser: the proof chooses in its field.
  await page.devtools("Page.setInterceptFileChooserDialog", { enabled: true });
  await page.call(APP, () => {
    const box = document.querySelector(".composer textarea");
    box.focus();
    box.value = "See .";
    box.dispatchEvent(new Event("input"));
    box.setSelectionRange(4, 4);
  });
  await opens("Attach files");
  await chooses([file]);
  await page.waitFor(APP, "the file with the message", () => document.querySelector(".composer .chosen")?.textContent.includes("expenses december.txt"));
  await page.waitFor(APP, "the keyboard in the message box", () => document.hasFocus() && document.activeElement === document.querySelector(".composer textarea"));
  await page.type("my expenses");
  await asks(false);
  assert.deepEqual(await box(), { value: "See my expenses.", caret: 15, typed: true }, "what is typed after a file was chosen is the message, where the caret was, and its space opens nothing");
  await opens("Attach files");
  await chooses([]);
  await page.waitFor(APP, "the keyboard in the message box again", () => document.hasFocus() && document.activeElement === document.querySelector(".composer textarea"));
  await page.type(" too");
  await asks(false);
  assert.deepEqual(await box(), { value: "See my expenses too.", caret: 19, typed: true }, "and so after the window was put away");
  // The host's own question is put away with its Cancel: the same.
  await page.call(APP, () => {
    const key = document.querySelector('.composer button[title="Attach files"]');
    key.focus();
    key.click();
  });
  await asks(true);
  await page.call(KERNEL, click, "header aside button", "Cancel");
  await page.waitFor(APP, "the keyboard in the message box a third time", () => document.hasFocus() && document.activeElement === document.querySelector(".composer textarea"));
  assert.equal((await box()).caret, 19);
  await shoot("attached");
  // Nothing of it is left for what is said next.
  await page.call(APP, () => {
    document.querySelector(".composer .chosen button").click();
    const box = document.querySelector(".composer textarea");
    box.value = "";
    box.dispatchEvent(new Event("input"));
  });
  step("once a file is chosen, or its window put away, what is typed is the message, with the caret where it was, and no space opens the window again");

  const before = await page.call(APP, rail);
  await page.call(APP, say, "What is the weather?");
  await page.waitFor(KERNEL, "the card", says, CARD, CARD_TITLE);
  await pressOnceFree("dialog.system button", "Later");
  await page.waitFor(APP, "the card that waits", () => document.querySelector(".host-waits")?.checkVisibility());
  assert.equal(await page.call(APP, rail), before, "no page's button moves as a card comes to wait");
  for (const [width, height] of SIZES) {
    await page.resize(width, height);
    await sleep(80);
    await stands(`${width} by ${height}, with a card`, [NAME, "1 card waiting"]);
    await shoot(`${width}x${height}-card`);
  }
  await page.resize(1440, 900);
  await page.call(APP, () => {
    const waits = document.querySelector(".host-waits");
    waits.focus();
    waits.click();
  });
  await page.waitFor(KERNEL, "the card, asked again", says, CARD, CARD_TITLE);
  await pressOnceFree("dialog.system button", "Later");
  await page.waitFor(APP, "the keyboard back at what was pressed", () => document.activeElement === document.querySelector(".host-waits"));
  await page.call(APP, () => document.querySelector(".host-waits").click());
  await page.waitFor(KERNEL, "the card, once more", says, CARD, CARD_TITLE);
  await pressOnceFree("dialog.system button", "Deny");
  await page.waitFor(APP, "no card waiting", () => !document.querySelector(".host-waits").checkVisibility());
  await page.waitFor(APP, "the page to have the keyboard", () => document.activeElement === document.querySelector("main.page"));
  step("a card that was set aside is counted in the strip, moves none of the pages' buttons, and is asked again from there, and the page has the keyboard once it was answered");

  // What the app draws too slowly may be quick in a browser: there is a way there, which the host asks about as about any other page.
  // Nothing lies on this thread's canvas, so it is opened by its way in the thread's head.
  await page.call(APP, click, ".thread-head button", "Canvas");
  await page.waitFor(APP, "the canvas, opened by hand", () => document.querySelector(".cv-lens")?.checkVisibility() === true);
  await page.call(APP, () => {
    const asks = globalThis.requestAnimationFrame.bind(globalThis);
    let ms = 0;
    globalThis.requestAnimationFrame = (run) => asks(() => run((ms += 120)));
    [...document.querySelectorAll(".cv-lens button")].find((made) => made.textContent === "Voxel").click();
  });
  await page.waitFor(APP, "the world as a still picture", () => document.querySelector(".cv-world-failed").checkVisibility());
  await shoot("too-slow");
  assert.deepEqual(await page.call(APP, () => [...document.querySelectorAll(".cv-world-failed button")].filter((made) => made.checkVisibility()).map((made) => made.textContent)), ["Try 3D again", "Open in your browser", "Back to Studio"]);
  await page.call(APP, click, ".cv-world-failed button", "Open in your browser");
  const { host: its } = new URL(home.origin);
  await page.waitFor(KERNEL, "the host's question", (host) => !document.querySelector("header aside").hidden && document.querySelector("header aside").textContent.includes(`Open ${host} in a new tab?`), its);
  await page.call(KERNEL, click, "header aside button", "Cancel");
  step("what is drawn too slowly here is opened in the person's browser from where it stands");

  // ── nothing was said yet, and nobody is its Aqua, or its Aqua has no key ─
  const LENT = "There is no key for api.openai.com, the address of the model. “Studio’s model”, which @bob shares with you, is for models.studio.test. Choose a model at that address under Your Aqua, or get a key for api.openai.com.";
  /** What stands first in the CYFR at `host`, to each. */
  const FIRST = (host) => ({
    runs: ["Welcome, @me.", "A secure alchemy lab for your circle — human and agent", "Connect a program or an API key so your Aqua can reply. OpenCode is free and needs no account.", ["Set up your Aqua"]],
    guest: ["Welcome, @me.", `This is ${host}. @bob invited you.`, "Your Aqua needs a program or an API key to reply. Use OpenCode for free with no account, or ask @bob for a key.", ["Ask @bob for one", "Set up your Aqua"]],
    lent: ["Welcome, @me.", `This is ${host}. @bob invited you.`, `${LENT} Then write below.`, ["Set up your Aqua"]],
  });
  /** What was said waits where nobody is the Aqua, and is not answered where the one who is has no key. */
  const KEPT = "Your Aqua isn’t set up yet. Set it up under Settings → Your Aqua. Your message is kept, and is answered then.";
  const UNANSWERED = {
    runs: [KEPT, "Set up your Aqua"],
    guest: [KEPT, "Set up your Aqua"],
    lent: [`Ada couldn’t answer. ${LENT} Then ask again.`, "Open Your Aqua"],
  };
  /** A CYFR in which nothing was said yet, as `who` meets it: what stands first, and what the first thing they say comes to. Nobody is the Aqua of who runs it and of a guest. Whoever was lent a key has one, which has no key where its model is asked. */
  const keyless = async (who) => {
    const home = keep(await stubHome({ dist: fileURLToPath(new URL("../dist", import.meta.url)), unused: true, ...(who === "lent" && { crew: ["ada"], keyless: true, lent: true }), guest: who !== "runs" }));
    const at = keep(await browser({ flags: ["--enable-unsafe-swiftshader"] }));
    await at.devtools("Page.addScriptToEvaluateOnNewDocument", { source: `if (top === self) (${barless})();` });
    await at.resize(1440, 900);
    await at.goto(`${home.origin}/login`);
    await at.waitFor(KERNEL, "the sign-in button", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
    await at.call(KERNEL, () => [...document.querySelectorAll("button")].find((made) => made.textContent === "Sign in").click());
    await person(at, KERNEL).sign();
    const first = () => {
      const told = document.querySelector(".message-empty .first");
      const seen = (made) => made.checkVisibility();
      const says = [...(told?.querySelectorAll("p") ?? [])].map((made) => made.textContent).filter(Boolean);
      return told?.checkVisibility() ? [told.querySelector("h2").textContent, says[0], says.at(-1), [...told.querySelectorAll(".acts > button")].filter(seen).map((made) => made.textContent).slice(0, 2)] : undefined;
    };
    const stands = FIRST(new URL(home.origin).host)[who];
    await at.waitFor(APP, "what stands first", (says) => document.querySelector(".message-empty .first")?.textContent.includes(says), stands[2]);
    assert.deepEqual(await at.call(APP, first), stands, who);
    assert.deepEqual(await at.call(APP, () => [...document.querySelectorAll(".people-here > li")].map((made) => made.textContent)), who === "runs" ? [] : ["@bobMessage"], who);
    for (const [width, height] of [[1024, 600], [400, 640], [1440, 900]]) {
      await at.resize(width, height);
      await sleep(80);
      assert.deepEqual(await at.call(APP, wide), [], `${width} by ${height}`);
      await shoot(`first-${who}-${width}x${height}`, at);
    }
    await at.call(APP, say, "Hello, where do I find Mira?");
    // What waits stands in the thread, and what was not answered is said of its turn.
    const turn = (of) => {
      const told = document.querySelector(of);
      const keys = [...(told?.querySelectorAll("button") ?? [])].map((made) => made.textContent);
      return told?.checkVisibility() && keys.length > 0 ? [keys.reduce((said, key) => said.replace(key, ""), told.textContent), keys] : undefined;
    };
    const told = who === "lent" ? ".turn" : ".said > li.waits:last-child";
    await at.waitFor(APP, "why it didn’t answer", turn, told);
    const [says, way] = UNANSWERED[who];
    assert.deepEqual(await at.call(APP, turn, told), [says, [way]], who);
    await shoot(`unanswered-${who}`, at);
    assert.deepEqual(at.troubles.filter((trouble) => !/favicon\.ico|focus-without-user-activation/.test(trouble)), [], "no error of Prism's own");
  };
  await keyless("runs");
  step("whoever runs the CYFR is told to set up their Aqua before anything is said, and that what they say waits while nobody is it");
  await keyless("guest");
  step("a guest is told whom to ask for a key, whoever invited them, and that what they say waits while nobody is their Aqua");
  await keyless("lent");
  step("whoever was lent a key that is for another address is told which it is, who shares it, where their Aqua's model is asked, and the way to choose another");

  assert.deepEqual(page.troubles.filter((trouble) => !/favicon\.ico|focus-without-user-activation/.test(trouble)), [], "no error of Prism's own");
  console.log(`\n${passed} steps passed`);
});
