// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The five shipped tinctures in a real browser, each file of theirs served
// as it shipped under the headers a home sends, with the built SDK before
// their own scripts and the kernel's frame manager around them. A person
// presses what each page draws, and what comes of every press is read where
// the home hears it.
//
//   node build.mjs && node test/tinctures.mjs

import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { createServer } from "node:http";
import { join, normalize } from "node:path";
import { fileURLToPath } from "node:url";

import { build } from "esbuild";

import { browser, proof, until } from "./browser.mjs";
import { opening, seeds } from "./tincture-seeds.ts";

const at = (path) => fileURLToPath(new URL(path, import.meta.url));
const TYPES = { html: "text/html; charset=utf-8", js: "text/javascript; charset=utf-8", css: "text/css; charset=utf-8", svg: "image/svg+xml", json: "application/json" };
const HOME = /^http:\/\/127\.0\.0\.1:\d+\/$/;
const frameId = (nth) => `frm_01a09fee-045b-770b-b745-a62792bb879${nth}`;

/** Serves the harness, the built SDK and each open frame's own files, and keeps what was asked of `/plan`, which a card links to. */
async function serve() {
  const { sdk } = JSON.parse(await readFile(at("../dist/manifest.json"), "utf8"));
  const bundled = await build({ stdin: { contents: 'import { TinctureHome } from "./tincture-home.ts"; globalThis.home = new TinctureHome(document.querySelector("main")); document.querySelector("header").append(home.frames.bar.element);', resolveDir: at("."), loader: "ts" }, bundle: true, format: "iife", write: false });
  const folders = new Map();
  const planned = [];
  let origin = "";
  const server = createServer(async (request, response) => {
    const { pathname, href } = new URL(request.url, origin);
    const say = (type, bytes, headers = {}) => response.writeHead(200, { "content-type": TYPES[type], "x-content-type-options": "nosniff", "referrer-policy": "no-referrer", ...headers }).end(bytes);
    const [, folder, path] = /^\/_t\/(frm_[0-9a-f-]{36})\/(.+)$/.exec(pathname) ?? [];
    if (pathname === "/") return say("html", '<!doctype html><title>Frames</title><style>[hidden] { display: none } main { position: relative; width: 1200px; height: 800px } iframe { position: absolute; border: 0 }</style><header></header><main></main><script src="/harness.js"></script>', { "content-security-policy": "default-src 'none'; script-src 'self'; style-src 'unsafe-inline'; frame-src 'self'" });
    if (pathname === "/harness.js") return say("js", bundled.outputFiles[0].contents);
    if (pathname === `/${sdk.script}`) return say("js", await readFile(at(`../dist/${sdk.script}`)), { "access-control-allow-origin": "*" });
    if (pathname === "/plan") return planned.push(href), say("html", "the plan");
    if (!folders.has(folder) || normalize(path) !== path) return response.writeHead(404).end();
    const own = `${origin}/_t/${folder}/`;
    const policy = `default-src 'none'; script-src ${own} ${origin}/${sdk.script}; style-src ${own}; img-src ${own} data: blob:; font-src ${own}; connect-src 'none'; frame-src 'none'; form-action 'none'; base-uri 'none'; sandbox allow-scripts`;
    const bytes = await readFile(join(folders.get(folder), path)).catch(() => undefined);
    if (!bytes) return response.writeHead(404).end();
    const type = path.split(".").at(-1);
    const page = type === "html" ? bytes.toString("utf8").replace("<head>", `<head><script src="/${sdk.script}"></script>`) : bytes;
    return say(type, page, { "content-security-policy": policy, "connection-allowlist": "(response-origin)", "access-control-allow-origin": "*" });
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  origin = `http://127.0.0.1:${server.address().port}`;
  return { origin, folders, planned, close: () => (server.closeAllConnections(), new Promise((resolve) => server.close(resolve))) };
}

/** In a tincture's page: presses the first button that reads `label` or says it is it, in the card titled `within` where one is named. */
function press(label, within) {
  const named = (made) => [made.textContent.trim(), made.title, made.getAttribute("aria-label")];
  const titled = (made) => [...made.querySelectorAll("*")].some((part) => part.children.length === 0 && part.textContent.trim() === within);
  const holds = [...document.querySelectorAll("button")].filter((made) => named(made).some((name) => name?.startsWith(label)) && !made.disabled);
  // The smallest part of the page that has both is the card's own.
  const near = (made) => {
    let part = made;
    while (part && !titled(part)) part = part.parentElement;
    return part ? part.querySelectorAll("*").length : Infinity;
  };
  const [found] = within ? holds.sort((a, b) => near(a) - near(b)) : holds;
  found?.click();
  return Boolean(found);
}

/** In a tincture's page: writes `text` in the field named `label`, as typing does. */
function write(label, text) {
  const field = [...document.querySelectorAll("input, textarea")].find((made) => made.getAttribute("aria-label") === label && !made.readOnly);
  if (!field) return false;
  Object.getOwnPropertyDescriptor(Object.getPrototypeOf(field), "value").set.call(field, text);
  return field.dispatchEvent(new Event("input", { bubbles: true }));
}

await proof(async (keep) => {
  const server = keep(await serve());
  const page = keep(await browser());
  await page.goto(`${server.origin}/`);
  await page.waitFor(HOME, "the frame manager", () => typeof home === "object");
  const heard = () => page.call(HOME, () => [home.sent, home.told]);
  const step = (what) => console.log(`ok  ${what}`);

  /** Opens `seed` in a frame of its own, and waits until its page says it is ready. */
  let nth = 0;
  const open = async (seed, empty) => {
    const frame = frameId(nth++);
    server.folders.set(frame, seed.folder);
    assert.equal(await page.call(HOME, (about) => home.open(about), opening(seed, frame, `${server.origin}/plan`, empty)), true);
    const where = new RegExp(`/_t/${frame}/`);
    await page.waitFor(HOME, `${seed.name} ready`, () => home.told.some(({ verb }) => verb === "ready"));
    return where;
  };

  for (const seed of seeds.filter(({ data }) => data.length > 0)) {
    const where = await open(seed);
    /** Presses `label`, and resolves to the message it came to of kind `t`. */
    const came = async (t, label, within) => {
      const before = (await heard()).flat().length;
      await page.waitFor(where, `${seed.name}'s ${label}`, press, label, within);
      return until(`${seed.name}: ${label} heard`, async () => {
        const [sent, told] = await heard();
        return sent.length + told.length > before && [...sent, ...told].filter((msg) => (msg.verb ?? msg.t) === t).at(-1);
      });
    };
    /** The village opens a card by its thing on the map, and the others draw it whole. */
    const go = async (title) => seed.name === "village" && (await page.waitFor(where, `${title} on the map`, (title) => {
      const thing = [...document.querySelectorAll("button.thing")].find((made) => made.getAttribute("aria-label").includes(title));
      if (thing?.getAttribute("aria-expanded") === "false") thing.click();
      return thing?.getAttribute("aria-expanded") === "true";
    }, title));

    assert.deepEqual((await heard())[0].map(({ stream }) => stream).sort(), [...seed.data].sort());
    const seen = new Set(["on", "stream", "ready"]);

    await go("Where should it run?");
    const { acts: [answer] } = await came("card", "Fly", "Where should it run?");
    assert.deepEqual([answer.act, answer.picked, answer.question], ["answer", [1], "3f9a0c1d2e4b5a69"]);

    await go("Old addresses keep working");
    if (seed.members.includes("openLink")) {
      const link = await came("open_link", `${server.origin}/plan`);
      assert.deepEqual([link.url, link.revision], [`${server.origin}/plan`, 228]);
      const shown = () => page.call(HOME, () => (home.frames.bar.element.hidden ? null : home.frames.bar.element.querySelector("strong").textContent));
      assert.equal(await until("the kernel's bar", shown), new URL(server.origin).host);
      // A page of its own is opened for a person's press alone, so it is the mouse that presses.
      const pressLink = async () => {
        const [x, y] = await page.call(HOME, () => {
          const { x, y, width, height } = home.frames.bar.element.querySelector("a").getBoundingClientRect();
          return [x + width / 2, y + height / 2];
        });
        for (const type of ["mousePressed", "mouseReleased"]) await page.devtools("Input.dispatchMouseEvent", { type, x, y, button: "left", clickCount: 1 });
      };
      const before = server.planned.length;
      // A press that comes with it opens nothing. The next does, in a page of its own.
      await pressLink();
      assert.notEqual(await shown(), null);
      await new Promise((resolve) => setTimeout(resolve, 450));
      assert.equal(server.planned.length, before);
      await pressLink();
      await until("the link's own page", () => server.planned.length === before + 1);
      assert.equal(await shown(), null);
      for (const member of ["links", "openLink"]) seen.add(member);
    }

    await page.waitFor(where, "Edit", press, "Edit", "Old addresses keep working");
    await page.waitFor(where, "the title's field", write, "Title", "Old addresses");
    const { acts: [change] } = await came("card", "Save");
    assert.deepEqual([change.act, change.set, change.base], ["change", { title: "Old addresses" }, 228]);
    await page.waitFor(where, "the card as it was saved", () => document.body.textContent.includes("Old addresses") && !document.body.textContent.includes("keep working"));

    if (seed.members.includes("show")) {
      assert.deepEqual((await came("show", "Page 1.md")).args, { file: "msg_019d2a41-0100-7b20-9c4d-5e6f7a8b9c0d/page-01.md" });
      seen.add("show");
    }
    if (seed.name === "kanban") {
      await page.waitFor(where, "Move", press, "Move", "Ship the site");
      const { acts: [move] } = await came("card", "To check", "Move to");
      assert.deepEqual([move.act, move.set.params.column], ["change", "to_check"]);
    }
    if (seed.name === "canvas") {
      assert.deepEqual((await came("settings", "See this run")).args, { page: "executions", ref: "exec_vector_failed" });
      assert.deepEqual((await came("settings", "Show Move the blog")).args, { page: "aqua", ref: "thread_019d2a40-7c1e-7a10-8a3e-4f2b8c9d0e01" });
      const { document } = await came("prefs", "Hide ");
      const [hidden] = Object.keys(document.widgets);
      assert.deepEqual(document, { widgets: { [hidden]: { on: false } } });
      await page.waitFor(where, "the section it hid, by its name", () => document.querySelector("nav.hidden button") !== null);
      for (const member of ["prefs", "canvas"]) seen.add(member);
    }
    await go("Old addresses");
    const { acts: [dismissed] } = await came("card", "Dismiss", "Old addresses");
    assert.equal(dismissed.act, "dismiss");
    seen.add("card");

    // Out of sight it lets every stream go, and back in it draws what stands then.
    const reading = async () => (await heard())[0].reduce((open, { t }) => open + (t === "sub" ? 1 : t === "unsub" ? -1 : 0), 0);
    await until("its cards read again", async () => (await reading()) === seed.data.length);
    await page.call(HOME, () => home.show(false));
    await until("its streams let go", async () => (await reading()) === 0);
    await page.call(HOME, () => home.show(true));
    await until("its streams again", async () => (await reading()) === seed.data.length);
    await page.waitFor(where, "its cards again", (title) => document.body.innerHTML.includes(title), "What comes over from the old blog?");

    // A thread with nothing on it offers the way to Aqua.
    const bare = await open(seed, true);
    await page.waitFor(bare, "Ask Aqua", press, "Ask Aqua");
    const asked = await until("Aqua asked for", async () => (await heard())[1].find(({ verb }) => verb === "settings"));
    assert.deepEqual(asked.args, { page: "aqua" });
    seen.add("settings");
    // The thread it draws is what its empty page speaks of.
    if (seed.members.includes("thread")) seen.add("thread");
    assert.deepEqual(seed.members.filter((member) => !seen.has(member)), [], `${seed.name}'s own calls, each made`);
    // The home ends it: its page is gone, and with it everything it held.
    await page.call(HOME, () => home.frames.deliver(home.told[0].frame_id, { t: "closed" }));
    assert.equal(await page.call(HOME, () => document.querySelectorAll("iframe").length), 0);
    step(`${seed.name} as it shipped: ${seed.members.map((member) => `cyfr.${member}`).join(", ")}`);
  }

  const seed = seeds.find(({ name }) => name === "weather-lookup");
  const where = await open(seed);
  await page.call(where, () => {
    document.getElementById("city-input").value = "Paris";
    document.getElementById("search-btn").click();
  });
  await page.waitFor(where, "the weather", () => document.getElementById("temp-c").textContent === "18°C");
  assert.deepEqual((await heard())[0].map(({ t, ref, fn }) => [t, ref, fn]), [["invoke", "r:local.http:2.0.4", "api#fetch"]]);
  step(`weather-lookup as it shipped: ${seed.members.map((member) => `cyfr.${member}`).join(", ")}`);
  // What a page has wrong with it is said by the browser: no script threw, and no file was refused. A frame takes the
  // focus only as its person presses in it, and what is pressed above is pressed by a script.
  assert.deepEqual(page.troubles.filter((said) => !said.startsWith("Permissions policy violation: focus-without-user-activation")), []);
  step("no page of them threw, and no policy refused a file of theirs");
}, 60_000);
