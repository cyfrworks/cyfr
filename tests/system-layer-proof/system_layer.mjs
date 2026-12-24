// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The system layer's hook (apps/cyfr/assets/js/system_layer/index.js)
// mounted in Chromium on a page of its own, laid out as Programs lays out
// its layer: a working line drawn just before it, and a form two screens
// tall after it, the page scrolled to the form's foot. A prompt shown must
// be modal and in view; then the page's patch that drops the working line
// moves the layer as LiveView's morphdom does (`fromEl.insertBefore` of the
// keyed layer before the unkeyed line it removes), and the prompt must
// still be modal, in view, hold focus, and hear Escape. A waiting question
// drawn in the same dialog must stay at Escape. Writes
// system-layer.json to /out and exits non-zero on a failed check.

import { readFileSync, writeFileSync } from "node:fs";
import { chromium } from "../browser/lib.mjs";

const ORIGIN = "http://system-layer.test";
const ASSETS = "/assets";
// The hook and the modules it imports; nothing else is served.
const SERVED = /^\/js\/(system_layer\/(index|focus|state)|local_time)\.js$/;

const PAGE = `<!doctype html>
<meta charset="utf-8">
<main id="page">
  <h1>Programs</h1>
  <p id="working">Adding test…</p>
  <div id="system-layer" data-open="false" style="display: contents">
    <dialog id="system-layer-dialog" closedby="closerequest">
      <h2>Add a program</h2>
      <p>Change programs.create</p>
      <button type="button" id="confirm">Confirm on this device</button>
      <button type="button" id="close">Close</button>
    </dialog>
  </div>
  <form style="height: 300vh"><button type="button">Add program</button></form>
</main>
<script type="module">
  import SystemLayer from "/js/system_layer/index.js";
  const el = document.getElementById("system-layer");
  window.pushed = [];
  const hook = Object.assign(Object.create(SystemLayer), {
    el,
    handleEvent() {},
    pushEventTo(_target, event, payload) { window.pushed.push({event, payload}); }
  });
  hook.mounted();
  window.hook = hook;
  // The server draws a card something waits on \`closedby="none"\`.
  window.openPrompt = (id, closedby = "closerequest") => {
    el.dataset.open = "true";
    el.dataset.promptId = id;
    document.getElementById("system-layer-dialog").setAttribute("closedby", closedby);
    hook.updated();
  };
  // LiveView's patch removing the line drawn before the layer: morphdom
  // moves the keyed layer before the unkeyed line, then removes the line.
  window.patch = () => {
    const working = document.getElementById("working");
    working.parentNode.insertBefore(el, working);
    working.remove();
  };
  window.facts = () => {
    const dialog = document.getElementById("system-layer-dialog");
    const box = dialog.getBoundingClientRect();
    return {
      open: dialog.open,
      modal: dialog.matches(":modal"),
      inView: box.top >= 0 && box.bottom <= innerHeight && box.height > 0,
      focusInside: dialog.contains(document.activeElement),
      phase: hook.layer.phase
    };
  };
  window.ready = true;
</script>`;

const browser = await chromium.launch({ channel: "chromium" });
const results = [];
let failed = 0;
const check = (name, ok, facts) => {
  if (!ok) failed++;
  results.push({ name, ok, facts });
  console.log(`${ok ? "ok" : "FAIL"}: ${name}${ok ? "" : `\n  ${JSON.stringify(facts)}`}`);
};

try {
  const page = await browser.newPage({ viewport: { width: 1280, height: 800 } });
  const errors = [];
  page.on("console", (message) => { if (message.type() === "error") errors.push(message.text()); });
  page.on("pageerror", (error) => errors.push(String(error)));
  await page.route(`${ORIGIN}/**`, (route) => {
    const path = new URL(route.request().url()).pathname;
    if (path === "/") return route.fulfill({ contentType: "text/html", body: PAGE });
    if (!SERVED.test(path)) return route.fulfill({ status: 404, body: "" });
    return route.fulfill({ contentType: "text/javascript", body: readFileSync(`${ASSETS}${path}`) });
  });
  await page.goto(`${ORIGIN}/`);
  await page.waitForFunction(() => window.ready === true, null, { timeout: 30_000 });

  // Two screens down, at the form's foot, where Install and Add program are.
  await page.evaluate(() => window.scrollTo(0, 2 * innerHeight));
  await page.evaluate(() => window.openPrompt("p1"));
  await page.waitForFunction(() => window.facts().phase === "shown", null, { timeout: 10_000 });
  let facts = await page.evaluate(() => window.facts());
  check("a prompt opens modal and in view, two screens down", facts.modal && facts.inView && facts.focusInside, facts);

  await page.evaluate(() => window.patch());
  // The prompt is shown again within a moment, never left as a plain dialog.
  await page.waitForFunction(() => { const f = window.facts(); return f.phase === "shown" && f.modal; }, null, { timeout: 5_000 })
    .catch(() => {});
  facts = await page.evaluate(() => window.facts());
  check("after the page's patch moves the layer, the prompt is still modal and in view",
    facts.open && facts.modal && facts.inView && facts.phase === "shown", facts);
  check("after the move, focus is in the prompt", facts.focusInside, facts);

  await page.keyboard.press("Escape");
  await page.waitForFunction(() => window.pushed.length > 0, null, { timeout: 5_000 }).catch(() => {});
  const pushed = await page.evaluate(() => window.pushed);
  check("Escape on the moved prompt reaches the hook, which hands it to the server",
    pushed.length === 1 && pushed[0].event === "escape" && pushed[0].payload.id === "p1", { pushed });

  // A waiting question in the same dialog: two real presses of the same key.
  await page.evaluate(() => { window.pushed = []; window.openPrompt("question", "none"); });
  await page.waitForFunction(() => window.facts().phase === "shown", null, { timeout: 10_000 });
  await page.keyboard.press("Escape");
  await page.keyboard.press("Escape");
  await page.waitForTimeout(500);
  facts = await page.evaluate(() => ({ ...window.facts(), pushed: window.pushed }));
  check("Escape, pressed twice on a waiting question, leaves it modal and tells the server nothing",
    facts.open && facts.modal && facts.phase === "shown" && facts.focusInside && facts.pushed.length === 0, facts);

  check("no console error", errors.length === 0, { errors });
} finally {
  await browser.close();
}

writeFileSync("/out/system-layer.json", JSON.stringify({ browser: "chromium", results }, null, 2));
console.log(failed ? `${failed} check(s) failed` : `all ${results.length} checks passed`);
process.exit(failed ? 1 : 0);
