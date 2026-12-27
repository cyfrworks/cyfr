// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Prism's slice in a real browser, against the stub home with the headers a
// home sends: a person signs in, stores a secret and a bot's token and pairs
// a chat, each under a signature, sends a message and answers its card,
// opens the seed tincture, whose shipped files run as they are, answers each
// other kind of card, is signed out, and comes back by a device's ticket.
// Along the way each ring is asked for what it must not have.
//
//   node build.mjs && node test/proof.mjs

import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";

import { stubHome } from "../kernel/test/stub-home.ts";
import { browser, click, proof, says, within } from "./browser.mjs";
import { ACCOUNT, APP, CARD, FORM, GUARD_MS, TINCTURE, fill, lookUp, person, say } from "./person.mjs";

const at = (path) => fileURLToPath(new URL(path, import.meta.url));
const SEED = at("../../../seed/entries/local/t/weather-lookup/0.5.0");
const SECRET = "sk-test-not-a-real-key-4729";
const TOKEN = "4729:test-not-a-real-bot-token";
const KERNEL = /^http:\/\/127\.0\.0\.1:\d+\/(login)?(#.*)?$/;

/** The home, the browser's page and what a person does in it: the proof's, from when it begins. */
let home, page, answer, sign, store;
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

async function slice() {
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
  assert.equal(await page.call(KERNEL, () => location.pathname + location.hash + document.cookie), "/");
  step("sign-in goes to the account's pages and back; the address is the home's own, the fragment is cleared and no script reads the session");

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
  assert.deepEqual(await page.call(KERNEL, () => [...document.querySelectorAll("dialog.form option")].map((option) => option.textContent)), ["Telegram", "Slack", "Discord", "WhatsApp", "Telegram bot"]);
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

  // ── a card left to be signed, and Back ─────────────────────
  await page.call(APP, click, "button", "Add a credential");
  await page.waitFor(KERNEL, "the secret form", says, FORM, "Add a credential");
  await page.call(KERNEL, fill, "api_key", "Unused", SECRET, "api.example.com");
  await answer("Store this credential", "Sign");
  await page.waitFor(ACCOUNT, "the account's sign page", () => document.getElementById("sign") !== null);
  await page.call(ACCOUNT, () => history.back());
  await page.waitFor(KERNEL, "the card, back from the account's page", says, CARD, "Store this credential");
  await page.waitFor(KERNEL, "the socket back", () => document.querySelector("header p").textContent === "");
  await page.call(KERNEL, click, "dialog.system button", "Cancel");
  await page.waitFor(KERNEL, "the card cancelled", () => !document.querySelector("dialog.system").open);
  assert.equal(home.opened.length, 2);
  step("back from the account's page without signing, the card is still answered: it is cancelled, and nothing is stored");

  // ── no form over a card ────────────────────────────────────
  await page.waitFor(APP, "the thread view", () => document.querySelector("textarea") !== null);
  await page.call(APP, click, "button", "Pair a chat");
  await page.waitFor(KERNEL, "the pairing form", says, FORM, "Pair a chat");
  const waits = home.raise({ kind: "line", title: "Send a request?", verdicts: ["deny", "allow_once", "allow_always"] });
  await page.waitFor(KERNEL, "a card over the form", says, CARD, "Send a request?");
  const onTop = () => {
    const at = (made) => {
      const { x, y, width, height } = made.getBoundingClientRect();
      return document.elementFromPoint(x + width / 2, y + height / 2);
    };
    return [...document.querySelectorAll("dialog.form button")].every((made) => at(made) !== made) && [...document.querySelectorAll("dialog.system button")].every((made) => at(made) === made);
  };
  assert.equal(await page.call(KERNEL, onTop), true, "the card is over the form, and the form's buttons take no click");
  await page.call(APP, click, "button", "Add a credential");
  await sleep(150);
  assert.equal(await page.call(KERNEL, says, FORM, "Pair a chat"), true, "the application opens no other form while a card waits");
  await page.call(KERNEL, () => document.querySelector("dialog.form").close());
  await page.call(APP, click, "button", "Add a credential");
  await sleep(150);
  assert.equal(await page.call(KERNEL, () => document.querySelector("dialog.form").open), false, "nor any form at all");
  // It has stood for its guard since it was shown: the form beneath it closing is nothing to it.
  await sleep(GUARD_MS);
  await page.call(KERNEL, click, "dialog.system button", "Allow once");
  assert.equal(await within(waits, "the card's answer at the home"), "allow_once");
  await page.waitFor(KERNEL, "the card answered", () => !document.querySelector("dialog.system").open);
  step("a card is shown over an open form and takes the clicks, and the application opens no form while a card waits");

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

  // Escape closes a dialog whatever its page says, pressed again or before anything else was: a card comes straight back.
  const kept = home.raise({ kind: "line", title: "Send a request?", verdicts: ["deny", "allow_once", "allow_always"] });
  await page.waitFor(KERNEL, "the card", says, CARD, "Send a request?");
  const standing = () => {
    const dialog = document.querySelector("dialog.system");
    return [dialog.open, dialog.matches(":modal"), dialog.querySelector("h2").textContent, document.activeElement?.className];
  };
  for (let press = 1; press <= 3; press++) {
    for (const type of ["keyDown", "keyUp"]) await page.devtools("Input.dispatchKeyEvent", { type, key: "Escape", code: "Escape", windowsVirtualKeyCode: 27 });
    await sleep(60);
    assert.deepEqual(await page.call(KERNEL, standing), [true, true, "Send a request?", "safe"], `after Escape ${press}`);
  }
  await page.call(KERNEL, click, "dialog.system button", "Allow once");
  await sleep(100);
  assert.equal(await page.call(KERNEL, says, CARD, "Send a request?"), true, "a card that just came back takes no approving click");
  await sleep(GUARD_MS);
  await page.call(KERNEL, click, "dialog.system button", "Allow once");
  assert.equal(await within(kept, "the card's answer at the home"), "allow_once");
  await page.waitFor(KERNEL, "the card answered", () => !document.querySelector("dialog.system").open);
  step("Escape pressed three times closes no card: it stays asked, in the top layer, and is answered after its guard");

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

  // ── the other kinds of card ────────────────────────────────
  const payload = '{"to":"sam@example.com","body":"<img src=x onerror=alert(1)>"}';
  const ask = home.raise({ kind: "ask", title: "Send an email", sentence: "Tell Sam the build is green", verdicts: ["deny", "allow_once", "allow_always"], payload });
  const request = home.raise({ kind: "frame_request", title: "Send a message as you?", verdicts: ["deny", "approve"], app: "t:local.weather-lookup:0.5.0", operation: "message.send", payload: '{"body":"hi"}' });
  const restored = home.raise({ kind: "restore_checklist", title: "Your CYFR was restored", sentence: "These were suspended.", facts: [{ label: "Credential", value: "OpenAI", untrusted: false }], verdicts: ["dismiss"] });
  const drawn = () => [document.querySelector("dialog.system").className, ...[...document.querySelectorAll("dialog.system > :is(p.from, code, pre), dialog.system button")].map((made) => made.textContent)];
  await page.waitFor(KERNEL, "the ask", says, CARD, "Send an email");
  assert.deepEqual(await page.call(KERNEL, drawn), ["system ask", payload, "Deny", "Allow once", "Always allow"]);
  assert.equal(await page.call(KERNEL, () => document.querySelector("dialog.system img")), null);
  await answer("Send an email", "Allow once");
  await page.waitFor(KERNEL, "the app's request", says, CARD, "Send a message as you?");
  assert.deepEqual(await page.call(KERNEL, drawn), ["system frame_request", "t:local.weather-lookup:0.5.0", "message.send", '{"body":"hi"}', "Deny", "Approve"]);
  await answer("Send a message as you?", "Approve");
  await page.waitFor(KERNEL, "the checklist", says, CARD, "Your CYFR was restored");
  assert.deepEqual(await page.call(KERNEL, drawn), ["system restore_checklist", "Dismiss"]);
  assert.equal(await page.call(KERNEL, () => document.activeElement?.textContent), "Dismiss");
  await page.call(KERNEL, click, "dialog.system button", "Dismiss");
  assert.deepEqual(await within(Promise.all([ask, request, restored]), "the three cards' answers at the home"), ["allow_once", "approve", "dismiss"]);
  await page.waitFor(KERNEL, "no card", () => !document.querySelector("dialog.system").open);
  step("an ask, an app's request and a restore's checklist are each drawn as text with their own answers, and settled by the kernel");

  // ── the session ends, and comes back by a device's ticket ──
  await page.call(APP, click, "button", "Open Weather Lookup");
  await page.waitFor(KERNEL, "the frame", () => document.querySelector("iframe.tincture") !== null);
  await page.call(APP, click, "button", "Add a credential");
  await page.waitFor(KERNEL, "the secret form", says, FORM, "Add a credential");
  await page.call(KERNEL, (secret) => void (document.querySelector("dialog.form input[type=password]").value = secret), SECRET);
  void home.raise({ kind: "line", title: "Send your OpenAI key?", verdicts: ["deny", "allow_once"] });
  await page.waitFor(KERNEL, "a card over the form", says, CARD, "Send your OpenAI key?");
  home.signOut();
  await page.waitFor(KERNEL, "sign-in", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
  const left = () => [document.querySelectorAll("iframe").length, document.querySelectorAll("dialog[open]").length, document.querySelectorAll("dialog.form input").length, document.querySelector("header p").textContent];
  assert.deepEqual(await page.call(KERNEL, left), [0, 0, 0, "Sign in to open your CYFR."]);
  await sleep(600);
  assert.deepEqual(await page.call(KERNEL, left), [0, 0, 0, "Sign in to open your CYFR."]);
  step("a revoke ends the session at once: no frame, no card, no form nor what was typed in it, and nothing is opened again");

  const ticket = home.ticket();
  await page.goto(`${home.origin}/auth/device/complete#${ticket}`);
  await page.waitFor(KERNEL, "the application, by the ticket", () => document.querySelector("iframe.app") !== null);
  assert.equal(await page.call(KERNEL, () => location.pathname + location.hash + document.cookie + JSON.stringify(sessionStorage)), "/{}");
  const again = await fetch(`${home.origin}/auth/device/complete`, { method: "POST", headers: { origin: home.origin, "content-type": "application/x-www-form-urlencoded" }, body: `ticket=${ticket}` });
  assert.equal(again.status, 403);
  // A ticket that was spent, in a browser whose cookie is still a session's: it is not unlocked, and that session is not opened in its place.
  const UNLOCK = /^http:\/\/127\.0\.0\.1:\d+\/auth\/device\/complete$/;
  await page.goto(`${home.origin}/auth/device/complete#${ticket}`);
  await page.waitFor(UNLOCK, "the refusal said", () => document.querySelector("header p").textContent === "Not unlocked");
  await sleep(300);
  assert.deepEqual(await page.call(UNLOCK, () => [location.hash, document.querySelectorAll("iframe").length]), ["", 0]);
  await page.goto(`${home.origin}/`);
  await page.waitFor(KERNEL, "the application, by the session", () => document.querySelector("iframe.app") !== null);
  step("a device's ticket is redeemed once for a session, from the fragment of the page a device sends its browser to, and is kept nowhere; spent, it unlocks nothing");

  // What the probes above provoked on purpose, a browser's own favicon request, the
  // ticket that was none, the socket of the page a browser kept while its person was
  // away, the application's own complaint that the form it asked for over a card was
  // refused, and the seed tincture's focus at load, which a frame is not given:
  // nothing else.
  const provoked = /TrustedHTML|Content Security Policy|favicon\.ico|focus-without-user-activation|403 \(Forbidden\) \S+\/auth\/device\/complete|Page entered Back-Forward Cache|^Refused: Answer what your CYFR asks you first\./;
  const own = page.troubles.filter((trouble) => !provoked.test(trouble));
  assert.deepEqual(own, [], "no error of Prism's own");
  console.log(`\n${passed.length} steps passed`);
}

// Its home and its browser are ended however it goes: done, failed, out of time or told to stop.
await proof(async (keep) => {
  home = keep(await stubHome({ dist: at("../dist"), tincture: SEED }));
  page = keep(await browser());
  ({ answer, sign, store } = person(page, KERNEL));
  await slice().catch((why) => {
    console.error(`\nFAILED after ${passed.length} steps`);
    console.error(page.troubles.join("\n"));
    throw why;
  });
});
