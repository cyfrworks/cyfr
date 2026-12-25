// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Prism's slice in a real browser, against the stub home with the headers a
// home sends: a person signs in, stores a secret and pairs a chat under a
// signature each, sends a message and answers its card, and opens the seed
// tincture, whose shipped files run as they are. Along the way each ring
// is asked for what it must not have.
//
//   node build.mjs && node test/proof.mjs

import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";

import { stubHome } from "../kernel/test/stub-home.ts";
import { browser, click } from "./browser.mjs";

const at = (path) => fileURLToPath(new URL(path, import.meta.url));
const SEED = at("../../../seed/entries/local/t/weather-lookup/0.5.0");
const SECRET = "sk-test-not-a-real-key-4729";
const KERNEL = /^http:\/\/127\.0\.0\.1:\d+\/(#.*)?$/;
const ACCOUNT = /\/account\/sign/;
const APP = /\/_app\//;
const TINCTURE = /\/_t\//;

const home = await stubHome({ dist: at("../dist"), tincture: SEED });
const page = await browser();
const passed = [];
const step = (what) => {
  passed.push(what);
  console.log(`ok  ${what}`);
};

/** What `expression` throws or rejects with in the page at `where`, by name, or "allowed". */
const tried = (where, expression) =>
  page.evaluate(where, `(async () => { try { await (${expression}); return "allowed"; } catch (why) { return why.name; } })()`);
const sha = (bytes) => createHash("sha256").update(bytes).digest("hex");
const title = (name) => `document.querySelector("dialog.${name}[open] h2")?.textContent`;

/** Signs on the account's page, and waits to be back at the home. */
async function sign() {
  await page.waitFor(ACCOUNT, `document.getElementById("sign") !== null`);
  await page.evaluate(ACCOUNT, `document.getElementById("sign").click()`);
  await page.waitFor(KERNEL, `document.querySelector("iframe.app") !== null`, "the application, back from signing");
}

/** Answers the card titled `card`: at once, which is not taken, then after its guard. */
async function answer(card, label) {
  await page.waitFor(KERNEL, `${title("system")} === ${JSON.stringify(card)}`, `the card "${card}"`);
  const safe = await page.evaluate(KERNEL, `document.activeElement?.className`);
  assert.equal(safe, "safe", "the safe answer has the focus");
  assert.equal(await page.evaluate(KERNEL, `document.querySelector("dialog.system").matches(":modal")`), true);
  await page.evaluate(KERNEL, click("dialog.system button", label));
  await new Promise((resolve) => setTimeout(resolve, 150));
  assert.equal(await page.evaluate(KERNEL, title("system")), card, "an approving click inside 400 ms is not taken");
  await new Promise((resolve) => setTimeout(resolve, 300));
  await page.evaluate(KERNEL, click("dialog.system button", label));
}

try {
  // ── Ring 1: the kernel document ────────────────────────────
  await page.goto(`${home.origin}/`);
  await page.waitFor(KERNEL, `[...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden)`, "the sign-in button");
  assert.equal(await page.evaluate(KERNEL, `document.documentElement.getAttribute("data-account-directory")`), home.accounts);
  assert.equal(await page.evaluate(KERNEL, `document.querySelector("iframe")`), null);
  step("the kernel document names its account directory, and with no session shows sign-in and no frame");

  assert.equal(await tried(KERNEL, `document.body.insertAdjacentHTML("beforeend", "<b>x</b>")`), "TypeError");
  assert.equal(await tried(KERNEL, `(document.createElement("div").innerHTML = "<b>x</b>")`), "TypeError");
  assert.equal(await page.evaluate(KERNEL, `getComputedStyle(document.querySelector("main")).position`), "relative");
  step("Trusted Types refuse every HTML sink in the kernel document, and its stylesheet is adopted under its policy");

  await page.evaluate(KERNEL, click("button", "Sign in"));
  await sign();
  assert.equal(await page.evaluate(KERNEL, `location.hash + document.cookie`), "");
  step("sign-in goes to the account's pages and back; the fragment is cleared and no script reads the session");

  // ── Ring 2: the application's frame ────────────────────────
  await page.waitFor(APP, `document.querySelector("textarea") !== null`, "the thread view");
  const frame = await page.evaluate(KERNEL, `(() => { const { sandbox, allow } = document.querySelector("iframe.app"); return [sandbox.value, allow]; })()`);
  assert.deepEqual(frame, ["allow-scripts", ""]);
  assert.equal(await page.evaluate(APP, `origin`), "null");
  assert.equal(await tried(APP, `document.cookie`), "SecurityError");
  assert.equal(await tried(APP, `localStorage`), "SecurityError");
  assert.equal(await tried(APP, `parent.document`), "SecurityError");
  assert.equal(await tried(APP, `fetch("${home.origin}/")`), "TypeError");
  assert.equal(await tried(APP, `new Promise((ok, no) => { const socket = new WebSocket("${home.origin.replace("http", "ws")}/sync"); socket.onopen = ok; socket.onerror = () => no(new TypeError("refused")); })`), "TypeError");
  step("the application runs in an opaque origin: no cookie, storage, parent, fetch or socket");

  // ── a secret, sealed in the kernel and signed for ──────────
  await page.evaluate(APP, click("button", "Add a credential"));
  await page.waitFor(KERNEL, `${title("form")} === "Add a credential"`);
  await page.evaluate(
    KERNEL,
    `(() => { const [name, secret, hosts] = document.querySelectorAll("dialog.form input"); name.value = "OpenAI"; secret.value = ${JSON.stringify(SECRET)}; hosts.value = "api.openai.com"; document.querySelector("dialog.form form").requestSubmit(); })()`,
  );
  await answer("Store this credential", "Sign");
  await sign();
  await page.waitFor(KERNEL, `${title("form")} === "Stored"`);
  assert.deepEqual(home.opened.map(({ fields, binding }) => [fields, binding.destination.hosts, binding.kind]), [[{ value: SECRET }, ["api.openai.com"], "api_key"]]);
  assert.equal(home.heard.join("\n").includes(SECRET), false);
  assert.equal(await page.evaluate(KERNEL, `JSON.stringify(sessionStorage).includes(${JSON.stringify(SECRET)})`), false);
  await page.evaluate(KERNEL, click("dialog.form button", "Close"));
  step("a secret typed in the kernel's form is sealed there, signed for on the account's pages, and opened only by the teller");

  // ── a chat, paired under a second signature ────────────────
  await page.evaluate(
    KERNEL,
    `sessionStorage.setItem("cyfr.entries", JSON.stringify(JSON.parse(sessionStorage.getItem("cyfr.entries")).map((entry) => ({ ...entry, kind: "chat" }))))`,
  );
  await page.waitFor(APP, `document.querySelector("textarea") !== null`);
  await page.evaluate(APP, click("button", "Pair a chat"));
  await page.waitFor(KERNEL, `${title("form")} === "Pair a chat"`);
  await page.evaluate(KERNEL, `document.querySelector("dialog.form form").requestSubmit()`);
  await answer("Pair a chat", "Sign");
  await sign();
  await page.waitFor(KERNEL, `${title("form")} === "Send this code to your bot"`);
  assert.equal(await page.evaluate(KERNEL, `document.querySelector("dialog.form p").textContent`), "PAIR-4729");
  await page.waitFor(APP, `document.querySelector("textarea") !== null`);
  assert.equal(await page.evaluate(APP, `document.documentElement.innerHTML.includes("PAIR-4729")`), false);
  await page.evaluate(KERNEL, click("dialog.form button", "Close"));
  step("a chat is paired under a signature of its own, and its code is shown by the kernel and never to the application");

  // ── a message, its turn, and its line card ─────────────────
  await page.evaluate(APP, `(() => { document.querySelector("textarea").value = "What is the weather?"; document.querySelector("button.send").click(); })()`);
  await page.waitFor(APP, `document.querySelector(".turn").textContent.includes("working")`, "the turn working");
  await answer("Send your OpenAI key?", "Allow once");
  await page.waitFor(APP, `document.querySelectorAll(".said li").length === 2`, "the Aqua's answer");
  assert.deepEqual(await page.evaluate(APP, `[...document.querySelectorAll(".said li")].map((said) => [said.className, said.textContent])`), [
    ["mine", "What is the weather?"],
    ["theirs", "You said: What is the weather?"],
  ]);
  assert.equal(await page.evaluate(KERNEL, `document.querySelector("dialog.system").open`), false);
  step("a message is sent and its turn streams; the line card is rendered and settled by the kernel");

  await page.evaluate(APP, `(() => { document.querySelector("textarea").value = "And tomorrow?"; document.querySelector("button.send").click(); })()`);
  await page.waitFor(KERNEL, `${title("system")} === "Send your OpenAI key?"`);
  assert.equal(await page.evaluate(APP, `document.querySelector(".asking").hidden`), false);
  await page.evaluate(APP, click("button", "Stop"));
  await page.waitFor(KERNEL, `!document.querySelector("dialog.system").open`, "the withdrawn card to close");
  await page.waitFor(APP, `document.querySelector(".turn").textContent === ""`);
  step("a turn waiting at a card is stopped from the thread, and its card is withdrawn");

  // ── Ring 3: the seed tincture, as shipped ──────────────────
  await page.evaluate(APP, click("button", "Open Weather Lookup"));
  await page.waitFor(TINCTURE, `typeof cyfr?.invoke === "function" && document.getElementById("city-input") !== null`, "the tincture's page with its SDK");
  const src = await page.evaluate(KERNEL, `document.querySelector("iframe.tincture").getAttribute("src")`);
  for (const file of ["app.js", "style.css", "cyfr-manifest.json"]) {
    const served = Buffer.from(await (await fetch(`${home.origin}${src.replace("index.html", file)}`)).arrayBuffer());
    assert.equal(sha(served), sha(await readFile(`${SEED}/${file}`)), file);
  }
  const shipped = await readFile(`${SEED}/index.html`, "utf8");
  const served = await (await fetch(`${home.origin}${src}`)).text();
  assert.equal(served.replace(/\n {2}<script src="\/_k\/[0-9a-f]+\.js"><\/script>/, ""), shipped);
  assert.deepEqual(await page.evaluate(KERNEL, `(() => { const { sandbox, allow } = document.querySelector("iframe.tincture"); return [sandbox.value, allow]; })()`), ["allow-scripts", ""]);
  assert.equal(await page.evaluate(TINCTURE, `origin`), "null");
  assert.match(await page.evaluate(TINCTURE, `cyfr.frame`), /^frm_/);
  assert.equal(await tried(TINCTURE, `document.cookie`), "SecurityError");
  assert.equal(await tried(TINCTURE, `parent.document`), "SecurityError");
  assert.equal(await tried(TINCTURE, `fetch("https://wttr.in/Paris?format=j1")`), "TypeError");
  assert.equal(await tried(TINCTURE, `fetch("${home.origin}/")`), "TypeError");
  step("the seed tincture's files are served byte for byte, with the SDK before its script, in an opaque frame with no way out");

  await page.waitFor(KERNEL, `!document.querySelector("iframe.tincture").hidden`, "the frame placed");
  await page.evaluate(TINCTURE, `(() => { document.getElementById("city-input").value = "Paris"; document.getElementById("search-btn").click(); })()`);
  await answer("Let Weather Lookup reach wttr.in?", "Allow once");
  await page.waitFor(TINCTURE, `!document.getElementById("weather-card").classList.contains("hidden")`, "the weather");
  assert.deepEqual(await page.evaluate(TINCTURE, `["city-name", "temp-c", "weather-desc"].map((id) => document.getElementById(id).textContent)`), ["Paris, France", "18°C", "Partly cloudy"]);
  const invoked = home.heard.map((text) => JSON.parse(text)).filter(({ t, msg }) => t === "frame" && msg.t === "invoke");
  assert.deepEqual(invoked.map(({ msg }) => [msg.ref, msg.fn, msg.args]), [["r:local.http:2.0.4", "api#fetch", { url: "https://wttr.in/Paris?format=j1" }]]);
  step("its cyfr.invoke of r:local.http:2.0.4 runs over its port, the kernel and /sync's frame path, behind a card");

  await page.evaluate(APP, click(".pane button", "Close"));
  await page.waitFor(KERNEL, `document.querySelector("iframe.tincture") === null`, "the frame closed");
  step("the application closes the frame, and the kernel ends it");

  // ── the socket ─────────────────────────────────────────────
  await home.reload();
  await page.waitFor(KERNEL, `document.querySelector("header p").textContent === "Reconnecting…"`, "the dropped socket said");
  await page.waitFor(KERNEL, `document.querySelector("header p").textContent === ""`, "the socket back");
  step("a dropped socket is said at once, and comes back without a reload");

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
