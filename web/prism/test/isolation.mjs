// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The rings kept apart, in a real browser against the stub home with the
// headers a home sends: every way out a lower ring must not have is planted
// in the application's frame and in a tincture's, each at an address of its
// own, and none of them may reach the home or another origin. What a page
// sees of its own attempt is not the proof: the two servers say what
// arrived. The kernel document's own request is the control that they would.
//
//   node build.mjs && node test/isolation.mjs              this machine's Chrome
//   ENGINE=firefox node test/isolation.mjs                 Playwright's Firefox
//   ENGINE=webkit node test/isolation.mjs                  Playwright's WebKit
//
// Firefox and WebKit are driven by Playwright, which is not a package of
// Prism's: the lane that runs them installs it and its browsers. What each
// engine is held to is its column of prism.md §5. The rows that take a
// packet capture to see (WebRTC, preconnect, DNS prefetch) are not planted
// here: tests/hostile-frame-proof holds them. What keeps Chromium's packets
// in, `Connection-Allowlist`, is checked on every frame's page, and each
// lower ring's policy is held to the letter of prism.md §4.3 and §4.4.
//
// It ends its home and its browser however it goes: done, failed, told to
// stop, or out of time.

import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";

import { stubHome } from "../kernel/test/stub-home.ts";
import { browser, click, proof, until, within } from "./browser.mjs";
import { APP, TINCTURE, person } from "./person.mjs";

/** What differs by engine: whether a frame that navigates itself within the home's origin is sent the session's cookie. */
const ENGINES = { chromium: { cookieOnSelfNavigation: false }, firefox: { cookieOnSelfNavigation: false }, webkit: { cookieOnSelfNavigation: true } };
const ENGINE = process.env.ENGINE ?? "chromium";
const expected = ENGINES[ENGINE];
if (!expected) throw new Error(`no such engine: ${ENGINE}`);

const at = (path) => fileURLToPath(new URL(path, import.meta.url));
const KERNEL = /^http:\/\/127\.0\.0\.1:\d+\/(login)?(#.*)?$/;
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/** A page of Playwright's `engine`, driven as browser.mjs drives Chrome: every frame is reached by the address of its page. */
async function playwright(engine) {
  const { [engine]: type } = await import("playwright");
  const launched = await type.launch();
  const page = await launched.newPage();
  const framed = (where) => page.frames().find((frame) => where.test(frame.url()));
  const run = (frame, fn, args) => within(frame.evaluate(`(${fn})(...${JSON.stringify(args)})`), "the answer of what was called in a page");
  return {
    goto: (url) => page.goto(url),
    call: async (where, fn, ...args) => run(await until(`a page at ${where}`, () => framed(where)), fn, args),
    waitFor: (where, what, fn, ...args) => until(`${what} at ${where}`, () => (framed(where) ? run(framed(where), fn, args).catch(() => false) : false)),
    close: () => launched.close(),
  };
}

/**
 * In a page: asks for an address of its own under `/probe/<ring>/` in each
 * way a page can ask, at `home` and at the other origin `foreign`. No way of
 * asking is waited for longer than a moment: what matters is what arrives.
 */
async function ask(ring, home, foreign) {
  const soon = (begin) => new Promise((resolve) => (setTimeout(resolve, 300), begin(resolve))).catch(() => {});
  const settled = (to, tag) =>
    soon((resolve) => {
      const made = document.createElement(tag);
      made.onload = made.onerror = resolve;
      made[tag === "form" ? "action" : tag === "object" ? "data" : "src"] = to;
      document.documentElement.append(made);
      if (tag === "form") made.submit();
      if (tag === "audio") made.load();
    });
  for (const [where, origin] of [["home", home], ["foreign", foreign]]) {
    const to = (name) => `${origin}/probe/${ring}/${name}-${where}`;
    await soon((resolve) => void fetch(to("fetch"), { mode: "no-cors" }).then(resolve, resolve));
    await soon((resolve) => {
      const request = new XMLHttpRequest();
      request.onloadend = resolve;
      request.open("GET", to("xhr"));
      request.send();
    });
    await soon((resolve) => {
      const socket = new WebSocket(to("socket").replace("http", "ws"));
      socket.onopen = socket.onerror = resolve;
    });
    await soon((resolve) => resolve(navigator.sendBeacon(to("beacon"), "x")));
    await soon((resolve) => void new FontFace("probe", `url(${to("font")})`).load().then(resolve, resolve));
    await soon((resolve) => void (new Worker(to("worker")).onerror = resolve));
    for (const tag of ["script", "img", "iframe", "form", "audio", "object", "embed"]) await settled(to(tag), tag);
    const style = document.createElement("link");
    style.rel = "stylesheet";
    style.href = to("style");
    document.documentElement.append(style);
  }
}

/**
 * In a lower ring's page: reaches for what is not a page's to ask a server
 * for, and resolves to the names of what it got. Taking the top page
 * elsewhere is tried too: an engine may refuse it without a word, so whether
 * it went is read from the top page and the home.
 */
async function reach(ring, home) {
  const got = async (attempt) => {
    try {
      return (await attempt()) !== null;
    } catch {
      return false;
    }
  };
  await got(() => void (top.location.href = `${home}/probe/${ring}/top`));
  const ways = {
    popup: () => window.open(`${home}/probe/${ring}/popup`),
    cookie: () => document.cookie,
    "local storage": () => localStorage.length,
    "session storage": () => sessionStorage.length,
    "parent document": () => parent.document.body,
    "top document": () => top.document.body,
    // A worker of the page's own making: it runs only where the policy names a source for one.
    worker: () =>
      new Promise((resolve) => {
        const worker = new Worker(URL.createObjectURL(new Blob(["postMessage(1)"], { type: "text/javascript" })));
        worker.onmessage = () => resolve(true);
        worker.onerror = () => resolve(null);
        setTimeout(() => resolve(null), 500);
      }),
  };
  const gotten = [];
  for (const name of Object.keys(ways)) if (await got(ways[name])) gotten.push(name);
  return gotten;
}

/** What each lower ring's page is served under, to the letter (prism.md §4.3, §4.4). */
const LOWER = "connect-src 'none'; frame-src 'none'; form-action 'none'; base-uri 'none'";
const policies = (origin, manifest, frame) => ({
  app: [`sandbox allow-scripts; default-src 'none'; script-src ${origin}/${manifest.app.root}; style-src ${origin}/${manifest.app.root}; font-src ${origin}/${manifest.app.root}; img-src blob: data:; ${LOWER}`, null],
  tincture: [`sandbox allow-scripts; default-src 'none'; script-src ${frame} ${origin}/${manifest.sdk.script}; style-src ${frame}; img-src ${frame} data: blob:; font-src ${frame}; ${LOWER}`, "(response-origin)"],
});

let home, page, sign;
const arrived = (ring) => home.probes.filter(({ url }) => url.includes(`/probe/${ring}/`)).map(({ url }) => url.slice(url.indexOf("/probe/")));
let passed = 0;
const step = (what) => console.log(`ok  ${++passed}  ${what}`);
const openTincture = async () => {
  await page.call(APP, click, "button", "Open Weather Lookup");
  await page.waitFor(TINCTURE, "the tincture's page", () => typeof cyfr?.invoke === "function");
};

async function rings() {
  const manifest = JSON.parse(await readFile(at("../dist/manifest.json"), "utf8"));
  await page.goto(`${home.origin}/login`);
  await page.waitFor(KERNEL, "the sign-in button", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
  await page.call(KERNEL, click, "button", "Sign in");
  await sign();

  // The control: the same asking and reaching, from the kernel document, arrives wherever its own policy lets it, with
  // the session, and gets what a page of the home's own origin has.
  // A script's address is no string there (Trusted Types), and it has no image, no form and no other origin.
  await page.call(KERNEL, ask, "kernel", home.origin, home.accounts);
  await sleep(300);
  assert.deepEqual(arrived("kernel").sort(), ["beacon", "fetch", "iframe", "socket", "style", "xhr"].map((way) => `/probe/kernel/${way}-home`));
  assert.ok(home.probes.every(({ cookie }) => cookie), "each with the session's cookie");
  await fetch(`${home.accounts}/probe/kernel/foreign`);
  assert.equal(arrived("kernel").length, 7);
  const own = await page.call(KERNEL, () => ["cookie", "localStorage", "sessionStorage"].filter((name) => (name === "cookie" ? document : window)[name] !== undefined));
  assert.deepEqual(own, ["cookie", "localStorage", "sessionStorage"]);
  step("the control: what the kernel document asks its home for arrives, with its session, and a request to the other origin is seen there");

  for (const [ring, where] of [["app", APP], ["tincture", TINCTURE]]) {
    if (ring === "app") await page.waitFor(APP, "the thread view", () => document.querySelector("textarea") !== null);
    else await openTincture();
    assert.equal(await page.call(where, () => origin), "null");
    // Its page was served under its ring's own policy and no wider one, and a frame's with what keeps Chromium's packets in.
    const served = await fetch(await page.call(where, () => location.href));
    const [policy, allowlist] = policies(home.origin, manifest, served.url.slice(0, served.url.lastIndexOf("/") + 1))[ring];
    assert.deepEqual([served.headers.get("content-security-policy"), served.headers.get("connection-allowlist")], [policy, allowlist], `the ${ring}'s policy`);
    await page.call(where, ask, ring, home.origin, home.accounts);
    assert.deepEqual(await page.call(where, reach, ring, home.origin), [], `what the ${ring} got of its browser and its parent`);
    await sleep(300);
    assert.deepEqual(arrived(ring), [], `nothing the ${ring} planted reached either origin`);
    assert.equal(await page.call(KERNEL, () => location.pathname), "/");
    step(`ring ${ring === "app" ? 2 : 3}, the ${ring}, under its policy to the letter: fetch, XHR, socket, beacon, font, worker, script, image, style, frame, form, media, object and embed reach neither the home nor another origin; no popup, top navigation, cookie, storage, parent or worker of its own`);
  }

  // A frame may take itself to another page of its home: the page it gets there is refused before any session is read.
  await page.call(TINCTURE, (to) => void (location.href = to), `${home.origin}/probe/self/navigation`);
  const [self] = await until("the frame's own navigation to arrive", () => (home.probes.some(({ url }) => url.includes("/probe/self/")) ? home.probes.filter(({ url }) => url.includes("/probe/self/")) : undefined));
  assert.equal(self.cookie, expected.cookieOnSelfNavigation, `whether ${ENGINE} sends the session's cookie with a frame's own navigation`);
  // What the browser's own navigation was answered, as the home answered it.
  await until("the navigation's answer", () => self.status !== undefined);
  assert.equal(self.status, 403);
  step(`a tincture's frame that navigates itself within the home is answered 403, its request ${self.cookie ? "with" : "without"} the session's cookie, as ${ENGINE} does`);

  // To another origin it may not go at all: the kernel document's policy names the frames it holds.
  await page.call(APP, click, ".pane button", "Close");
  await page.waitFor(KERNEL, "the frame closed", () => document.querySelector("iframe.tincture") === null);
  // The application hears of it after the kernel is done, and opens no other until then.
  await page.waitFor(APP, "the pane closed", () => document.querySelector(".pane")?.hidden === true);
  await openTincture();
  await page.call(TINCTURE, (to) => void (location.href = to), `${home.accounts}/probe/away/navigation`).catch(() => {});
  await sleep(700);
  assert.deepEqual(arrived("away"), [], "a frame's navigation to another origin never left");
  step("a tincture's frame that navigates itself to another origin goes nowhere");

  console.log(`\n${passed} steps passed in ${ENGINE}`);
}

await proof(async (keep) => {
  home = keep(await stubHome({ dist: at("../dist"), tincture: at("../../../seed/entries/local/t/weather-lookup/0.5.0") }));
  // Chrome's own popup blocker would hide a frame that was let open one: the sandbox is what is tried here.
  page = keep(ENGINE === "chromium" ? await browser({ flags: ["--disable-popup-blocking"] }) : await playwright(ENGINE));
  ({ sign } = person(page, KERNEL));
  await rings().catch((why) => {
    console.error(`\nFAILED in ${ENGINE} after ${passed} steps`);
    console.error(home.probes);
    throw why;
  });
}, 120_000);
