// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Prism's slice in a real browser, against the stub home with the headers a
// home sends: a person signs in, stores a secret and a bot's token and pairs
// a chat, each under a signature, sends a message and answers its card, and
// opens the seed tincture, whose shipped files run as they are. Along the
// way each ring is asked for what it must not have.
//
//   node build.mjs && node test/proof.mjs

import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";

import { stubHome } from "../kernel/test/stub-home.ts";
import { browser, click, says } from "./browser.mjs";

const at = (path) => fileURLToPath(new URL(path, import.meta.url));
const SEED = at("../../../seed/entries/local/t/weather-lookup/0.5.0");
const SECRET = "sk-test-not-a-real-key-4729";
const TOKEN = "4729:test-not-a-real-bot-token";
const KERNEL = /^http:\/\/127\.0\.0\.1:\d+\/(login)?(#.*)?$/;
const ACCOUNT = /\/account\/sign/;
const APP = /\/_app\//;
const TINCTURE = /\/_t\//;
const CARD = "dialog.system[open] h2";
const FORM = "dialog.form[open] h2";
const GUARD_MS = 400;

const home = await stubHome({ dist: at("../dist"), tincture: SEED });
const page = await browser();
const passed = [];
const step = (what) => {
  passed.push(what);
  console.log(`ok  ${what}`);
};
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const sha = (bytes) => createHash("sha256").update(bytes).digest("hex");

/** What `fn(...args)` throws or rejects with in the page at `where`, by name, or "allowed". */
const tried = (where, fn, ...args) =>
  page.call(where, fn, ...args).then(
    () => "allowed",
    (why) => why.message.split(":")[0],
  );

/** In the kernel: watches the open card for `ms`, frame by frame, and says how it stood. */
async function watched(ms) {
  const dialog = document.querySelector("dialog.system");
  const place = () => JSON.stringify(dialog.getBoundingClientRect());
  const first = place();
  const seen = { frames: 0, moved: false, hidden: false };
  const until = performance.now() + ms;
  while (performance.now() < until) {
    await new Promise(requestAnimationFrame);
    seen.frames++;
    seen.moved ||= place() !== first;
    seen.hidden ||= !dialog.open || !dialog.matches(":modal") || document.visibilityState !== "visible" || !dialog.checkVisibility({ opacityProperty: true, visibilityProperty: true });
  }
  const { x, y, width, height } = dialog.getBoundingClientRect();
  return { ...seen, inView: x >= 0 && y >= 0 && x + width <= innerWidth && y + height <= innerHeight, top: document.elementFromPoint(x + 4, y + 4) === dialog };
}

/** Signs on the account's page, and waits to be back at the home's kernel document. */
async function sign() {
  await page.waitFor(ACCOUNT, "the account's sign page", () => document.getElementById("sign") !== null);
  await page.call(ACCOUNT, () => document.getElementById("sign").click());
  await page.waitFor(KERNEL, "the application, back from signing", () => location.pathname === "/login" && document.querySelector("iframe.app") !== null);
}

/**
 * Answers the card titled `card` with the approving answer `label`: at once,
 * which is not taken; then, the card having stood still and in sight for the
 * whole of its guard, again, which is.
 */
async function answer(card, label) {
  await page.waitFor(KERNEL, `the card "${card}"`, says, CARD, card);
  assert.equal(await page.call(KERNEL, () => document.activeElement?.className), "safe", "the safe answer has the focus");
  assert.equal(await page.call(KERNEL, click, "dialog.system button", label), true);
  const stood = await page.call(KERNEL, watched, GUARD_MS);
  assert.ok(stood.frames >= 5, "the card was watched frame by frame");
  assert.deepEqual({ ...stood, frames: 0 }, { frames: 0, moved: false, hidden: false, inView: true, top: true }, "the card stood still, in sight and on top for its guard");
  assert.equal(await page.call(KERNEL, says, CARD, card), true, "an approving click inside the guard is not taken");
  await page.call(KERNEL, click, "dialog.system button", label);
}

/** Fills the kernel's secret form and submits it. */
function fill(kind, name, secret, hosts) {
  const [named, typed, to] = document.querySelectorAll("dialog.form input");
  document.querySelector("dialog.form select").value = kind;
  named.value = name;
  typed.value = secret;
  to.value = hosts;
  document.querySelector("dialog.form form").requestSubmit();
}

/** Stores a credential through the application's button, the kernel's form and a signature. */
async function store(kind, name, secret, hosts) {
  await page.waitFor(APP, "the thread view", () => document.querySelector("textarea") !== null);
  await page.call(APP, click, "button", "Add a credential");
  await page.waitFor(KERNEL, "the secret form", says, FORM, "Add a credential");
  await page.call(KERNEL, fill, kind, name, secret, hosts);
  await answer("Store this credential", "Sign");
  await sign();
  await page.waitFor(KERNEL, "the stored notice", says, FORM, "Stored");
  await page.call(KERNEL, click, "dialog.form button", "Close");
}

/** In the application: says `text` in the thread. */
function say(text) {
  document.querySelector("textarea").value = text;
  document.querySelector("button.send").click();
}

/** In the tincture: looks `city` up. */
function lookUp(city) {
  document.getElementById("weather-card").classList.add("hidden");
  document.getElementById("city-input").value = city;
  document.getElementById("search-btn").click();
}

try {
  // ── Ring 1: the kernel document ────────────────────────────
  await page.goto(`${home.origin}/login`);
  await page.waitFor(KERNEL, "the sign-in button", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
  assert.equal(await page.call(KERNEL, () => document.documentElement.getAttribute("data-account-directory")), home.accounts);
  assert.equal(await page.call(KERNEL, () => document.querySelector("iframe")), null);
  step("the kernel document names its account directory, and with no session shows sign-in and no frame");

  assert.equal(await tried(KERNEL, () => document.body.insertAdjacentHTML("beforeend", "<b>x</b>")), "TypeError");
  assert.equal(await tried(KERNEL, () => void (document.createElement("div").innerHTML = "<b>x</b>")), "TypeError");
  assert.equal(await page.call(KERNEL, () => getComputedStyle(document.querySelector("main")).position), "relative");
  step("Trusted Types refuse every HTML sink in the kernel document, and its stylesheet is adopted under its policy");

  await page.call(KERNEL, click, "button", "Sign in");
  await sign();
  assert.equal(await page.call(KERNEL, () => location.hash + document.cookie), "");
  step("sign-in goes to the account's pages and back to /login; the fragment is cleared and no script reads the session");

  // ── Ring 2: the application's frame ────────────────────────
  await page.waitFor(APP, "the thread view", () => document.querySelector("textarea") !== null);
  const sandboxOf = (selector) => {
    const { sandbox, allow } = document.querySelector(selector);
    return [sandbox.value, allow];
  };
  assert.deepEqual(await page.call(KERNEL, sandboxOf, "iframe.app"), ["allow-scripts", ""]);
  assert.equal(await page.call(APP, () => origin), "null");
  assert.equal(await tried(APP, () => document.cookie), "SecurityError");
  assert.equal(await tried(APP, () => localStorage), "SecurityError");
  assert.equal(await tried(APP, () => parent.document), "SecurityError");
  assert.equal(await tried(APP, (url) => fetch(url), `${home.origin}/`), "TypeError");
  const dial = (url) =>
    new Promise((opened, refused) => {
      const socket = new WebSocket(url);
      socket.onopen = opened;
      socket.onerror = () => refused(new TypeError("refused"));
    });
  assert.equal(await tried(APP, dial, `${home.origin.replace("http", "ws")}/sync`), "TypeError");
  step("the application runs in an opaque origin: no cookie, storage, parent, fetch or socket");

  // ── a secret, sealed in the kernel and signed for ──────────
  await store("api_key", "OpenAI", SECRET, "api.openai.com");
  assert.deepEqual(home.opened.map(({ fields, binding }) => [fields, binding.destination.hosts, binding.kind]), [[{ value: SECRET }, ["api.openai.com"], "api_key"]]);
  assert.equal(home.heard.join("\n").includes(SECRET), false);
  assert.equal(await page.call(KERNEL, (secret) => JSON.stringify(sessionStorage).includes(secret), SECRET), false);
  step("a secret typed in the kernel's form is sealed there, signed for on the account's pages, and opened only by the teller");

  // ── a chat, paired with a bot's own credential ─────────────
  await page.waitFor(APP, "the thread view", () => document.querySelector("textarea") !== null);
  await page.call(APP, click, "button", "Pair a chat");
  await page.waitFor(KERNEL, "the pairing form", says, FORM, "Pair a chat");
  assert.equal(await page.call(KERNEL, () => document.querySelectorAll("dialog.form select, dialog.form button.approve").length), 0);
  await page.call(KERNEL, click, "dialog.form button", "Cancel");
  step("an API key is no bot: with no chat credential stored, there is nothing to pair");

  await store("chat", "Telegram bot", TOKEN, "api.telegram.org");
  assert.deepEqual(home.opened.map(({ fields, binding }) => [fields.value, binding.kind]), [[SECRET, "api_key"], [TOKEN, "chat"]]);
  await page.waitFor(APP, "the thread view", () => document.querySelector("textarea") !== null);
  await page.call(APP, click, "button", "Pair a chat");
  await page.waitFor(KERNEL, "the pairing form", says, FORM, "Pair a chat");
  assert.deepEqual(await page.call(KERNEL, () => [...document.querySelectorAll("dialog.form option")].map((option) => option.textContent)), ["Telegram", "Telegram bot"]);
  await page.call(KERNEL, () => document.querySelector("dialog.form form").requestSubmit());
  await answer("Pair a chat", "Sign");
  await sign();
  await page.waitFor(KERNEL, "the pairing code", says, FORM, "Send this code to your bot");
  assert.equal(await page.call(KERNEL, () => document.querySelector("dialog.form p").textContent), "PAIR-4729");
  await page.waitFor(APP, "the thread view", () => document.querySelector("textarea") !== null);
  assert.equal(await page.call(APP, () => document.documentElement.innerHTML.includes("PAIR-4729")), false);
  await page.call(KERNEL, click, "dialog.form button", "Close");
  const pairings = home.heard.map((text) => JSON.parse(text)).filter(({ op, confirmation }) => op === "channel.pair" && confirmation);
  assert.equal(pairings.length, 1);
  step("a bot's token is stored as a chat credential of its own, and a chat is paired with it once, its code shown by the kernel alone");

  // ── a message, its turn, and its line card ─────────────────
  await page.call(APP, say, "What is the weather?");
  await page.waitFor(APP, "the turn working", () => document.querySelector(".turn").textContent.includes("working"));
  await answer("Send your OpenAI key?", "Allow once");
  await page.waitFor(APP, "the Aqua's answer", () => document.querySelectorAll(".said li").length === 2);
  assert.deepEqual(await page.call(APP, () => [...document.querySelectorAll(".said li")].map((said) => [said.className, said.textContent])), [
    ["mine", "What is the weather?"],
    ["theirs", "You said: What is the weather?"],
  ]);
  assert.equal(await page.call(KERNEL, () => document.querySelector("dialog.system").open), false);
  step("a message is sent and its turn streams; the line card stands still for its guard, and is settled by the kernel");

  await page.call(APP, say, "And tomorrow?");
  await page.waitFor(KERNEL, "the card", says, CARD, "Send your OpenAI key?");
  assert.equal(await page.call(APP, () => document.querySelector(".asking").hidden), false);
  await page.call(APP, click, "button", "Stop");
  await page.waitFor(KERNEL, "the withdrawn card to close", () => !document.querySelector("dialog.system").open);
  await page.waitFor(APP, "the turn over", () => document.querySelector(".turn").textContent === "");
  step("a turn waiting at a card is stopped from the thread, and its card is withdrawn");

  // A card that moves is not answered where it lands: its guard starts anew.
  await page.call(APP, say, "And the day after?");
  await page.waitFor(KERNEL, "the card", says, CARD, "Send your OpenAI key?");
  await sleep(GUARD_MS + 50);
  const placed = () => JSON.stringify(document.querySelector("dialog.system").getBoundingClientRect());
  const before = await page.call(KERNEL, placed);
  await page.resize(1000, 700);
  await page.waitFor(KERNEL, "the card moved", (was) => JSON.stringify(document.querySelector("dialog.system").getBoundingClientRect()) !== was, before);
  await page.call(KERNEL, click, "dialog.system button", "Allow once");
  await sleep(100);
  assert.equal(await page.call(KERNEL, says, CARD, "Send your OpenAI key?"), true, "a click on a card that just moved is not taken");
  await answer("Send your OpenAI key?", "Allow once");
  await page.waitFor(KERNEL, "the card answered", () => !document.querySelector("dialog.system").open);
  await page.resize(1280, 900);
  step("a card that moved under the pointer takes no approving click until it has stood still again");

  // ── Ring 3: the seed tincture, as shipped ──────────────────
  await page.call(APP, click, "button", "Open Weather Lookup");
  await page.waitFor(TINCTURE, "the tincture's page with its SDK", () => typeof cyfr?.invoke === "function" && document.getElementById("city-input") !== null);
  const src = await page.call(KERNEL, () => document.querySelector("iframe.tincture").getAttribute("src"));
  for (const file of ["app.js", "style.css", "cyfr-manifest.json"]) {
    const served = Buffer.from(await (await fetch(`${home.origin}${src.replace("index.html", file)}`)).arrayBuffer());
    assert.equal(sha(served), sha(await readFile(`${SEED}/${file}`)), file);
  }
  const shipped = await readFile(`${SEED}/index.html`, "utf8");
  const entry = await fetch(`${home.origin}${src}`);
  const sdk = JSON.parse(await readFile(at("../dist/manifest.json"), "utf8")).sdk.script;
  assert.equal((await entry.text()).replace(`\n  <script src="/${sdk}"></script>`, ""), shipped);
  // The frame's policy names the SDK's one hashed script, and no directory of scripts.
  assert.match(entry.headers.get("content-security-policy"), new RegExp(`script-src ${home.origin}/_t/frm_[0-9a-f-]+/ ${home.origin}/${sdk};`));
  assert.deepEqual(await page.call(KERNEL, sandboxOf, "iframe.tincture"), ["allow-scripts", ""]);
  assert.equal(await page.call(TINCTURE, () => origin), "null");
  assert.match(await page.call(TINCTURE, () => cyfr.frame), /^frm_/);
  assert.equal(await tried(TINCTURE, () => document.cookie), "SecurityError");
  assert.equal(await tried(TINCTURE, () => parent.document), "SecurityError");
  assert.equal(await tried(TINCTURE, (url) => fetch(url), "https://wttr.in/Paris?format=j1"), "TypeError");
  assert.equal(await tried(TINCTURE, (url) => fetch(url), `${home.origin}/`), "TypeError");
  step("the seed tincture's files are served byte for byte, with the SDK's hashed script before its own, in an opaque frame with no way out");

  const weather = () => ["city-name", "temp-c", "weather-desc"].map((id) => document.getElementById(id).textContent);
  const shown = () => !document.getElementById("weather-card").classList.contains("hidden");
  await page.waitFor(KERNEL, "the frame placed", () => !document.querySelector("iframe.tincture").hidden);
  await page.call(TINCTURE, lookUp, "Paris");
  await answer("Let Weather Lookup reach wttr.in?", "Allow once");
  await page.waitFor(TINCTURE, "the weather", shown);
  assert.deepEqual(await page.call(TINCTURE, weather), ["Paris, France", "18°C", "Partly cloudy"]);
  const invoked = () => home.heard.map((text) => JSON.parse(text)).filter(({ t, msg }) => t === "frame" && msg.t === "invoke");
  assert.deepEqual(invoked().map(({ msg }) => [msg.ref, msg.fn, msg.args]), [["r:local.http:2.0.4", "api#fetch", { url: "https://wttr.in/Paris?format=j1" }]]);
  step("its cyfr.invoke of r:local.http:2.0.4 runs over its port, the kernel and /sync's frame path, behind a card");

  // ── the socket, with the frame still open ──────────────────
  await page.call(TINCTURE, lookUp, "Paris");
  await page.waitFor(KERNEL, "the card", says, CARD, "Let Weather Lookup reach wttr.in?");
  await home.reload();
  await page.waitFor(TINCTURE, "the lost call said", () => document.getElementById("error-msg").textContent.includes("answer was lost") && !document.getElementById("error-state").classList.contains("hidden"));
  await page.waitFor(KERNEL, "the socket back", () => document.querySelector("header p").textContent === "");
  assert.equal(await page.call(KERNEL, () => document.querySelector("iframe.tincture").getAttribute("src")), src);
  await page.call(KERNEL, click, "dialog.system button", "Deny");
  await page.waitFor(KERNEL, "the old card answered", () => !document.querySelector("dialog.system").open);
  await page.call(TINCTURE, lookUp, "Paris");
  await answer("Let Weather Lookup reach wttr.in?", "Allow once");
  await page.waitFor(TINCTURE, "the weather again", shown);
  assert.equal(invoked().length, 3);
  step("a dropped socket is said at once and comes back without a reload; the open frame hears its lost call was lost, and asks again");

  await page.call(APP, click, ".pane button", "Close");
  await page.waitFor(KERNEL, "the frame closed", () => document.querySelector("iframe.tincture") === null);
  step("the application closes the frame, and the kernel ends it");

  // What the probes above provoked on purpose, a browser's own favicon request, and
  // the seed tincture's focus at load, which a frame is not given: nothing else.
  const provoked = /TrustedHTML|Content Security Policy|favicon\.ico|focus-without-user-activation/;
  const own = page.troubles.filter((trouble) => !provoked.test(trouble));
  assert.deepEqual(own, [], "no error of Prism's own");
  console.log(`\n${passed.length} steps passed`);
} catch (why) {
  console.error(`\nFAILED after ${passed.length} steps`);
  console.error(why);
  console.error(page.troubles.join("\n"));
  process.exitCode = 1;
} finally {
  await page.close();
  await home.close();
}
