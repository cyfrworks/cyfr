// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The desktop app's system document in a browser, under its own policy and
// over a host that says what this proof has it say: it hands over its
// channel first, a card is pressed by a mouse and by keys and answers once
// and not before the host's guard is over, a page keeps what was typed in
// it, what its person is done with stands until the host has it go, and all
// of it is laid out in the app's window.
//
//   node build.mjs && node test/system.mjs [FOLDER FOR PICTURES]

import assert from "node:assert/strict";
import { readFile, writeFile } from "node:fs/promises";
import { createServer } from "node:http";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

import { browser, proof } from "./browser.mjs";

const at = (path) => fileURLToPath(new URL(path, import.meta.url));
const { homes, exchanges, pages } = JSON.parse(await readFile(at("../../../contracts/vectors/system_port.json"), "utf8"));
const [alice] = homes;
const card = exchanges[0].steps[0].card;
const PAGE = /^http:\/\/127\.0\.0\.1:\d+\/system\.html$/;
/** The size of the app's window for it (`apps/prism/shell/src/windows.rs`). */
const WINDOW = { width: 520, height: 640 };
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const step = (what) => console.log(`ok  ${what}`);

/** What the framework puts in a page, as far as the document reads it: what was asked of it, and a way for this proof to say something. */
const FRAMEWORK = `(() => {
  const asked = [];
  let heard, index = 0;
  const refused = [];
  addEventListener("securitypolicyviolation", ({ violatedDirective }) => refused.push(violatedDirective));
  window.host = { asked, refused, says: (message) => heard({ index: index++, message }) };
  window.__TAURI_INTERNALS__ = { transformCallback: (run) => ((heard = run), 7), unregisterCallback() {}, async invoke(command, args) { asked.push([command, args]); } };
})()`;

async function run(keep, pictures) {
  const server = createServer(async ({ url }, answer) => {
    const file = { "/system.html": "text/html", "/system.js": "text/javascript" }[url];
    if (file) answer.writeHead(200, { "content-type": file }).end(await readFile(at(`../native${url}`)));
    else answer.writeHead(404).end();
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  keep({ close: async () => void server.close() });
  const page = keep(await browser());
  const call = (fn, ...args) => page.call(PAGE, fn, ...args);
  const says = (message) => call((message) => window.host.says(message), message);
  const asked = () => call(() => window.host.asked.map(([command, { message }]) => [command, message && JSON.parse(message)]));
  let shots = 0;
  const picture = async (name) => {
    // What is laid out for a window of its own is as wide as it, and nothing of it is beyond its edge.
    assert.deepEqual(await call(() => {
      const dialog = [...document.querySelectorAll("dialog")].find(({ open }) => open);
      return [dialog.offsetWidth, dialog.offsetHeight, dialog.scrollWidth <= dialog.clientWidth];
    }), [WINDOW.width, WINDOW.height, true], name);
    if (pictures) await writeFile(join(pictures, `${++shots}-${name}.png`), await page.screenshot());
  };
  const spot = (label) => call((label) => {
    const { x, y, width, height } = [...document.querySelectorAll("dialog[open] button")].find((made) => made.textContent === label).getBoundingClientRect();
    return { x: x + width / 2, y: y + height / 2 };
  }, label);
  const press = async (label) => {
    const { x, y } = await spot(label);
    await page.press(x, y);
  };
  const arms = (token) => sleep(450).then(() => says({ t: "arm", token }));

  await page.devtools("Page.addScriptToEvaluateOnNewDocument", { source: FRAMEWORK });
  await page.devtools("Emulation.setDeviceMetricsOverride", { ...WINDOW, deviceScaleFactor: 2, mobile: false });
  await page.goto(`http://127.0.0.1:${server.address().port}/system.html`);
  await page.waitFor(PAGE, "the document's channel", () => window.host?.asked.length === 1);
  assert.deepEqual(await call(() => window.host.asked), [["system_listen", { channel: "__CHANNEL__:7" }]]);
  step("the document hands over its channel first, and says nothing else");

  await says({ t: "card", showing: { token: "one", seq: 1, home: alice }, card });
  await picture("card-held");
  await sleep(450);
  await press("Allow once");
  assert.equal((await asked()).length, 1, "the host's guard is not over");
  await says({ t: "arm", token: "one" });
  await picture("card");
  await press("Allow once");
  await press("Allow once");
  assert.deepEqual((await asked()).slice(1), [["system_verdict", { t: "verdict", verdict: "allow_once", token: "one" }]]);
  await says({ t: "close", token: "one", why: "replaced" });
  await says({ t: "card", showing: { token: "two", seq: 2, home: alice }, card: { ...card, title: "Another" } });
  await arms("two");
  // The safe answer has the focus.
  await page.type("\n");
  assert.deepEqual((await asked()).at(-1), ["system_verdict", { t: "verdict", verdict: "deny", token: "two" }]);
  await says({ t: "close", token: "two", why: "answered" });
  step("a card is answered once, by a mouse and by a key, and not before the host's guard is over");

  const { page: list } = pages.find(({ page }) => page.page === "homes");
  await says({ t: "page", showing: { token: "three", seq: 3, home: null }, page: list });
  await arms("three");
  await picture("homes");
  await page.type("carol\n");
  assert.deepEqual((await asked()).at(-1), ["system_submit", { t: "submit", submit: { page: "homes", act: { add: { address: "carol" } } }, token: "three" }]);
  await says({ t: "close", token: "three", why: "replaced" });
  await says({ t: "page", showing: { token: "four", seq: 4, home: null }, page: list });
  await says({ t: "say", token: "four", field: "address", refusal: { class: "invalid_argument", reason: "malformed", message: "That is not what this may be.", stage: "surface" } });
  await page.waitFor(PAGE, "the refusal", () => document.querySelector("dialog[open] .status").textContent !== "");
  assert.equal(await call(() => document.querySelector("dialog[open] input").value), "carol");
  await picture("homes-refused");
  step("a page takes what is typed at once, sends it, and keeps it where the host does not take it");

  await says({ t: "ask", showing: { token: "ask", seq: 5, home: alice }, ask: "open_link", facts: [{ label: "Address", value: "example.com", untrusted: true }] });
  const stands = () => call(() => [...document.querySelectorAll("dialog[open]")].map((dialog) => [dialog.querySelector("h2").textContent, dialog.querySelectorAll("button:enabled").length]));
  // A browser closes a dialog at a second Escape whatever its page says.
  for (let nth = 0; nth < 3; nth++) for (const type of ["keyDown", "keyUp"]) await page.devtools("Input.dispatchKeyEvent", { type, key: "Escape", code: "Escape", windowsVirtualKeyCode: 27 });
  await sleep(50);
  assert.deepEqual([(await asked()).at(-1), await stands()], [["system_closed", { t: "closed", token: "ask" }], [["Open this in your browser?", 0]]]);
  await says({ t: "close", token: "ask", why: "answered" });
  assert.deepEqual(await stands(), []);
  step("a question that is closed before the host takes an answer stands until the host has it go");

  for (const [nth, { page: signIn }] of pages.filter(({ page }) => page.page === "sign_in").entries()) {
    const token = `sign-in-${nth}`;
    await says({ t: "page", showing: { token, seq: 6 + nth, home: null }, page: signIn });
    await arms(token);
    await picture(`sign-in-${signIn.step}`);
  }
  await press("Try again");
  assert.deepEqual((await asked()).at(-1), ["system_submit", { t: "submit", submit: { page: "sign_in", act: { start: {} } }, token: "sign-in-3" }]);
  assert.deepEqual(await call(() => window.host.refused), [], "nothing the document does is against its policy");
  step("each step of a sign-in is shown in the app's window, and the document's policy refuses none of it");
}

await proof((keep) => run(keep, process.argv[2]));
