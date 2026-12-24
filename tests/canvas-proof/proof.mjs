// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The canvas proof, run in the official Playwright image by run.sh against a
// `cyfr` release holding the shipped canvas and the proof's tinctures
// (tinctures/), the canvases written for it, the feed bound for them and
// the workspace threads that name them (fixture.exs through run.sh). It
// establishes, in real browsers, the Prism shell's canvases as they are now
// built: each thread has its canvas, the daily thread the layout's and each
// workspace thread the one its row names, an ordinary HTML page in a
// sandboxed iframe, written through `canvas.write` on the vanilla template
// or shipped as a tincture page, driven through the shell's bridge, the
// canvas validation, the chord and the swipe that move between threads, and
// the windows.
//
// For every browser the image ships, the fixture's person opens the shell
// and the proof drives the steps the README names, each recorded by name
// with the browsers it runs on, its observation and its result (STEPS).
// Chromium runs every step; Firefox and WebKit run the browser-behaviour
// steps (`request`, `connection_allowlist`, `policy`,
// `card_double_click`, `question_double_click`).
// A browser that cannot launch fails its steps and is recorded absent, never
// as a pass.
//
// The measurement (Chromium) times 20 frame opens (the chord that moves to
// a thread to the shell's receipt of its live canvas frame's `ready`) and
// 20 validations (the chord to the shell's receipt of the validation
// frame's `ready`) on `performance.now()` in the shell's document, read
// through an init script (INSTRUMENT) that records the chord and wraps the
// shell's port handlers.
// It changes no message and records nothing of a boot, bearer, argument or
// stream payload. Each number is held to its budget (BUDGET_MS, which
// states the statistic and the two canvas budgets) for the host class the run
// names, at both viewports, and a record over either fails the run.
//
// The containment of a canvas's code against the host page, siblings and
// served versions is the hostile-frame proof's and a separate deliverable's
// (README.md); this proof drives the canvas-specific rows itself in `policy`
// and `connection_allowlist`: the page's served policy, a foreign script
// element, a fetch its `connect-src` refuses, Chromium's connection
// allowlist against a peer connection, the shared data routes' and the data
// path's refusals of a canvas credential, and an `open` carrying arguments.
//
// The server's part of each fixture action is run.sh's, asked for through
// OUT_DIR (`ask-N.json`, answered `answer-N.json`); a request carries the
// command and its non-secret arguments, and run.sh holds the session token.
//
// This proof starts no execution worker: every feed result it shows is a fixed result the
// fixture accepted. No bearer, token, cookie or credential reaches its
// record: each observation is redacted as it is noted, and the record's own
// checks (`recordChecks`) refuse a record that carries one.
//
// Every browser reaches the release at https://cyfr.test through the
// harness's proxy (tests/browser/lib.mjs), Chromium as its full build,
// which trusts the run's authority, and the attacker's recording endpoint
// at https://attacker.test.
//
// Usage: node proof.mjs SEGMENT COOKIE OUT_DIR VIEWPORT NARROWING HOST_CLASS MEMBER_SEGMENT MEMBER_COOKIE
//        (NARROWING may be empty; HOST_CLASS is a class of BUDGET_MS)
//    or: node proof.mjs --check-record RECORD_JSON [SECRETS_JSON]

import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { hostname, cpus } from "node:os";
import { createSocket } from "node:dgram";
import { request as httpRequest } from "node:http";
import { connect as tcpConnect } from "node:net";
import { randomBytes } from "node:crypto";
// Its asks and redaction only: lib.mjs loads without Playwright's library,
// so the record check runs without a browser.
import { ask as askRunSh, redact as redactKnown } from "../browser/lib.mjs";

// Each step and the browsers it runs on, in the record's order.
const ALL = ["chromium", "firefox", "webkit"];
const STEPS = [
  ["two_canvases", ["chromium"]],
  ["attention_moves", ["chromium"]],
  ["finished_fold", ["chromium"]],
  ["kanban_layout", ["chromium"]],
  ["kanban_move", ["chromium"]],
  ["overview_layout", ["chromium"]],
  ["overview_answer", ["chromium"]],
  ["village_layout", ["chromium"]],
  ["village_act", ["chromium"]],
  ["switch", ["chromium"]],
  ["written_canvas", ["chromium"]],
  ["feed_chart", ["chromium"]],
  ["app_over_canvas", ["chromium"]],
  ["dock", ["chromium"]],
  ["window_drag", ["chromium"]],
  ["tile_narrows", ["chromium"]],
  ["covered_windows", ["chromium"]],
  ["frame_kept", ["chromium"]],
  ["hidden_canvas", ["chromium"]],
  ["aqua_afloat", ["chromium"]],
  ["aqua_docked", ["chromium"]],
  ["controls", ["chromium"]],
  ["thread_menu", ["chromium"]],
  ["kanban_members", ["chromium"]],
  ["state_board", ["chromium"]],
  ["validation_failures", ["chromium"]],
  ["crash_fallback", ["chromium"]],
  ["request", ALL],
  ["connection_allowlist", ALL],
  ["policy", ALL],
  ["playground", ALL],
  ["card_link", ALL],
  ["card_double_click", ALL],
  ["question_double_click", ALL],
  ["disconnect", ["chromium"]],
  ["failed_fire", ["chromium"]],
  ["page_reload", ["chromium"]],
  ["walkthrough", ALL],
];

// The order a browser runs its steps in. The browser-behaviour steps run on
// the canvases held steady (markets, the probe); the steps on canvas-broken,
// one of which ends in the fallback, the socket cut and the scheduler's
// fire, and the reload under a page come last.
const ORDER = [
  "two_canvases", "attention_moves", "finished_fold", "kanban_layout", "kanban_move", "overview_layout", "overview_answer",
  "village_layout", "village_act",
  "switch", "written_canvas", "feed_chart", "app_over_canvas", "dock", "window_drag", "tile_narrows", "covered_windows", "frame_kept",
  "hidden_canvas", "aqua_afloat", "aqua_docked", "controls", "thread_menu", "kanban_members", "state_board", "card_link",
  "request", "connection_allowlist", "policy", "playground",
  "card_double_click", "question_double_click",
  "validation_failures", "crash_fallback", "disconnect", "failed_fire", "page_reload", "walkthrough",
];

const VIEWPORTS = {
  desktop: { width: 1280, height: 900, posture: "desk", device: "the PC" },
  "720x720": { width: 720, height: 720, posture: "hand", device: "the phone" },
};

const CLOCK = "performance.now() in the shell's document, Chromium";
const SAMPLES = 20;
// By host class, the statistic each number is held to and the milliseconds
// it must not exceed, at either viewport: `reference` is the host the budget
// was stated on and holds the p95; `github-hosted`, whose runners' CPUs and
// neighbours are outside our control, holds the median, which over 98 records
// never passed 140 ms while about one sample in a hundred passed 200 ms. A
// record names its class as it names its viewport.
const BUDGET_MS = {
  reference: { stat: "p95", frame_open_ms: 100, validation_ms: 100 },
  "github-hosted": { stat: "p50", frame_open_ms: 160, validation_ms: 160 },
};
// A sample with no `ready` within this long fails the run.
const SAMPLE_MS = 10_000;

// The shipped canvas the seed installs (seed/entries/local/t/canvas/), by
// its version.
const SHIPPED_CANVAS = "0.15.6";

// ---- the record ----------------------------------------------------------------

const record = { steps: {}, browsers: {}, measurement: {} };
const secrets = [];

// Credentials a browser's sentence or an address may carry, and every
// secret this run knew (lib.mjs `redact`).
const redact = (text) => redactKnown(text, secrets);

const redacted = (value) => JSON.parse(redact(JSON.stringify(value === undefined ? null : value)));

// The FAILED results noted since the step runner last read them, for it
// to add what the shell draws (runBrowser).
const failedSince = [];

// One observation of a step in one browser: `held` false fails the run.
function note(step, browser, held, observation) {
  const entry = record.steps[step] || (record.steps[step] = { on: browsersOf(step), browsers: {} });
  const one = (entry.browsers[browser] = { result: held ? "held" : "FAILED", observation: redacted(observation) });
  if (!held) failedSince.push(one);
  console.log(`${held ? "held  " : "FAILED"} ${step} [${browser}] ${redact(JSON.stringify(observation)).slice(0, 900)}`);
  return held;
}

// A browser that could not launch: its steps are absent, never a pass.
function absent(step, browser, why) {
  const entry = record.steps[step] || (record.steps[step] = { on: browsersOf(step), browsers: {} });
  entry.browsers[browser] = { result: "absent", observation: null, why: redact(why).slice(0, 300) };
  console.log(`absent ${step} [${browser}] ${redact(why).slice(0, 300)}`);
}

const browsersOf = (step) => (STEPS.find(([name]) => name === step) || [null, []])[1];

// ---- the record's own checks ---------------------------------------------------

// The budget row of a host class, or null for a class the table lacks.
function budgetOf(hostClass) {
  return typeof hostClass === "string" && Object.hasOwn(BUDGET_MS, hostClass) ? BUDGET_MS[hostClass] : null;
}

const hasObservation = (value) =>
  value !== null && value !== undefined && (typeof value !== "object" || Object.keys(value).length > 0);

// What a measurement lacks of being complete: SAMPLES samples of each
// number, each a time, as many as its count says, both statistics of each
// number, and no error. The live run and --check-record both hold a record
// to it, through recordChecks; every sentence returned names one lack.
function measurementGaps(m) {
  const gaps = [];
  for (const [count, key, label] of [["open", "frame_open_ms", "frame open"], ["validation", "validation_ms", "validation"]]) {
    const samples = m.samples_ms && Array.isArray(m.samples_ms[count]) ? m.samples_ms[count] : [];
    if (samples.length !== SAMPLES) gaps.push(`the measurement has ${samples.length} ${label} samples of ${SAMPLES}`);
    else if (!samples.every((x) => typeof x === "number" && Number.isFinite(x) && x >= 0)) gaps.push(`a ${label} sample is not a time`);
    else if (!m.counts || m.counts[count] !== SAMPLES) gaps.push(`the measurement counts ${m.counts ? m.counts[count] : "no"} ${label} samples, not the ${SAMPLES} it carries`);
    const stat = m[key];
    const both = stat !== null && typeof stat === "object" && [stat.p50, stat.p95].every((v) => typeof v === "number" && Number.isFinite(v));
    if (!both) gaps.push(`the measurement has no ${label} p50 and p95`);
  }
  if (m.error) gaps.push(`the measurement did not finish: ${m.error}`);
  return gaps;
}

// Each check the record must pass, as the failure cases name them; every
// sentence returned is a failure.
function recordChecks(rec, knownSecrets = []) {
  const fails = [];
  const text = JSON.stringify(rec);

  if (rec.narrowed) fails.push("the record is of a narrowed run, not the proof's whole matrix");

  // A step reported without its observation, and a browser's absence shown
  // as a pass.
  for (const [step, browsers] of STEPS) {
    const entry = rec.steps && rec.steps[step];
    if (!entry) {
      fails.push(`step ${step} has no result`);
      continue;
    }
    for (const browser of browsers) {
      const one = entry.browsers && entry.browsers[browser];
      if (!one) {
        fails.push(`step ${step} [${browser}] has no result`);
        continue;
      }
      const launched = rec.browsers && typeof rec.browsers[browser] === "string" && rec.browsers[browser] !== "";
      if (!launched && one.result !== "absent") fails.push(`step ${step} [${browser}] reports a browser that never launched as ${one.result}`);
      if (one.result === "absent" && launched) fails.push(`step ${step} [${browser}] is absent in a browser that launched`);
      if (one.result !== "absent" && !hasObservation(one.observation)) fails.push(`step ${step} [${browser}] is ${one.result} with no observation`);
      if (!["held", "FAILED", "absent"].includes(one.result)) fails.push(`step ${step} [${browser}] has no result the proof knows: ${one.result}`);
    }
  }

  // A measurement reported without its date and host, or short of complete.
  const m = rec.measurement || {};
  if (!rec.date || !m.date) fails.push("the record carries no date");
  if (!rec.host || !rec.host.name || !rec.host.cpu || !m.host || !m.host.name || !m.host.cpu) {
    fails.push("the record carries no host (name and CPU)");
  }
  if (!rec.host || !Number.isInteger(rec.host.cores) || !m.host || !Number.isInteger(m.host.cores)) {
    fails.push("the record carries no core count");
  }
  fails.push(...measurementGaps(m));
  if (!m.clock) fails.push("the measurement names no clock");

  // A statistic over its class's budget, or none to hold to it. The budget is
  // this file's, never the record's own; the class is the record's, and a
  // record naming no class, or one the table lacks, has no budget to pass.
  const hostClass = rec.host && rec.host.class;
  const budget = budgetOf(hostClass);
  if (!budget) {
    fails.push(hostClass === undefined || hostClass === null || hostClass === ""
      ? "the record names no host class, so no budget holds its measurement"
      : `the record names the host class ${JSON.stringify(hostClass)}, which has no budget`);
  } else if (!m.host || m.host.class !== hostClass) {
    fails.push(`the measurement's host class is not the record's, ${hostClass}`);
  }
  for (const [key, label] of [["frame_open_ms", "frame open"], ["validation_ms", "validation"]]) {
    if (!budget) break;
    const value = m[key] && m[key][budget.stat];
    if (typeof value !== "number" || !Number.isFinite(value)) {
      fails.push(`the measurement has no ${label} ${budget.stat} to hold to the ${hostClass} budget of ${budget[key]} ms`);
    } else if (value > budget[key]) {
      fails.push(`the ${label} ${budget.stat} is ${value} ms at ${m.viewport || rec.viewport} on the ${hostClass} class, over its budget of ${budget[key]} ms`);
    }
  }

  // A fixed feed result reported as an executed run.
  if (rec.executed_runs !== 0) fails.push("the record claims executed runs");
  if (rec.feed_results !== "fixed") fails.push("the record does not say its feed results are fixed");
  for (const [step, entry] of Object.entries(rec.steps || {})) {
    for (const [browser, one] of Object.entries(entry.browsers || {})) {
      if (/"executed":true/.test(JSON.stringify(one.observation))) {
        fails.push(`step ${step} [${browser}] reports a feed result as an executed run`);
      }
    }
  }
  const chart = rec.steps && rec.steps.feed_chart && rec.steps.feed_chart.browsers && rec.steps.feed_chart.browsers.chromium;
  if (chart && chart.result === "held" && !(chart.observation && chart.observation.executed === false)) {
    fails.push("feed_chart does not say its result is a fixed one");
  }
  const fire = rec.steps && rec.steps.failed_fire && rec.steps.failed_fire.browsers && rec.steps.failed_fire.browsers.chromium;
  if (fire && fire.observation && typeof fire.observation.runs === "number" && fire.observation.runs !== 0) {
    fails.push("failed_fire records a run that executed");
  }

  // Any credential value.
  for (const s of knownSecrets || []) {
    if (s && text.includes(s)) fails.push("the record carries a credential value");
  }
  if (/\/_s\/(?!\[credential\])[^/"'\s]/.test(text) || /\/_c\/v1\/(?!\[credential\])[^/"'\s]/.test(text)) {
    fails.push("the record carries an asset credential");
  }
  if (/SFMyNTY\./.test(text)) fails.push("the record carries a signed token");
  if (/Bearer\s+(?!\[secret\])\S/i.test(text)) fails.push("the record carries a bearer");

  return [...new Set(fails)];
}

// ---- asks of run.sh ------------------------------------------------------------

let OUT = null;
let sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

const ask = (request, options) => askRunSh(request, { outDir: OUT, timeoutMs: 60_000, ...options });

const OK = (answer) => answer && typeof answer === "object" && answer.ok && typeof answer.ok === "object";

async function versions(canvas) {
  const answer = await ask({ op: "versions", canvas });
  if (!OK(answer)) throw new Error(`the versions of ${canvas} could not be read: ${JSON.stringify(answer)}`);
  return { ...answer.ok.document, revision: answer.ok.revision };
}

async function feedState(feed) {
  const answer = await ask({ op: "state", feed });
  if (!answer || typeof answer.live !== "boolean") throw new Error(`the state of feed ${feed} could not be read: ${JSON.stringify(answer)}`);
  return answer;
}

// ---- the instrument (the shell's document) ---------------------------------------
//
// An init script on the shell's page alone (a frame's document is left as
// it is). It records performance.now() in a capture-phase keydown of the
// chord that moves between threads (Ctrl+Alt with ArrowLeft or ArrowRight)
// on the shell's window, which runs before the canvas hook's own keydown
// listener pushes `switch_canvas`, and wraps MessagePort.prototype's
// onmessage setter, so a handler the shell's bridge sets is called through
// a wrapper that first
// records, for each message a frame posts the shell, performance.now() with
// the message's verb and frame, and whether the bridge dropped that message
// (its frame's data-dropped moved as the handler ran). It counts the
// messages it saw and the ones it handed on, records each load of a frame's
// iframe (a capture-phase load on the document, since a load's path stops
// short of the window, seen before the bridge's own handler counts it) with
// the frame and its place (`data-canvas-place`), and records, in a
// capture-phase listener, what the canvas hook tells each canvas frame is
// covered (the `cyfr:to-canvas` events on the frame's element whose verb
// is `covered`): nothing else.
const INSTRUMENT = `(() => {
  if (window.top !== window) return;
  const marks = { moves: [], receipts: [], loads: [], seen: 0, handed: 0, covered: [] };
  Object.defineProperty(window, "__canvasInstrument", { value: marks, configurable: true });
  const frameEl = (id) => {
    try { return document.querySelector('iframe[data-frame-id="' + (window.CSS ? CSS.escape(id) : id) + '"]'); }
    catch (_error) { return null; }
  };
  const droppedOf = (el) => (el ? Number(el.dataset.dropped || "0") : null);
  document.addEventListener("load", (event) => {
    const el = event.target;
    if (el && el.tagName === "IFRAME" && el.dataset && el.dataset.frameId)
      marks.loads.push({ at: performance.now(), frame: el.dataset.frameId, place: (el.closest("[data-canvas-place]") || { dataset: {} }).dataset.canvasPlace || null });
  }, true);
  window.addEventListener("keydown", (event) => {
    if (!event.ctrlKey || !event.altKey || event.metaKey || event.shiftKey) return;
    if (event.key === "ArrowRight" || event.key === "ArrowLeft")
      marks.moves.push({ at: performance.now(), direction: event.key === "ArrowRight" ? "next" : "previous" });
  }, true);
  window.addEventListener("cyfr:to-canvas", (event) => {
    const detail = event.detail;
    if (!detail || detail.verb !== "covered" || !event.target || !event.target.dataset) return;
    marks.covered.push({ frame: event.target.dataset.frameId, rects: (detail.args && detail.args.rects) || [] });
  }, true);
  const proto = (typeof MessagePort === "function") && MessagePort.prototype;
  const desc = proto && Object.getOwnPropertyDescriptor(proto, "onmessage");
  if (desc && desc.set && desc.get) {
    Object.defineProperty(proto, "onmessage", {
      configurable: true,
      enumerable: desc.enumerable,
      get() { return desc.get.call(this); },
      set(handler) {
        if (typeof handler !== "function") return desc.set.call(this, handler);
        const wrapped = function (event) {
          marks.seen += 1;
          const data = event && event.data;
          let receipt = null;
          let el = null;
          let before = null;
          if (data && typeof data === "object" && typeof data.verb === "string" && typeof data.frame === "string") {
            el = frameEl(data.frame);
            before = droppedOf(el);
            receipt = {
              at: performance.now(), wall: Date.now(), verb: data.verb, frame: data.frame,
              kind: el ? (el.dataset.frameKind || null) : null,
              dropped_before: before,
            };
            marks.receipts.push(receipt);
          }
          try {
            return handler.call(this, event);
          } finally {
            marks.handed += 1;
            if (receipt) {
              const after = droppedOf(frameEl(data.frame));
              receipt.dropped_after = after;
              receipt.dropped = before !== null && after !== null ? after > before : null;
            }
          }
        };
        return desc.set.call(this, wrapped);
      },
    });
  }
})();`;

const instrument = (page) =>
  page.evaluate(() => {
    const m = window.__canvasInstrument;
    return m ? { moves: [...m.moves], receipts: [...m.receipts], loads: [...m.loads], seen: m.seen, handed: m.handed, covered: [...m.covered] } : null;
  });

// The instrument's receipts after index `from`, of `frame` and `verb`.
const receiptsOf = (marks, from, frame, verb) =>
  marks.receipts.slice(from).filter((r) => (!frame || r.frame === frame) && (!verb || r.verb === verb));

// The center of `locator` in the page's viewport, scrolled into view.
async function centerOf(locator) {
  await locator.scrollIntoViewIfNeeded();
  const b = await locator.boundingBox();
  return b ? { x: b.x + b.width / 2, y: b.y + b.height / 2 } : null;
}

// ---- the frame recorder (a canvas page's document) ------------------------------
//
// Wraps MessagePort.prototype.postMessage in one canvas frame, so every
// shell verb the page's SDK posts the shell is recorded, and a `card` verb
// with its acts. The page dispatches a verb synchronously in its click
// handler, so once a click returns, what it posted is here.
function installRecorder() {
  if (window.__posts) return true;
  const posts = [];
  Object.defineProperty(window, "__posts", { value: posts });
  const original = MessagePort.prototype.postMessage;
  MessagePort.prototype.postMessage = function (message, ...rest) {
    if (message && typeof message === "object" && typeof message.verb === "string") {
      posts.push({
        verb: message.verb,
        acts: (message.args && message.args.acts) || null,
        at: Date.now(),
      });
    }
    return original.call(this, message, ...rest);
  };
  return true;
}

const posts = (frame) => frame.evaluate(() => [...(window.__posts || [])]);

// ---- page readers ---------------------------------------------------------------

// The shipped canvas as drawn: its heading, the thread's day or title, and
// its section headings (without the count each carries).
const shippedDrawing = (frame) =>
  frame.evaluate(() => ({
    title: (document.querySelector("main h1") || { textContent: "" }).textContent.trim(),
    headings: [...document.querySelectorAll("h2")].map((h) => (h.firstChild ? h.firstChild.textContent.trim() : "")),
  })).catch(() => null);

// Opens the tincture `name` over the shipped canvas in `shown` by the
// canvas's own `open`, asked after a press in its frame, as a page's
// launcher asks it: the shipped canvas draws none, the door to the
// tinctures being the shell's, so the proof stands in for that press. The
// shell places the app as the thread's arrangement says.
async function openOver(page, shown, name) {
  const at = await centerOf(shown.frame.locator("main h1"));
  if (!at) throw new Error("the shipped canvas's heading could not be measured");
  await page.mouse.click(at.x, at.y);
  await shown.frame.evaluate((ref) => { window.cyfr.open(ref); }, `t:local.${name}`);
}

// A written or broken canvas's single line of text.
const rootText = (frame) =>
  frame.evaluate(() => {
    const root = document.getElementById("root");
    return root ? root.textContent : null;
  }).catch(() => null);

// The probe page's own state and its drawn candles.
const probeState = (frame) =>
  frame.evaluate(() => (window.__probe ? window.__probe.state() : null)).catch(() => null);

const candleCount = (frame) =>
  frame.evaluate(() => document.querySelectorAll(".candle").length).catch(() => 0);

// Wait until `read(frame)` satisfies `check`, and answer it.
async function until(frame, read, check, what, { timeoutMs = 20_000 } = {}) {
  return lib.waitFor(async () => {
    const value = await read(frame);
    return value && check(value) ? value : null;
  }, { timeoutMs, stepMs: 50, what });
}

// ---- the shell -----------------------------------------------------------------

let lib = null;

async function context(browser, name, base, cookie, viewport) {
  const touch = viewport.posture === "hand";
  const options = { viewport: { width: viewport.width, height: viewport.height }, hasTouch: touch };
  if (touch && name !== "firefox") options.isMobile = true;
  const ctx = await browser.newContext(options);
  await ctx.addInitScript(INSTRUMENT);
  await ctx.addInitScript(SOCKET_SENDS);
  // As a sign-in on the site's https origin leaves it.
  await ctx.addCookies([{ name: "_cyfr_key", value: cookie, url: base, httpOnly: true, secure: true, sameSite: "Lax" }]);
  return ctx;
}

// What each frame's stream connection sends, kept in the frame as
// `__socketSends` (`type` and `stream` of each message, never its
// credential), so a step can say what a hidden canvas asked for.
const SOCKET_SENDS = `(() => {
  if (window.top === window || typeof WebSocket !== "function") return;
  const sent = [];
  Object.defineProperty(window, "__socketSends", { value: sent, configurable: true });
  const send = WebSocket.prototype.send;
  WebSocket.prototype.send = function (data) {
    try {
      const message = JSON.parse(data);
      if (message && typeof message.type === "string") sent.push({ type: message.type, stream: message.stream || null });
    } catch (_error) { /* not the wire's */ }
    return send.call(this, data);
  };
})()`;

let SHELL_URL = null;

async function openShell(page, url = SHELL_URL) {
  await page.goto(url);
  await page.waitForSelector("#canvas", { state: "attached", timeout: 30_000 });
  await page.waitForSelector(".phx-connected", { timeout: 30_000 });
  await page.waitForSelector("#aqua-strip-doors", { state: "attached", timeout: 30_000 });
  await handAt(page, "canvas");
}

// The page loaded again where it is. In the hand a thread's address comes
// up on its messages, a moment after the strip is drawn.
async function reloadShell(page) {
  await page.reload();
  await page.waitForSelector(".phx-connected", { timeout: 30_000 });
  await page.waitForSelector("#aqua-strip-doors", { state: "attached", timeout: 30_000 });
  if (inHand(page) && /\/workspace\//.test(new URL(page.url()).pathname))
    await lib.waitFor(async () => ((await handShows(page)) === "messages" ? true : null), { timeoutMs: 15_000, stepMs: 50, what: "the reloaded thread's messages" });
}

// The hand's screen (under HAND_WIDTH pixels) shows one thing at a time:
// the strip, which is its first screen, or the thread on it, its messages
// or its canvas. `at` is the one wanted, reached as a person reaches it: a
// thread by its row of the strip, the strip by the way back in a thread's
// head, and the messages and the canvas by the switch beside it. The desk
// shows all three, and nothing is pressed there.
const HAND_WIDTH = 1024;
// The height of the head the hand's canvas stands under.
const HAND_HEAD = 48;
// The strip's two tabs, and one pressed, its list in place.
const aquaTab = "#aqua-panel-button";
const chatsTab = "#aqua-strip-chats";
async function chooseTab(page, tab) {
  await page.click(tab);
  await page.waitForSelector(`${tab}[aria-selected="true"]`);
}

const inHand = (page) => page.viewportSize().width < HAND_WIDTH;
const handShows = (page) => page.evaluate(() => {
  const root = document.getElementById("aqua-panel-root").dataset;
  return root.showing === "list" ? "strip" : root.open ? "messages" : "canvas";
});
async function handAt(page, at) {
  if (!inHand(page)) return;
  const turned = (to) => lib.waitFor(async () => ((await handShows(page)) === to ? true : null), { timeoutMs: 15_000, stepMs: 50, what: `the hand at its ${to}` });
  const now = await handShows(page);
  if (now === at) return;
  if (at === "strip") await page.click('[data-test="to-strip"]:visible');
  else if (now === "strip") {
    // Its row is under its own tab, which another may have been chosen over.
    const row = page.locator('#aqua-strip-threads [phx-value-id][aria-current="true"]').first();
    for (const tab of [aquaTab, chatsTab]) {
      if (!(await row.count())) await chooseTab(page, tab);
    }
    await row.click();
    await turned("messages");
    return handAt(page, at);
  } else await page.click(`[data-test="sides"] [phx-value-side="${at}"]:visible`);
  await turned(at);
}

// The shown canvas frame: its frame id, state and inertness, and the
// Playwright frame once its page has loaded.
async function shownCanvasFrame(page) {
  const el = await page.$('[data-canvas-place="canvas"][data-canvas-shown="true"] iframe[data-frame-kind="canvas"]');
  if (!el) return null;
  const facts = await el.evaluate((e) => ({ id: e.getAttribute("data-frame-id"), state: e.getAttribute("data-frame-state"), inert: e.inert === true })).catch(() => null);
  if (!facts) return null;
  const frame = await el.contentFrame();
  return frame && frame.url() && frame.url() !== "about:blank" ? { ...facts, el, frame } : null;
}

// A canvas or tincture frame by its frame id, shown or not: its state,
// inertness, place and the Playwright frame.
async function canvasFrame(page, id) {
  const el = await page.$(`iframe[data-frame-id="${id}"]`);
  if (!el) return null;
  const facts = await el.evaluate((e) => ({
    id: e.getAttribute("data-frame-id"),
    state: e.getAttribute("data-frame-state"),
    inert: e.inert === true,
    dropped: e.dataset.dropped || "0",
    place: e.closest("[data-canvas-place]") ? e.closest("[data-canvas-place]").getAttribute("data-canvas-place") : null,
    shown: e.closest("[data-canvas-shown]") ? e.closest("[data-canvas-shown]").getAttribute("data-canvas-shown") === "true" : null,
  })).catch(() => null);
  if (!facts) return null;
  const frame = await el.contentFrame();
  return { ...facts, el, frame };
}

// ---- the threads ---------------------------------------------------------------

// The threads by the proof's name: `start` is the daily thread, each other
// a workspace thread whose row names the canvas of the same name (or the
// one `makeThread` was given). `order` is the shell's: the daily thread
// first, then each workspace thread not archived, the newest first, as the
// shell lists them and a new one goes first.
const threads = new Map([["start", "daily"]]);
let order = ["start"];

const nameOf = (subject) => {
  for (const [name, s] of threads) if (s === subject) return name;
  return null;
};

// The thread a canvas frame draws, by its frame id, as the frame's own
// `cyfr.thread` says it (`daily`, or the workspace thread's id): read once
// a frame and kept, since a frame is opened for one thread.
const frameSubjects = new Map();

// The thread canvas frame `el` draws, its subject, read from its page once
// and kept by frame id; null while its page has not taken its open.
async function subjectOf(el, id) {
  if (!frameSubjects.has(id)) {
    const frame = await el.contentFrame().catch(() => null);
    const subject = frame ? await frame.evaluate(() => (window.cyfr && window.cyfr.thread ? window.cyfr.thread.id : null)).catch(() => null) : null;
    if (typeof subject !== "string") return null;
    frameSubjects.set(id, subject);
  }
  return frameSubjects.get(id);
}

// Every frame the shell holds mounted, shown or not: its id, its kind and,
// for a canvas frame, the subject of the thread it draws.
async function heldFrames(page) {
  const held = [];
  for (const el of await page.$$("iframe[data-frame-id]")) {
    const facts = await el.evaluate((e) => ({ id: e.getAttribute("data-frame-id"), kind: e.getAttribute("data-frame-kind") })).catch(() => null);
    if (!facts) continue;
    held.push({ ...facts, subject: facts.kind === "canvas" ? await subjectOf(el, facts.id) : null });
  }
  return held;
}

// The shown canvas frame (shownCanvasFrame) with the thread it draws, its
// `subject` and the proof's `name` for it; null while no canvas frame is
// shown or its page has not taken its open.
async function shownThread(page) {
  const s = await shownCanvasFrame(page);
  if (!s) return null;
  const subject = await subjectOf(s.el, s.id);
  if (subject === null) return null;
  return { ...s, subject, name: nameOf(subject) };
}

// Wait until the shown canvas frame draws thread `name`, live, and answer it.
const showing = (page, name, what, { timeoutMs = 15_000, frame = null } = {}) =>
  lib.waitFor(async () => {
    const s = await shownThread(page);
    return s && s.name === name && s.state === "live" && (frame === null || s.id === frame) ? s : null;
  }, { timeoutMs, stepMs: 50, what });

const CHORD = { next: "Control+Alt+ArrowRight", previous: "Control+Alt+ArrowLeft" };

// The app the keys act on, as the canvas hook finds it: with one active the
// chord tiles it, and with none it moves between threads.
const ACTIVE_APP = '[data-canvas-frame][data-canvas-active="true"]';
const activeApp = (page) => page.$(ACTIVE_APP).then((el) => el !== null).catch(() => false);

// The strip a swipe between threads is made on: the screen's edge, where one
// is drawn (in the hand, and for a dock that hides by itself), else the
// dock; its box and, as `x`, a point at its left where no button is. Null
// with neither: the desk with nothing open.
const dockStretch = (page) =>
  page.evaluate(() => {
    const strip = document.getElementById("canvas-dock-edge") || document.getElementById("canvas-dock");
    if (!strip) return null;
    const box = strip.getBoundingClientRect();
    return { x: box.x + 4, y: box.y + box.height / 2, right: box.right - 4 };
  }).catch(() => null);

// The shell's page holds the focus, so a key reaches it: a frame's keys
// stay in the frame. A frame holding it is blurred from the shell's page;
// where the browser keeps the focus in the frame, the person clicks the
// dock's own stretch.
async function shellFocus(page) {
  const off = await page.evaluate(() => {
    const el = document.activeElement;
    if (el && el.tagName === "IFRAME") el.blur();
    const now = document.activeElement;
    return !(now && now.tagName === "IFRAME");
  }).catch(() => false);
  if (off) return;
  const at = await dockStretch(page);
  if (at) await page.mouse.click(at.x, at.y);
}

// A move between threads about to be made on `page`, kept on that page
// (`page.__moves`): when (this process's clock, as the page's receipts'
// `wall`), how, and which way, a chord's next or previous and a swipe's
// the way the pointer goes, leftward to the next thread and rightward to
// the one before. From a page's first move on, the shell's socket keeps
// each switch_canvas event it pushes, its direction or thread, and the
// status of its reply, the last twenty, beside whatever logger the socket
// had (`__switches`). A thread shown past the one moved to then says
// whether the proof moved once more, the page pushed once more, or the
// shell moved with no push (diagnose).
async function moving(page, how, direction) {
  await page.evaluate(() => {
    if (window.__switches || !window.liveSocket) return;
    const kept = (window.__switches = []);
    const socket = window.liveSocket.socket;
    const before = socket.logger;
    const pushed = new Set();
    // The socket calls its logger with whatever it logs, a sentence alone
    // among them: the record checks what it reads, nothing it throws
    // reaches the socket, and the logger the socket had is called as the
    // socket called this one.
    socket.logger = function (kind, msg, data) {
      try {
        const ref = typeof msg === "string" ? (msg.match(/\((?:[^,]*, )?(\d+)\)\s*$/) || [])[1] : undefined;
        if (kind === "push" && data && data.event === "switch_canvas") {
          pushed.add(ref);
          kept.push({ wall: Date.now(), pushed: ref, value: data.value });
        } else if (kind === "receive" && pushed.has(ref)) {
          kept.push({ wall: Date.now(), reply: ref, status: data && data.status });
        }
        if (kept.length > 20) kept.splice(0, kept.length - 20);
      } catch {}
      if (before) before.apply(this, arguments);
    };
  }).catch(() => null);
  (page.__moves || (page.__moves = [])).push({ wall: Date.now(), how, direction });
}

// The chord that moves to the next or the previous thread, pressed on the
// shell's page.
async function chord(page, direction) {
  await shellFocus(page);
  await moving(page, "chord", direction);
  await page.keyboard.press(CHORD[direction]);
}

// How a swipe is made in the browser running: a touch swipe in the hand in
// Chromium, whose touch input the proof drives, and a pointer drag
// otherwise.
let swipePointer = "mouse";

// One move to the next or the previous thread, as a person makes it: the
// chord where no app is active, and a swipe on the dock where one is,
// which the chord would tile. Answers which.
async function move(page, direction) {
  if (await activeApp(page)) {
    await swipe(page, swipePointer, direction === "next" ? "leftward" : "rightward");
    return "swipe";
  }
  await chord(page, direction);
  return "chord";
}

// One move from the thread shown toward thread `name`, over the order the
// proof knows, and nothing waited for.
async function moveToward(page, name) {
  const now = await shownThread(page);
  const from = now ? order.indexOf(now.name) : -1;
  const to = order.indexOf(name);
  if (from < 0 || to < 0 || from === to) throw new Error(`no move from ${now && now.name} toward ${name} over ${order.join(", ")}`);
  return move(page, to > from ? "next" : "previous");
}

// Show thread `name` (unless it is shown already), moving one thread at a
// time toward it over the order the proof knows and reading after each move
// which thread the shell shows, and answer its live, loaded frame: the
// frame shown after the moves, not the one shown before them. `moves` says
// how each move was made.
async function showCanvas(page, name, { timeoutMs = 45_000 } = {}) {
  if (!threads.has(name)) throw new Error(`the proof knows no thread ${name}`);
  const before = await shownCanvasFrame(page);
  const deadline = Date.now() + timeoutMs;
  const moves = [];
  for (;;) {
    const now = await shownThread(page);
    if (now && now.name === name && now.state === "live" && !(moves.length && before && now.id === before.id)) {
      return { ...now, moves };
    }
    if (Date.now() > deadline) throw new Error(`thread ${name} shown live: not within ${timeoutMs} ms, ${moves.length} move(s) made, ${JSON.stringify(now && { name: now.name, state: now.state })} shown`);
    if (now && now.name !== name) {
      moves.push(await moveToward(page, name));
      await lib.waitFor(async () => {
        const s = await shownCanvasFrame(page);
        return s && s.id !== now.id ? true : null;
      }, { timeoutMs: 10_000, stepMs: 50, what: `a move from ${now.name} toward ${name}` }).catch(() => null);
    } else {
      await sleep(50);
    }
  }
}

// The system layer's open prompt: its kind, description and offers.
async function prompt(page) {
  return page.evaluate(() => {
    const layer = document.getElementById("system-layer-desktop");
    const dialog = document.getElementById("system-layer-desktop-dialog");
    if (!layer || layer.dataset.open !== "true" || !dialog) return null;
    const text = (attribute) => {
      const id = dialog.getAttribute(attribute);
      const el = id && document.getElementById(id);
      return el ? el.textContent.trim() : "";
    };
    const kind = dialog.querySelector("[data-kind]");
    return {
      kind: kind ? kind.dataset.kind : null,
      title: text("aria-labelledby"),
      description: text("aria-describedby"),
      offers: [...dialog.querySelectorAll("button[phx-value-offer]")].map((b) => ({ offer: b.getAttribute("phx-value-offer"), label: b.textContent.trim() })),
    };
  }).catch(() => null);
}

// The fallback's notice, as the system layer draws it outside every frame:
// its words and its offers, or null while none is drawn. It is closed until
// the dock's button opens it (`openNotice`).
async function notice(page) {
  return page.evaluate(() => {
    const el = document.getElementById("system-layer-desktop-notice");
    if (!el) return null;
    return {
      id: el.dataset.noticeId,
      text: el.textContent.replace(/\s+/g, " ").trim(),
      offers: [...el.querySelectorAll("button[phx-value-offer]")].map((b) => ({ offer: b.getAttribute("phx-value-offer"), label: b.textContent.trim() })),
    };
  }).catch(() => null);
}

const fallbackNotice = (page, timeoutMs = 20_000) =>
  lib.waitFor(async () => (await notice(page)) || null, { timeoutMs, stepMs: 50, what: "the fallback's notice" });

async function openNotice(page) {
  if (!(await page.$("#system-layer-desktop-notice:popover-open"))) await page.click("#canvas-notice");
  await page.waitForSelector("#system-layer-desktop-notice:popover-open");
}

// The window the shown canvas holds open, by its frame, or null.
const shownWindow = (page) =>
  page.evaluate(() => {
    const wrapper = document.querySelector('[data-canvas-place="window"][data-canvas-shown="true"]');
    const iframe = wrapper && wrapper.querySelector("iframe");
    return iframe ? { id: iframe.dataset.frameId, state: iframe.dataset.frameState } : null;
  }).catch(() => null);

// Whether Aqua's panel is open, and her tab, the first of the strip's, in
// reach of a press.
const aquaState = (page) =>
  page.evaluate(() => {
    const button = document.getElementById("aqua-panel-button");
    return button ? { present: true, open: document.getElementById("aqua-panel-root").dataset.open === "true", inert: button.closest("[inert]") !== null } : { present: false };
  }).catch(() => null);

// Aqua's panel opened on the thread on screen: on the desk by Ctrl+J, the
// focus put on Aqua's tab first, so the key is the shell's own page's and no
// frame's; in the hand the thread's messages. And closed over it.
async function openPanel(page) {
  if (await page.locator("#aqua-panel-sheet").isVisible()) return;
  if (inHand(page)) return handAt(page, "messages");
  await page.locator("#aqua-panel-button").focus();
  await page.keyboard.press("Control+j");
  await page.waitForSelector("#aqua-panel-sheet");
}

async function closePanel(page) {
  if (inHand(page)) return handAt(page, "canvas");
  if (await page.locator("#aqua-panel-sheet").count()) await page.locator("#aqua-panel-close").click();
  await page.waitForSelector("#aqua-panel-sheet", { state: "detached" });
}

// What the shell draws, for a step that did not find what it expected.
async function diagnose(page) {
  const frames = await page.$$eval("[data-canvas-frame]", (els) => els.map((e) => {
    const f = e.querySelector("iframe");
    return {
      place: e.dataset.canvasPlace, shown: e.dataset.canvasShown, kind: f ? f.dataset.frameKind : null,
      id: f ? f.dataset.frameId : null, state: f ? f.dataset.frameState : null, dropped: f ? f.dataset.dropped || "0" : null,
      refusal: e.querySelector("[data-tincture-state]") ? e.querySelector("[data-tincture-state]").dataset.tinctureState : null,
    };
  })).catch(() => []);
  const marks = await instrument(page).catch(() => null);
  return {
    url_path: await page.evaluate(() => location.pathname).catch(() => null),
    shown: await shownThread(page).then((t) => t && { thread: t.name, subject: t.subject, frame: t.id, state: t.state }).catch(() => null),
    order,
    prompt: await prompt(page),
    frames,
    receipts: marks && marks.receipts.slice(-12),
    log: (page.__log || []).slice(-12),
    moves: (page.__moves || []).slice(-12),
    switches: await page.evaluate(() => (window.__switches || null)).catch(() => null),
  };
}

// ---- the layout and the threads' arrangements ----------------------------------

const posture = (tinctures = []) => ({ desk: { tinctures }, hand: { tinctures } });

// canvas-full as a window over the right half of a canvas, on the desk.
const windowed = [{
  tincture: "t:local.canvas-full", placement: "window", order: 0, minimised: false,
  geometry: { x: 5000, y: 0, w: 5000, h: 10000 },
}];

// canvas-full as a thread's full tincture, minimised, so it opens when the
// canvas asks for it.
const fullMinimised = [{ tincture: "t:local.canvas-full", placement: "full", order: 0, minimised: true }];

// The person's layout: the shipped canvas draws the daily thread (`start`)
// and is the default for workspace threads, and the daily thread holds
// `apps`, canvas-full as its full tincture, minimised, unless a step says.
const layout = (apps = fullMinimised) => ({ version: 4, daily: "t:local.canvas", workspace: "t:local.canvas", postures: posture(apps) });

// The workspace threads every browser starts on, opened oldest first, so
// the shell lists start, markets, probe and broken: canvas-broken's; the
// probe's, canvas-full as its full tincture, minimised; and markets's,
// canvas-full as a window on the desk (in the hand every tincture is full
// over the whole canvas, so markets has none there). Any other thread is a
// step's, which archives it once done.
const BASE_THREADS = [
  { name: "broken", canvas: "t:local.canvas-broken", postures: posture() },
  { name: "probe", canvas: "t:local.canvas-probe", postures: posture(fullMinimised) },
  { name: "markets", canvas: "t:local.markets", postures: { desk: { tinctures: windowed }, hand: { tinctures: [] } } },
];

// Publish `document` as the person's layout.
async function publishLayout(document) {
  const answer = await ask({ op: "layout", document });
  if (!OK(answer)) throw new Error(`the layout was not published: ${JSON.stringify(answer)}`);
}

// Write thread `name`'s arrangement, its `postures`.
async function arrange(name, postures) {
  const answer = await ask({ op: "arrange", thread: threads.get(name), arrangement: { postures } });
  if (!OK(answer)) throw new Error(`thread ${name} was not arranged: ${JSON.stringify(answer)}`);
}

// A workspace thread `name` whose row names `canvas`, opened as Aqua opens
// one and named as Aqua names its canvas (fixture.exs `thread`), and its
// arrangement when `postures` is given. The shell hears it and lists it
// first after the daily thread.
async function makeThread(name, canvas, postures = null) {
  const made = await ask({ op: "thread", title: name, canvas });
  if (!made || typeof made.id !== "string" || made.canvas !== canvas) throw new Error(`thread ${name} was not opened naming ${canvas}: ${JSON.stringify(made)}`);
  threads.set(name, made.id);
  order = ["start", name, ...order.slice(1).filter((n) => n !== name)];
  if (postures) await arrange(name, postures);
  return made;
}

// The person stops thread `name`'s work (fixture.exs `stop`): a line of
// theirs left Aqua's turn there, which nothing runs, and the archive
// refuses a thread whose work goes on.
async function stopThread(name) {
  const answer = await ask({ op: "stop", thread: threads.get(name) });
  if (!OK(answer) || answer.ok.stopped.length !== 1) throw new Error(`thread ${name} was not stopped: ${JSON.stringify(answer)}`);
}

// The person archives thread `name` (`thread.archive`), and the shell on
// `page` lets it go: no frame it holds draws the thread.
async function archiveThread(page, name) {
  const subject = threads.get(name);
  const answer = await ask({ op: "archive", thread: subject });
  if (!OK(answer)) throw new Error(`thread ${name} was not archived: ${JSON.stringify(answer)}`);
  order = order.filter((n) => n !== name);
  threads.delete(name);
  let left = null;
  await lib.waitFor(async () => {
    const frames = (await heldFrames(page)).filter((f) => f.subject === subject).map((f) => f.id);
    left = { frames };
    return frames.length === 0 ? true : null;
  }, { timeoutMs: 15_000, what: `archived thread ${name} let go by the shell` }).catch(() => {
    throw new Error(`archived thread ${name} stayed in the shell: ${JSON.stringify(left)}`);
  });
}

// The layout and each starting thread's arrangement as a browser starts on
// them.
async function resetThreads() {
  await publishLayout(layout());
  for (const t of BASE_THREADS) await arrange(t.name, t.postures);
}

// ---- steps ---------------------------------------------------------------------

// two_canvases: the daily thread's shipped canvas and a workspace thread's
// written one, each shown live, the written one ending its validation on
// `ready`. switch: the chord and a swipe on the dock each move between the
// threads, the canvas left is frozen, and nothing wraps.
async function stepTwoCanvases(page, name, viewport) {
  const start = await showCanvas(page, "start");
  const startDrawn = await until(start.frame, shippedDrawing, (d) => d.title !== "" && d.headings.includes("Threads"), "the shipped canvas drawn");
  const startVersions = await versions("canvas");

  // A frame is "live" (shown) before its page calls ready(), so wait for the
  // shipped canvas's own ready before the mark, lest its late ready count
  // among the written canvas's.
  await lib.waitFor(async () => receiptsOf(await instrument(page), 0, start.id, "ready").length >= 1 || null, { timeoutMs: SAMPLE_MS, what: "the shipped canvas's ready" }).catch(() => null);
  const marks0 = (await instrument(page)).receipts.length;
  const markets = await showCanvas(page, "markets");
  const marketsDrawn = await until(markets.frame, rootText, (t) => t.includes("markets"), "the written canvas drawn");
  await lib.waitFor(async () => receiptsOf(await instrument(page), marks0, markets.id, "ready").length >= 1 || null, { timeoutMs: SAMPLE_MS, what: "markets live ready" }).catch(() => null);
  const marks = await instrument(page);
  const readies = receiptsOf(marks, marks0, null, "ready");
  // A validation frame and the live canvas frame are canvas-kind; the
  // window over the canvas (canvas-full) readies too, and is not counted.
  const validationReady = readies.filter((r) => r.frame !== markets.id && r.kind === "canvas");
  const marketsReady = readies.filter((r) => r.frame === markets.id);
  const marketsVersions = await versions("markets");
  const startLeft = await canvasFrame(page, start.id);

  note("two_canvases", name,
    start.subject === "daily" && markets.subject === threads.get("markets") &&
      startVersions.working === SHIPPED_CANVAS &&
      marketsVersions.working === "0.1.0" && validationReady.length === 1 && marketsReady.length === 1 &&
      startLeft && startLeft.state === "frozen",
    {
      shipped: { thread: "the daily thread", draws: start.subject, tincture: "t:local.canvas", working: startVersions.working, title: startDrawn.title, headings: startDrawn.headings.slice(0, 3) },
      written: { thread: "markets, a workspace thread", draws: markets.subject === threads.get("markets") ? "markets" : markets.subject, tincture: "t:local.markets", working: marketsVersions.working, validation_readies: validationReady.length, live_readies: marketsReady.length, moved_by: markets.moves },
      diag: { ready_frames: readies.map((r) => r.frame), shown_id: markets.id, start_id: start.id },
      start_after_move: startLeft && { state: startLeft.state, inert: startLeft.inert },
    });

  // switch: by a swipe on the dock, back to start (the frame it held,
  // resumed): on the desk markets carries a window, the active tincture,
  // which the chord would tile. A touch swipe in the hand, a pointer drag
  // on the desk.
  const pointer = viewport.posture === "hand" ? "touch" : "mouse";
  const shownBy = (want, what, frame = null) => showing(page, want, what, { frame }).then((s) => s, () => null);
  await swipe(page, pointer, "rightward");
  const backBySwipe = await shownBy("start", "the swipe to show start", start.id);
  const marketsLeft = await canvasFrame(page, markets.id);

  // At the daily thread, which has no active tincture and is first, the
  // chord leftward does nothing; rightward then shows markets, which a wrap
  // to the last thread would not.
  await chord(page, "previous");
  await chord(page, "next");
  const noWrap = await shownBy("markets", "the chord to show markets", markets.id);

  // By a swipe again: rightward is the thread before, leftward the next.
  await swipe(page, pointer, "rightward");
  const bySwipeBack = await shownBy("start", "the swipe to show start again", start.id);
  await swipe(page, pointer, "leftward");
  const bySwipeOn = await shownBy("markets", "the swipe to show markets", markets.id);
  const startFrozen = await canvasFrame(page, start.id);

  note("switch", name,
    !!backBySwipe && marketsLeft && marketsLeft.state === "frozen" && marketsLeft.inert &&
      !!noWrap && !!bySwipeBack && !!bySwipeOn &&
      startFrozen && startFrozen.state === "frozen",
    {
      by_chord: { keys: "Ctrl+Alt+ArrowRight from the daily thread", shows: "markets", moved_by: markets.moves },
      back_by_swipe: { pointer, shown: !!backBySwipe, frame_resumed: !!backBySwipe, left_frozen: marketsLeft && { state: marketsLeft.state, inert: marketsLeft.inert } },
      no_wrap: { at_first: "Ctrl+Alt+ArrowLeft then Ctrl+Alt+ArrowRight", shows: noWrap ? "markets" : await shownThread(page).then((t) => t && t.name).catch(() => null) },
      by_swipe: { pointer, rightward: !!bySwipeBack, leftward: !!bySwipeOn, frame_resumed: !!bySwipeOn },
      left_frozen_after_swipe: startFrozen && { state: startFrozen.state, inert: startFrozen.inert },
    });
}

// A horizontal swipe along the dock or the screen's edge (dockStretch), from
// end to end and at most 160 pixels, so a pointer stays on it: a touch swipe
// (`touch`, Chromium's own touch input) or a pointer drag (`mouse`).
async function swipe(page, pointer, direction) {
  const at = await dockStretch(page);
  if (!at) throw new Error("neither the dock nor the screen's edge could be measured");
  const { y } = at;
  const across = Math.min(160, at.right - at.x);
  const [from, to] = direction === "leftward" ? [at.right, at.right - across] : [at.x, at.x + across];
  await moving(page, "swipe", direction);
  if (pointer === "touch") {
    const cdp = await page.context().newCDPSession(page);
    await cdp.send("Input.dispatchTouchEvent", { type: "touchStart", touchPoints: [{ x: from, y }] });
    for (let i = 1; i <= 8; i++) {
      await cdp.send("Input.dispatchTouchEvent", { type: "touchMove", touchPoints: [{ x: from + ((to - from) * i) / 8, y }] });
    }
    await cdp.send("Input.dispatchTouchEvent", { type: "touchEnd", touchPoints: [] });
    await cdp.detach();
    return { pointer: "touch" };
  }
  await page.mouse.move(from, y);
  await page.mouse.down();
  await page.mouse.move(to, y, { steps: 8 });
  await page.mouse.up();
  return { pointer: "mouse" };
}

// written_canvas: a canvas written with canvas.write and named for a new
// workspace thread is validated (ending on ready), then activated, then
// opened live at its working version on that thread.
async function stepWrittenCanvas(page, name) {
  const canvas = "written";
  const written = await ask({ op: "write", canvas, kind: "written", desktop: {} });
  if (!OK(written)) throw new Error(`canvas.write refused the canvas: ${JSON.stringify(written)}`);
  const before = await versions(canvas);
  await showCanvas(page, "start");
  await makeThread(canvas, `t:local.${canvas}`);
  const from = (await instrument(page)).receipts.length;
  const shown = await showCanvas(page, canvas);
  const text = await until(shown.frame, rootText, (t) => t === `written ${written.ok.version}`, "the written canvas drawn at its version");
  await lib.waitFor(async () => receiptsOf(await instrument(page), from, shown.id, "ready").length >= 1 || null, { timeoutMs: SAMPLE_MS, what: "the written canvas's live ready" }).catch(() => null);
  const marks = await instrument(page);
  const readies = receiptsOf(marks, from, null, "ready");
  const validationReady = readies.filter((r) => r.frame !== shown.id && r.kind === "canvas");
  const liveReady = readies.filter((r) => r.frame === shown.id);
  const after = await versions(canvas);
  note("written_canvas", name,
    written.ok.version === "0.1.0" && before.working === null && validationReady.length === 1 &&
      liveReady.length === 1 && after.working === written.ok.version && after.failed === null && text === "written 0.1.0",
    {
      written: { version: written.ok.version, reference: written.ok.reference, working_before: before.working },
      thread: { draws: shown.subject === threads.get(canvas) ? "the written thread" : shown.subject, moved_by: shown.moves },
      validated: { validation_frame_readies: validationReady.length, validation_frame_is_another: validationReady.every((r) => r.frame !== shown.id) },
      activated: { working: after.working, kept: after.kept, failed: after.failed },
      live: { draws: text, live_readies: liveReady.length },
      diag: { ready_frames: readies.map((r) => r.frame), shown_id: shown.id },
    });
  await showCanvas(page, "start");
  await archiveThread(page, canvas);
}

// feed_chart: the feed `candles`' fixed result, drawn by the probe page as
// its own SVG candles.
async function stepFeedChart(page, name) {
  const state = await feedState("candles");
  const shown = await showCanvas(page, "probe");
  const s = await until(shown.frame, probeState, (st) => st.stream.settled && st.candles > 0 && st.revision === state.result_seq, "the probe's candles at the accepted revision");
  const drawn = await candleCount(shown.frame);
  note("feed_chart", name, drawn === 6 && s.candles === 6,
    {
      chart: { drawn_candles: drawn, state_candles: s.candles },
      drawn_revision: s.revision,
      accepted_seq: state.result_seq,
      executed: false,
      source: "a fixed result the fixture accepted through the gate's accept path; no run executed",
    });
  await showCanvas(page, "start");
}

// app_over_canvas: canvas-full opened full over the shipped canvas by the
// canvas's own open (openOver), its capsule's menu opened, left by
// Minimise, the app restored from the dock and the menu opened and shut
// again with More saying each time whether it is open (capsuleMenu),
// frozen with it on a switch, shown
// again on the way back, and closed. Asked again at once after the close's
// press in the shell, the open opens the app on that first ask (full in
// the hand, a window on the desk), one `open` forwarded; its Close is
// pressed and held while a
// thread arrives and the shell draws the app's frame again, and released
// after: the press closes the app with one push of its Close's event
// (heldClose).
// The close press of app_over_canvas as the page has it: the capsule's
// buttons, whether the one shown is enabled and is the element at its centre
// (where a click lands), and the shell's socket. From then on the socket's
// logger keeps each close_active_tincture event it pushes, and its reply's
// status and whether the reply names the full frame.
async function closePress(page, frameId) {
  return page.evaluate((frameId) => {
    const pushed = new Set();
    window.__closeSeen = [];
    const before = window.liveSocket.socket.logger;
    // Read as the switch record's logger reads (moving): nothing it throws
    // reaches the socket, and the logger the socket had is called as the
    // socket called this one.
    window.liveSocket.socket.logger = function (kind, msg, data) {
      try {
        const ref = typeof msg === "string" ? (msg.match(/\((?:[^,]*, )?(\d+)\)\s*$/) || [])[1] : undefined;
        if (kind === "push" && data && data.event === "close_active_tincture") {
          pushed.add(ref);
          window.__closeSeen.push({ pushed: ref });
        } else if (kind === "receive" && pushed.has(ref)) {
          window.__closeSeen.push({ reply: ref, status: data && data.status, names_frame: JSON.stringify(data || {}).includes(frameId) });
        }
      } catch {}
      if (before) before.apply(this, arguments);
    };
    const buttons = Array.from(document.querySelectorAll('button[phx-click="close_active_tincture"]'));
    const button = buttons.find((b) => b.getClientRects().length > 0);
    const facts = { buttons: buttons.length, connected: window.liveSocket.isConnected() };
    if (!button) return facts;
    const r = button.getBoundingClientRect();
    const at = document.elementFromPoint(r.x + r.width / 2, r.y + r.height / 2);
    const what = (el) => el && `${el.tagName.toLowerCase()}${el.id ? `#${el.id}` : ""}${el.getAttribute("aria-label") ? `[${el.getAttribute("aria-label")}]` : ""}`;
    return { ...facts, disabled: button.disabled, inert: button.closest("[inert]") !== null, at_centre: at === button || button.contains(at) ? "the button" : what(at) };
  }, frameId);
}

// The full app `frameId`'s menu, as More says it is (`aria-expanded`) and
// as it is drawn, at each of: More pressed; Minimise chosen from the menu
// and the app restored from its dock chip, which draws its capsule again;
// More pressed again; and More pressed once more, which shuts it.
async function capsuleMenu(page, frameId) {
  const wrapper = `[data-canvas-frame="${frameId}"]`;
  const more = `${wrapper} [data-canvas-action="more"]`;
  const read = () => page.$eval(wrapper, (w) => {
    const menu = w.querySelector('[role="menu"]');
    return { expanded: w.querySelector('[data-canvas-action="more"]').getAttribute("aria-expanded"), shown: !!menu && menu.getClientRects().length > 0 };
  });
  const settled = (what, test) => lib.waitFor(async () => { const now = await read(); return test(now) ? now : null; }, { timeoutMs: 5_000, stepMs: 50, what })
    .catch(read);
  const attr = (name) => page.$eval(wrapper, (w, name) => w.getAttribute(name), name).catch(() => null);
  await page.click(more);
  const opened = await settled("the capsule's menu shown", (m) => m.shown);
  await page.click(`${wrapper} [data-canvas-menu="minimise"]`);
  await lib.waitFor(async () => ((await attr("data-canvas-minimised")) === "true" ? true : null), { timeoutMs: 15_000, what: "canvas-full minimised from its menu" });
  await page.click('#canvas-dock-apps [data-canvas-dock-app="t:local.canvas-full"]');
  await lib.waitFor(async () => ((await attr("data-canvas-minimised")) === "false" && (await attr("data-canvas-shown")) === "true" ? true : null),
    { timeoutMs: 15_000, what: "canvas-full restored from the dock" });
  const restored = await read();
  await page.click(more);
  const again = await settled("the capsule's menu shown again", (m) => m.shown);
  await page.click(more);
  const shut = await settled("the capsule's menu shut by More", (m) => !m.shown);
  return { opened, restored, again, shut };
}

// The Close of the app in frame `frameId` (a full app's capsule's, or a
// window's or tile's title bar's) pressed and held while a thread named
// `arrived` is opened for the person, and released once the shell has drawn
// the app's frame again: the app's place, the event its Close pushes,
// whether that redraw came after the press (the stream wrote the frame's
// wrapper), whether the pressed button was still in the page at the
// release, how many of that event the shell's socket pushed, and whether
// the app closed. The thread is archived after.
async function heldClose(page, frameId) {
  const at = await page.evaluate((frameId) => {
    const wrapper = document.getElementById(frameId).closest("[data-canvas-frame]");
    const place = wrapper.dataset.canvasPlace;
    const full = place === "full";
    const bar = full ? '[role="toolbar"][aria-label="Tincture controls"]' : ".canvas-titlebar";
    const close = full ? 'button[phx-click="close_active_tincture"]' : 'button[data-canvas-action="close"]';
    const event = full ? "close_active_tincture" : "frame_close";
    const button = wrapper.querySelector(`${bar} ${close}`);
    if (!button) return null;
    window.__held = { redrawn: false, pushed: 0, button };
    new MutationObserver(() => { window.__held.redrawn = true; }).observe(wrapper, { attributes: true, attributeFilter: ["data-phx-stream"] });
    const before = window.liveSocket.socket.logger;
    window.liveSocket.socket.logger = function (kind, msg, data) {
      if (kind === "push" && data && data.event === event) window.__held.pushed += 1;
      if (before) before.apply(this, arguments);
    };
    const r = button.getBoundingClientRect();
    return { place, event, x: r.x + r.width / 2, y: r.y + r.height / 2 };
  }, frameId);
  if (!at) throw new Error("the app's Close could not be measured for the held press");
  await page.mouse.move(at.x, at.y);
  await page.mouse.down();
  // Only a redraw after the press counts.
  await page.evaluate(() => { window.__held.redrawn = false; });
  let redrawn = false;
  let connected = null;
  try {
    await makeThread("arrived", "t:local.markets");
    redrawn = await lib.waitFor(() => page.evaluate(() => window.__held.redrawn || null), { timeoutMs: 15_000, what: "the app's frame drawn again" })
      .then(() => true, () => false);
  } finally {
    connected = await page.evaluate(() => window.__held.button.isConnected).catch(() => null);
    await page.mouse.up();
  }
  const closed = await lib.waitFor(async () => ((await page.$(`iframe[data-frame-id="${frameId}"]`)) ? null : true), { timeoutMs: 15_000, what: "canvas-full closed by the held press" })
    .then(() => true, () => false);
  const pushed = await page.evaluate(() => window.__held.pushed);
  await archiveThread(page, "arrived");
  return { place: at.place, event: at.event, redrawn, button_connected_at_release: connected, pushed, closed };
}

async function stepAppOverCanvas(page, name) {
  const start = await showCanvas(page, "start");
  await until(start.frame, shippedDrawing, (d) => d.title !== "", "the shipped canvas drawn");
  const from = (await instrument(page)).receipts.length;
  await openOver(page, start, "canvas-full");
  const full = await lib.waitFor(async () => {
    const el = await page.$('[data-canvas-place="full"][data-canvas-shown="true"] iframe');
    if (!el) return null;
    const f = await el.contentFrame();
    const drawnFull = f ? await f.evaluate(() => document.body && document.body.dataset.drawn === "yes").catch(() => false) : false;
    return drawnFull ? { id: await el.getAttribute("data-frame-id"), state: await el.getAttribute("data-frame-state") } : null;
  }, { timeoutMs: 20_000, what: "canvas-full opened full" });
  const opened = receiptsOf(await instrument(page), from, start.id, "open").filter((r) => r.dropped === false).length;
  const startUnder = await canvasFrame(page, start.id);
  // The full tincture fills the desktop's area, which begins at the
  // screen's top on the desk and under the canvas's head in the hand, its
  // capsule inside it.
  const place = '[data-canvas-place="full"][data-canvas-shown="true"]';
  const area = await boxesOn(page, {
    area: ".canvas-shell", frames: "#canvas-frames", dock: "#canvas-dock", full: place,
    capsule: `${place} [role="toolbar"][aria-label="Tincture controls"]`,
  });
  const b = (area && area.boxes) || {};
  const fills = !!(b.area && b.frames && b.dock && b.full) &&
    near(b.area.y, inHand(page) ? HAND_HEAD : 0, 1) && near(b.full.y, b.area.y, 1) && near(b.full.y + b.full.height, b.area.y + b.area.height, 1) &&
    near(b.full.x, b.frames.x, 1) && near(b.full.width, b.frames.width, 1) && within(b.capsule, b.full);

  // Its menu, opened, left by a choice and drawn again: More says what the
  // menu shows.
  const menu = await capsuleMenu(page, full.id);
  const menuHeld = menu.opened.expanded === "true" && menu.opened.shown &&
    menu.restored.expanded === "false" && !menu.restored.shown &&
    menu.again.expanded === "true" && menu.again.shown &&
    menu.shut.expanded === "false" && !menu.shut.shown;

  // Moved to markets, the next thread, while the full frame covers the
  // daily thread and no canvas frame is shown: the full app is the active
  // one, so the move is a swipe along the screen's edge, over it.
  const movedBy = await move(page, "next");
  await showing(page, "markets", "markets shown, moved to from under the full app");
  const fullFrozen = await lib.waitFor(async () => {
    const f = await canvasFrame(page, full.id);
    return f && f.state === "frozen" && f.inert && f.shown === false ? f : null;
  }, { timeoutMs: 15_000, what: "canvas-full frozen" });
  const startFrozen = await canvasFrame(page, start.id);

  // Back to start: its full tincture is shown again, live, over it.
  await moveToward(page, "start");
  const fullAgain = await lib.waitFor(async () => {
    const f = await canvasFrame(page, full.id);
    return f && f.state === "live" && f.shown === true ? f : null;
  }, { timeoutMs: 15_000, what: "canvas-full shown again" });
  // A close that does not land says which of three it was: the press as
  // the page had it, what the shell's socket sent and answered for it, and
  // whether a second press closes the app.
  const close = page.locator('button[phx-click="close_active_tincture"]:visible');
  const press = await closePress(page, full.id);
  await close.click();
  const gone = async () => ((await page.$(`iframe[data-frame-id="${full.id}"]`)) ? null : true);
  await lib.waitFor(gone, { timeoutMs: 15_000, what: "canvas-full closed" }).catch(async (error) => {
    const sent = await page.evaluate(() => window.__closeSeen.splice(0)).catch(() => null);
    const atTimeout = await diagnose(page).catch(() => null);
    await close.click({ timeout: 5_000 }).catch(() => null);
    const second = await lib.waitFor(gone, { timeoutMs: 5_000, what: "a second press" }).then(() => "closed", () => "stayed");
    const secondSent = await page.evaluate(() => window.__closeSeen.splice(0)).catch(() => null);
    error.facts = { press, sent, shell_at_timeout: atTimeout, second_press: second, second_sent: secondSent };
    throw error;
  });
  const startBack = await showCanvas(page, "start");

  // Asked again at once after the close's press, the canvas's open opens
  // the app on that first ask. Its Close is pressed and held while a thread
  // arrives that the person did not open, so the shell draws the app's
  // frame again under the pointer: released after that redraw, the press
  // still closes the app.
  const againFrom = (await instrument(page)).receipts.length;
  const before = new Set((await heldFrames(page)).map((f) => f.id));
  await openOver(page, startBack, "canvas-full");
  const heldApp = await lib.waitFor(async () => {
    const opened = await page.$$eval('[data-canvas-shown="true"]:not([data-canvas-place="canvas"]) iframe[data-frame-id]', (els) => els.map((e) => e.dataset.frameId));
    return opened.find((id) => !before.has(id)) || null;
  }, { timeoutMs: 20_000, what: "canvas-full opened again at once after its close" });
  const reopened = receiptsOf(await instrument(page), againFrom, startBack.id, "open").filter((r) => r.dropped === false).length;
  const held = await heldClose(page, heldApp);
  if (!held.closed) {
    const error = new Error("a Close press held across the shell's redraw did not close canvas-full");
    error.facts = { held };
    throw error;
  }

  note("app_over_canvas", name,
    opened === 1 && full.state === "live" && startUnder && startUnder.state === "frozen" && fills && menuHeld &&
      fullFrozen.state === "frozen" && fullFrozen.inert && startFrozen && startFrozen.state === "frozen" &&
      fullAgain.state === "live" && startBack.id === start.id && startBack.state === "live" &&
      reopened === 1 && held.redrawn && held.pushed === 1 && held.closed,
    {
      opened: { by: "the shipped canvas's open, after a press in its frame", open_verbs: opened, full_frame: full.state, canvas_under: startUnder && startUnder.state },
      full_area: { fills_from_top_to_foot: fills, boxes: b },
      menu,
      on_move: { moved_by: movedBy, full_frame: { state: fullFrozen.state, inert: fullFrozen.inert, shown: fullFrozen.shown }, canvas: startFrozen && startFrozen.state },
      switched_back: { full_frame: fullAgain.state },
      closed: { canvas_shown_again: startBack.state, same_frame: startBack.id === start.id },
      opened_again: { by: "the canvas's open at once after the close", open_verbs: reopened, place: held.place },
      held_close: held,
    });
}

// dock: with a tincture open full, the dock hidden by itself with no
// setting; at the foot of the desktop's area, the screen's, it shows, by the pointer on the desk
// and by a swipe up in the hand, which moves to no thread, and it hides
// again, the control under where it stood pressed; with the tincture
// minimised it stands, hides as Settings' Preferences page has it and stands
// again; with the tincture restored from it, it hides. With the tincture
// closed there is no dock.
async function stepDock(page, name, viewport) {
  const hand = viewport.posture === "hand";
  // A thread of the step's own, with nothing open.
  await showCanvas(page, "start");
  await makeThread("dock", "t:local.canvas");
  const start = await showCanvas(page, "dock");
  await until(start.frame, shippedDrawing, (d) => d.title !== "", "the shipped canvas drawn");
  const none = (await page.$("#canvas-dock")) === null;
  await openOver(page, start, "canvas-full");
  const opened = '[data-canvas-shown="true"]:not([data-canvas-place="canvas"]) iframe[data-frame-id]';
  await page.waitForSelector(opened, { timeout: 20_000 });
  const chrome = '[data-canvas-shown="true"] [data-canvas-action="full"]';
  if (await page.$(chrome)) await page.click(chrome);
  const full = '[data-canvas-place="full"][data-canvas-shown="true"] iframe';
  const frame = await (await page.waitForSelector(full, { timeout: 20_000 })).contentFrame();
  await frame.evaluate(() => { window.__foot = 0; addEventListener("pointerdown", () => { window.__foot += 1; }, true); });

  // The foot the dock stands at and hides below is the desktop's area's.
  const read = async () => {
    const { boxes } = await boxesOn(page, { dock: "#canvas-dock", area: ".canvas-shell" });
    const foot = boxes.area.y + boxes.area.height;
    return { dock: boxes.dock, foot, middle: boxes.area.x + boxes.area.width / 2, shown: !!boxes.dock && near(boxes.dock.y + boxes.dock.height, foot - 8, 0.5), out: !!boxes.dock && boxes.dock.y >= foot };
  };
  const settled = (want, when) => lib.waitFor(async () => { const r = await read(); return (want ? r.shown : r.out) ? r : null; }, { timeoutMs: 10_000, stepMs: 50, what: `the dock ${want ? "shown" : "hidden"} ${when}` });
  const away = async () => {
    const strip = await boxOn(page, "#aqua-strip");
    await page.mouse.move(strip.x + strip.width / 2, strip.y + 4, { steps: 4 });
  };
  const prefer = async (hide) => {
    await handAt(page, "strip");
    await page.click("#open-settings");
    await page.click("#settings-icon-preferences");
    await page.click(`[phx-click="set_dock"][phx-value-hide="${hide}"]`);
    await page.waitForSelector(`[phx-value-hide="${hide}"][aria-pressed="true"]`);
    await page.click("#settings-close");
    await page.waitForSelector("#settings-overlay", { state: "detached", timeout: 15_000 });
    await handAt(page, "canvas");
  };
  await page.waitForSelector("#canvas-dock");
  const hidden = await settled(false, "under the full tincture");

  const before = page.url();
  if (hand) {
    const cdp = await page.context().newCDPSession(page);
    const touch = (type, y) => cdp.send("Input.dispatchTouchEvent", { type, touchPoints: y === null ? [] : [{ x: hidden.middle, y }] });
    await touch("touchStart", hidden.foot - 4);
    for (let i = 1; i <= 8; i++) await touch("touchMove", hidden.foot - 4 - i * 10);
    await touch("touchEnd", null);
    await cdp.detach();
  } else {
    await page.mouse.move(hidden.middle, hidden.foot - 1, { steps: 4 });
  }
  const raised = await settled(true, "at the area's foot");
  const foot = { x: raised.dock.x + raised.dock.width / 2, y: raised.dock.y + raised.dock.height / 2 };
  if (!hand) await away();
  const again = await settled(false, "once more under the full tincture");
  const stayed = page.url() === before;
  await page.mouse.click(foot.x, foot.y);
  const reached = await frame.evaluate(() => window.__foot);

  const app = '[data-canvas-place="full"][data-canvas-shown="true"]';
  await page.click(`${app} [data-canvas-action="more"]`);
  await page.click(`${app} [data-canvas-menu="minimise"]`);
  const minimised = await settled(true, "with the tincture minimised");
  await prefer(true);
  const chosen = await settled(false, "as the person chose");
  await prefer(false);
  const back = await settled(true, "as the person chose");
  await page.click('#canvas-dock-apps [data-canvas-dock-app="t:local.canvas-full"]');
  await page.waitForSelector(app);
  if (!hand) await away();
  const restored = await settled(false, "under the tincture restored");
  await page.click('button[phx-click="close_active_tincture"]:visible');
  await page.waitForSelector("#canvas-dock", { state: "detached", timeout: 15_000 });
  await showCanvas(page, "start");
  await archiveThread(page, "dock");

  note("dock", name, none && reached === 1 && stayed,
    { viewport: `${viewport.width}x${viewport.height}`, none_open: none, hidden_under_full: hidden, raised: { by: hand ? "a swipe up" : "the pointer at the edge", ...raised }, hidden_again: again, stayed_on_thread: stayed, pressed_at_foot: { at: foot, reached }, shown_minimised: minimised, hidden_by_choice: chosen, shown_by_choice: back, hidden_restored: restored });
}

// aqua_afloat: with Aqua's panel closed, a line the person says from
// elsewhere (fixture.exs `say`) in the thread on screen, the thread the
// panel's next open shows, floats over the shown
// canvas as text in a layer that takes no press: the browser's hit test at
// the line finds the canvas's frame, a press there reaches the canvas's
// page, the panel stays closed, and the line is gone 8 seconds after it
// came; the lines stand beside the strip at its foot on the desk, and under
// the canvas's head in the hand. The line
// leaves Aqua's turn on the thread, which the person stops before the
// archive. The
// canvas is `written`'s, working since `written_canvas`, whose page acts
// on no press; `measure` is the measurement's, which needs its first
// version unopened. Then the same for a chat on screen (`chatAfloat`).
const FLOAT_MS = 8000;

// The floating layer beside the strip on the desk, under the canvas's head
// in the hand.
const clearOfFrame = (line, viewport) =>
  viewport.posture === "hand" ? line.head > 0 && line.top >= line.head : near(line.left, line.strip, 1);

async function stepAquaAfloat(page, name, viewport) {
  await makeThread("afloat", "t:local.written");
  const shown = await showCanvas(page, "afloat");
  await until(shown.frame, rootText, (t) => t.startsWith("written"), "the written canvas drawn");
  await shown.frame.evaluate(() => {
    window.__presses = [];
    for (const type of ["pointerdown", "pointerup"]) {
      document.addEventListener(type, (e) => window.__presses.push({ type, x: Math.round(e.clientX), y: Math.round(e.clientY) }), true);
    }
  });
  const aquaBefore = await aquaState(page);

  const said = `A floating line ${randomBytes(4).toString("hex")}`;
  const answer = await ask({ op: "say", thread: threads.get("afloat"), text: said });
  if (!OK(answer)) throw new Error(`the line was not said: ${JSON.stringify(answer)}`);
  const saidAt = Date.now();
  const line = await lib.waitFor(() => page.evaluate((text) => {
    const layer = document.getElementById("aqua-panel-afloat");
    const el = layer && [...layer.querySelectorAll("[data-afloat-line]")].find((l) => l.textContent.includes(text));
    const words = el && [...el.querySelectorAll("span")].find((s) => s.textContent.includes(text));
    if (!words) return null;
    const r = words.getBoundingClientRect();
    const at = layer.getBoundingClientRect();
    const edge = (id) => document.getElementById(id).getBoundingClientRect();
    return {
      inert: layer.inert === true, x: Math.round(r.x + r.width / 2), y: Math.round(r.y + r.height / 2),
      left: Math.round(at.left), top: Math.round(at.top), strip: Math.round(edge("aqua-strip").right), head: Math.round(document.querySelector("#aqua-panel-sheet > .aqua-panel-head")?.getBoundingClientRect().bottom ?? 0),
    };
  }, said), { timeoutMs: 15_000, stepMs: 50, what: "the said line floating" });

  // Where a press at the line's words lands, as the browser decides it.
  const hit = await page.evaluate(({ x, y }) => {
    const el = document.elementFromPoint(x, y);
    return {
      in_layer: !!(el && el.closest("#aqua-panel-afloat")),
      tag: el ? el.tagName.toLowerCase() : null,
      frame: el && el.tagName === "IFRAME" ? el.getAttribute("data-frame-id") : null,
    };
  }, line);
  const box = await shown.el.boundingBox();
  if (viewport.posture === "hand") await page.touchscreen.tap(line.x, line.y);
  else await page.mouse.click(line.x, line.y);
  const at = { x: Math.round(line.x - box.x), y: Math.round(line.y - box.y) };
  const presses = await lib.waitFor(async () => {
    const seen = await shown.frame.evaluate(() => window.__presses.slice()).catch(() => []);
    return seen.some((p) => p.type === "pointerup") ? seen : null;
  }, { timeoutMs: 5_000, stepMs: 50, what: "the press reaching the canvas" }).catch(() => []);
  const reached = presses.some((p) => p.type === "pointerdown" && near(p.x, at.x, 2) && near(p.y, at.y, 2));
  const aquaAfter = await aquaState(page);

  const goneAt = await lib.waitFor(() => page.evaluate((text) => {
    const layer = document.getElementById("aqua-panel-afloat");
    return layer && ![...layer.querySelectorAll("[data-afloat-line]")].some((l) => l.textContent.includes(text)) ? Date.now() : null;
  }, said), { timeoutMs: FLOAT_MS + 10_000, stepMs: 100, what: "the line gone" }).then(() => Date.now(), () => null);
  const goneAfter = goneAt && goneAt - saidAt;

  const clear = clearOfFrame(line, viewport);
  const held = line.inert && clear && !hit.in_layer && hit.frame === shown.id && reached &&
    JSON.stringify(aquaAfter) === JSON.stringify(aquaBefore) && aquaAfter.open === false &&
    goneAfter !== null && goneAfter >= FLOAT_MS;
  await showCanvas(page, "start");
  await stopThread("afloat");
  await archiveThread(page, "afloat");
  const chat = await chatAfloat(page, viewport);
  note("aqua_afloat", name, held && chat.held,
    {
      floating: { layer_inert: line.inert, at: { x: line.x, y: line.y }, left: line.left, top: line.top, strip: line.strip, head: line.head, clear_of_frame: clear },
      hit_test: hit,
      press: { by: viewport.posture === "hand" ? "a tap" : "a click", reached_canvas: reached, at_in_canvas: at, heard: presses },
      aqua: { before: aquaBefore, after: aquaAfter },
      gone_after_ms: goneAfter,
      chat: chat.detail,
    });
}

// aqua_docked: on the desk Aqua's panel, opened by Ctrl+J, stands beside
// the strip at the screen's left, from the screen's top to its foot, 360
// pixels wide: the desktop's area, its dock with it, begins at the panel's
// right edge and reaches the window's right edge, Aqua's tab and the
// strip's Settings link stay where the browser's hit test finds them, and
// Settings opened from the strip covers the panel and all else with its
// close found; not pinned, the panel lies over the canvas, which begins at
// the strip again, as it does once the panel is closed. The strip's rows
// and New's card are `stripOfThreads`'s and `cardHoldsKeys`'s. In the hand
// the strip, a thread's messages and its canvas are each the whole screen
// and one at a time (`handOneAtATime`).
const PANEL_WIDTH = 360;

async function stepAquaDocked(page, name, viewport) {
  if (viewport.posture === "hand") {
    const hand = await handOneAtATime(page);
    const tagged = await taggedThreads(page);
    return note("aqua_docked", name, hand.held && tagged.held, { viewport: `${viewport.width}x${viewport.height}`, ...hand.detail, tagged: tagged.detail });
  }
  const edges = () => page.evaluate(() => {
    const box = (el) => {
      if (!el) return null;
      const r = el.getBoundingClientRect();
      return { left: Math.round(r.left), top: Math.round(r.top), right: Math.round(r.right), bottom: Math.round(r.bottom) };
    };
    const byId = (id) => box(document.getElementById(id));
    return {
      width: window.innerWidth, height: window.innerHeight,
      area: box(document.querySelector(".canvas-shell")), strip: byId("aqua-strip"),
      panel: byId("aqua-panel-sheet"), page: byId("settings-overlay"),
    };
  });
  const found = (selector) => foundAt(page, selector);
  const painted = () => page.evaluate(() => new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(done))));

  await showCanvas(page, "start");
  await closePanel(page);
  await painted();
  const closed = await edges();

  await openPanel(page);
  await painted();
  const open = await edges();
  const reach = { settings: await found("#open-settings"), button: await found("#aqua-panel-button") };

  // Settings, from the strip, only when its link is there to press.
  let settings = null;
  if (reach.settings) {
    await page.click("#open-settings");
    await page.waitForSelector("#settings-overlay", { timeout: 15_000 });
    await painted();
    settings = { page: (await edges()).page, close: await found("#settings-close") };
    await page.click("#settings-close");
    await page.waitForSelector("#settings-overlay", { state: "detached", timeout: 15_000 });
  }

  await page.click("#aqua-panel-pin");
  await page.waitForSelector("#aqua-panel-root:not([data-pinned])", { state: "attached" });
  await painted();
  const over = await edges();
  await page.click("#aqua-panel-pin");
  await page.waitForSelector("#aqua-panel-root[data-pinned]", { state: "attached" });

  // In the open panel, no control is cut off or out of reach.
  const beside = await besideDocked(page);

  await closePanel(page);
  await painted();
  const after = await edges();

  const p = open.panel;
  const whole = (a) => a.right === open.width && a.top === 0;
  const begins = (e) => whole(e.area) && e.area.left === e.strip.right;
  const docked = p !== null && p.left === closed.strip.right && p.right === p.left + PANEL_WIDTH && p.top === 0 && p.bottom === open.height &&
    open.area.left === p.right && whole(open.area) && open.area.bottom === open.height && reach.settings && reach.button &&
    settings !== null && settings.page !== null && settings.page.left === 0 && settings.page.top === 0 &&
    settings.page.right === open.width && settings.page.bottom === open.height && settings.close && beside.held;
  const strip = await stripOfThreads(page);
  const tagged = await taggedThreads(page);
  const card = await cardHoldsKeys(page);
  const held = begins(closed) && docked && begins(over) && JSON.stringify(over.panel) === JSON.stringify(p) && begins(after) && strip.held && tagged.held && card.held;
  note("aqua_docked", name, held, {
    viewport: `${viewport.width}x${viewport.height}`,
    closed: { strip: closed.strip, area: closed.area },
    open: { panel: p, area: open.area, reached: reach },
    settings,
    not_pinned: { panel: over.panel, area: over.area },
    beside: beside && beside.detail,
    strip: strip.detail,
    tagged: tagged.detail,
    card: card.detail,
    closed_again: { area: after.area },
  });
}

// Whether the browser's hit test at the middle of `selector` finds it.
const foundAt = (page, selector) => page.evaluate((sel) => {
  const el = document.querySelector(sel);
  if (!el) return false;
  const r = el.getBoundingClientRect();
  const at = document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2);
  return !!(at && at.closest(sel));
}, selector);

// In the hand the shell opens at the strip, across the whole screen, with
// its tabs, its rows, New and its foot in reach and nothing of the canvas.
// A row's press shows the thread's messages, the whole screen too; the
// switch in their head shows its canvas under that same head, and back;
// the way back in either head is to the strip, and so is the browser's Back
// from either and Escape on the canvas. Tab goes round the strip and comes
// to nothing of the canvas under it. Settings opened from the
// strip and closed leaves it there. Reloaded at its own address, a workspace
// thread opens on its messages. Chats' tab lists the chats, where New opens
// its card over the whole screen, and Escape puts it away.
async function handOneAtATime(page) {
  const read = () => page.evaluate(() => {
    const drawn = (sel) => [...document.querySelectorAll(sel)].some((e) => e.getClientRects().length > 0);
    const box = (sel) => {
      const el = document.querySelector(sel);
      const r = el && el.getClientRects().length > 0 && el.getBoundingClientRect();
      return r ? [r.left, r.top, r.right, r.bottom].map(Math.round).join(" ") : null;
    };
    return {
      whole: `0 0 ${window.innerWidth} ${window.innerHeight}`,
      strip: box("#aqua-strip"), messages: box('#aqua-panel-sheet[data-side="messages"]'), head: box('#aqua-panel-sheet[data-side="canvas"] > .aqua-panel-head'),
      area: box(".canvas-shell"), card: box("#aqua-strip-people"), row: drawn("#aqua-strip-threads button"),
    };
  });
  const alone = (s, part) => ["strip", "messages"].every((p) => s[p] === (p === part ? s.whole : null));
  const under = (s) => s.area === s.whole.replace("0 0", `0 ${HAND_HEAD}`);
  const seen = {};

  await page.goto(SHELL_URL);
  await page.waitForSelector("#aqua-strip-doors", { timeout: 30_000 });
  await lib.waitFor(async () => ((await handShows(page)) === "strip" ? true : null), { timeoutMs: 15_000, what: "the hand at its strip" });
  seen.first = await read();
  seen.reached = {};
  for (const sel of ["#aqua-panel-button", "#aqua-strip-chats", "#aqua-strip-thread-daily button", "#aqua-strip-start", "#shell-door-button", "#open-settings"]) {
    seen.reached[sel] = await foundAt(page, sel);
  }
  await page.click("#open-settings");
  await page.waitForSelector("#settings-overlay", { timeout: 15_000 });
  await page.click("#settings-close");
  await page.waitForSelector("#settings-overlay", { state: "detached", timeout: 15_000 });
  seen.after_settings = await handShows(page);

  // Past the strip's last control Tab leaves the page, and comes to nothing
  // of the canvas under it on the way round.
  await page.focus("#open-settings");
  seen.tabbed = [];
  for (let i = 0; i < 8; i++) {
    await page.keyboard.press("Tab");
    seen.tabbed.push(await page.evaluate(() => {
      const at = document.activeElement;
      return at === document.body ? "the page" : at.closest("#aqua-strip") ? "the strip" : at.id || at.tagName;
    }));
  }

  const shows = (at, by) => lib.waitFor(async () => ((await handShows(page)) === at ? true : null), { timeoutMs: 10_000, stepMs: 50, what: `the ${at} by ${by}` }).then(() => true, () => false);
  const pressMarkets = async () => {
    await page.click(`#aqua-strip-thread-${threads.get("markets")} button`);
    await shows("messages", "the row of markets");
  };
  await pressMarkets();
  await showing(page, "markets", "markets shown by its row");
  seen.messages = { at: await handShows(page), ...(await read()) };
  // The browser's Back, from the messages and from the canvas, and Escape
  // on the canvas, are to the strip.
  await page.goBack();
  seen.back_from_messages = await shows("strip", "Back from messages");
  await pressMarkets();
  await handAt(page, "canvas");
  await page.goBack();
  seen.back_from_canvas = await shows("strip", "Back from a canvas");
  await pressMarkets();
  await handAt(page, "canvas");
  await page.keyboard.press("Escape");
  seen.escape_from_canvas = await shows("strip", "Escape on a canvas");
  await pressMarkets();
  await handAt(page, "canvas");
  await showing(page, "markets", "markets shown on its canvas");
  seen.canvas = await read();
  seen.canvas_hit = await page.evaluate(() => document.elementFromPoint(window.innerWidth / 2, window.innerHeight / 2)?.tagName);
  await page.reload();
  await page.waitForSelector("#aqua-strip-doors", { state: "attached", timeout: 30_000 });
  seen.reloaded = await lib.waitFor(async () => ((await handShows(page)) === "messages" ? "messages" : null), { timeoutMs: 15_000, what: "the reloaded thread's messages" }).catch(() => handShows(page));
  seen.reloaded_thread = await showing(page, "markets", "markets after the reload").then((s) => s.name, () => null);

  await handAt(page, "strip");
  await chooseTab(page, chatsTab);
  await page.click('#aqua-strip-start[aria-label="New chat"]');
  await page.waitForSelector("#aqua-strip-people");
  seen.card = await read();
  await page.keyboard.press("Escape");
  seen.card_away = await page.waitForSelector("#aqua-strip-people", { state: "detached", timeout: 5_000 }).then(() => true, () => false);
  await chooseTab(page, aquaTab);
  await openShell(page);
  await showCanvas(page, "start");

  const held = alone(seen.first, "strip") && seen.first.head === null && seen.first.row && Object.values(seen.reached).every(Boolean) &&
    seen.after_settings === "strip" && seen.tabbed.every((at) => at === "the page" || at === "the strip") &&
    seen.back_from_messages && seen.back_from_canvas && seen.escape_from_canvas &&
    seen.messages.at === "messages" && alone(seen.messages, "messages") && seen.messages.head === null &&
    alone(seen.canvas, null) && seen.canvas.head === seen.canvas.whole.replace(/\d+$/, String(HAND_HEAD)) && under(seen.canvas) && seen.canvas_hit === "IFRAME" &&
    seen.reloaded === "messages" && seen.reloaded_thread === "markets" &&
    seen.card.card === seen.card.whole && seen.card_away;
  return { held, detail: seen };
}

// thread_menu: the menu a thread's head opens, as a browser works it, in the
// hand over the canvas and over the messages, on the desk over the messages.
// With it open a press beside it, on a control of the canvas put under the
// place pressed, closes it and is heard by nothing there, its focus back on
// the dots; the next press is that control's. So with a key, the desktop's
// chord from inside it moving no thread, and a press on the panel's or the
// strip's own control. A job's steps have the same menu. A model chosen there
// by the keyboard is the one the next line sent asks for, and none another
// thread's does. And in the hand two chats of one title are told apart by the
// same head, as tall, over the messages and over the canvas, which begins
// under it and over which what an act of the chat's menu answers is seen.
const MENU = "#aqua-panel-pane-menu";
async function stepThreadMenu(page, name, viewport) {
  const hand = viewport.posture === "hand";
  const seen = {};
  await makeThread("menued", "t:local.canvas");
  await makeThread("beside", "t:local.canvas");
  const models = await ask({ op: "models", models: JSON.stringify(["proof-model-1", "proof-model-2"]) });
  if (!OK(models)) throw new Error(`the models were not kept: ${JSON.stringify(models)}`);

  // Its messages, by its row, and for the canvas side the switch.
  const at = async (thread, side = "messages") => {
    await handAt(page, "strip");
    await chooseTab(page, aquaTab);
    await page.click(`#aqua-strip-thread-${threads.get(thread)} button`);
    await page.waitForSelector("#aqua-panel-pane-textarea");
    await page.waitForSelector(`${MENU} [phx-value-thread="${threads.get(thread)}"]`, { state: "attached" });
    if (side === "canvas") await handAt(page, "canvas");
  };
  const open = async () => {
    await page.click("#aqua-panel-more");
    await page.waitForSelector(MENU);
    // The browser sends a press over a frame by what it last painted.
    await page.evaluate(() => new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(done))));
  };
  const state = () => page.evaluate((menu) => ({
    open: !!document.querySelector(menu)?.checkVisibility({ visibilityProperty: true }),
    focus: document.activeElement?.id || document.activeElement?.tagName,
  }), MENU);
  const press = (x, y) => (hand ? page.touchscreen.tap(x, y) : page.mouse.click(x, y));
  const closed = (s) => !s.open && s.focus === "aqua-panel-more";
  const settle = () => page.waitForTimeout(400); // sleep-ok: what must not come has no event to wait for

  // A control of the canvas's own page, all of it, hearing every press and key.
  await at("menued", hand ? "canvas" : "messages");
  const canvas = await showCanvas(page, "menued");
  await canvas.frame.evaluate(() => {
    window.__heard = [];
    const button = document.createElement("button");
    button.textContent = "Dismiss";
    button.style.cssText = "position:fixed;inset:0;z-index:99999;opacity:0.01";
    button.addEventListener("click", () => window.__heard.push("dismissed"));
    document.body.append(button);
    for (const type of ["pointerdown", "pointerup", "mousedown", "mouseup", "touchstart", "touchend", "keydown"]) {
      window.addEventListener(type, () => window.__heard.push(type), true);
    }
  });
  const heard = () => canvas.frame.evaluate(() => window.__heard.splice(0));
  const box = await canvas.el.boundingBox();
  const beside = { x: Math.round(box.x + Math.min(60, box.width / 2)), y: Math.round(box.y + box.height - 160) };

  await open();
  seen.opened = await state();
  await press(beside.x, beside.y);
  await settle();
  seen.beside = { ...(await state()), heard: await heard() };
  await press(beside.x, beside.y);
  await settle();
  seen.next = { dismissed: (await heard()).filter((h) => h === "dismissed").length };

  // The keys: one with the focus in nothing, as after a patch, and the chord.
  await open();
  await page.evaluate(() => document.activeElement.blur());
  await page.keyboard.press("ArrowRight");
  await settle();
  seen.key = { ...(await state()), heard: await heard(), thread: (await shownThread(page))?.name };
  await open();
  await page.keyboard.press("Control+Alt+ArrowRight");
  await settle();
  seen.chord = { ...(await state()), thread: (await shownThread(page))?.name };

  // Over the messages, a job's steps chosen: the same menu, and a press
  // beside it on the tab (the hand) or on the strip's other row (the desk).
  await at("menued");
  await page.click("#aqua-panel-tab-steps");
  await page.waitForSelector("#aqua-panel-steps");
  await open();
  seen.steps = { ...(await state()), archive: await foundAt(page, "#aqua-panel-pane-archive"), thread: await page.getAttribute("#aqua-panel-pane-archive", "phx-value-thread") === threads.get("menued") };
  const under = await page.locator(hand ? "#aqua-panel-tab-thread" : `#aqua-strip-thread-${threads.get("beside")} button`).boundingBox();
  await press(Math.round(under.x + 20), Math.round(under.y + under.height / 2));
  await settle();
  seen.under = { ...(await state()), steps: await page.locator("#aqua-panel-steps").count(), thread: (await shownThread(page))?.name };

  // The model, by the keyboard, and the line sent after it.
  await at("menued", hand ? "canvas" : "messages");
  await open();
  await page.waitForSelector(`${MENU} option[value="proof-model-1"]`, { state: "attached" });
  await page.focus(`${MENU} select[name="model"]`);
  await page.keyboard.press("ArrowDown");
  await page.waitForSelector(`${MENU} option[value="proof-model-1"][selected]`, { state: "attached", timeout: 5_000 }).catch(() => {});
  seen.model = { ...(await state()), kept: await page.locator(`${MENU} option[value="proof-model-1"][selected]`).count() };
  const send = async (thread) => {
    await handAt(page, "messages");
    const before = (await ask({ op: "asked_models", thread: threads.get(thread) })).ok.models.length;
    await page.fill("#aqua-panel-pane-textarea", `To ${thread}`);
    await page.press("#aqua-panel-pane-textarea", "Enter");
    return lib.waitFor(async () => {
      const { models: asked } = (await ask({ op: "asked_models", thread: threads.get(thread) })).ok;
      return asked.length > before ? { model: asked[0] } : null;
    }, { timeoutMs: 15_000, what: `the line sent in ${thread}` });
  };
  seen.sent = await send("menued");
  await at("beside");
  seen.sent_elsewhere = await send("beside");

  if (hand) {
    const twins = [];
    for (let i = 0; i < 2; i++) {
      const made = await ask({ op: "shared", action: "create", arguments: { title: "Twins" } });
      if (!OK(made)) throw new Error(`a chat was not made: ${JSON.stringify(made)}`);
      twins.push(made.ok.id);
    }
    const head = () => page.evaluate(() => {
      const el = document.querySelector("#aqua-panel-sheet > .aqua-panel-head");
      const tells = document.querySelector("#aqua-panel-external-tells");
      return {
        name: el.querySelector(".aqua-head-name").textContent.trim(), tells: tells && tells.checkVisibility({ visibilityProperty: true }) ? tells.textContent.trim() : null,
        bottom: Math.round(document.querySelector("#aqua-panel-band").getBoundingClientRect().bottom), canvas: Math.round(document.querySelector(".canvas-shell").getBoundingClientRect().top),
      };
    });
    await pressChat(page, twins[0]);
    await page.waitForSelector("#aqua-panel-external-tells");
    seen.twins = { messages: await head() };
    await handAt(page, "canvas");
    await settle();
    seen.twins.canvas = await head();
    // What an act of the chat's menu answers is seen and in reach there.
    await page.click("#aqua-panel-more");
    await page.waitForSelector("#shared-more");
    await page.click("#shared-tell-aqua");
    await page.waitForSelector("#shared-flash-info");
    seen.told = { side: await handShows(page), in_reach: await foundAt(page, "#shared-flash-info") };
    for (const id of twins) {
      const gone = await ask({ op: "shared", action: "archive", arguments: { thread: id } });
      if (!OK(gone)) throw new Error(`a chat was not archived: ${JSON.stringify(gone)}`);
    }
  }
  await openShell(page);
  await showCanvas(page, "start");
  for (const thread of ["menued", "beside"]) {
    await ask({ op: "stop", thread: threads.get(thread) });
    await archiveThread(page, thread);
  }

  const alone = seen.opened.open && closed(seen.beside) && seen.beside.heard.length === 0 && seen.next.dismissed === 1 &&
    closed(seen.key) && seen.key.heard.length === 0 && seen.key.thread === "menued" && closed(seen.chord) && seen.chord.thread === "menued" &&
    closed(seen.under) && seen.under.steps === 1 && seen.under.thread === "menued";
  const steps = seen.steps.open && seen.steps.archive && seen.steps.thread;
  const model = closed(seen.model) && seen.model.kept === 1 && seen.sent.model === "proof-model-1" && seen.sent_elsewhere.model !== "proof-model-1";
  const twins = !hand || (!!seen.twins.messages.tells && JSON.stringify(seen.twins.messages) === JSON.stringify(seen.twins.canvas) && seen.twins.canvas.bottom === seen.twins.canvas.canvas && seen.twins.canvas.bottom > HAND_HEAD);
  const told = !hand || (seen.told.side === "canvas" && seen.told.in_reach);
  return note("thread_menu", name, alone && steps && model && twins && told, seen);
}

// controls: every control the frame shows has a name a screen reader hears
// and a place large enough to press, at the widths the frame draws itself
// otherwise: on the desk 1280 pixels (the strip with its names) and 1100
// (its icons alone), in the hand 720 and 390. Read on the canvas with a
// tincture minimised in the dock, with each of the strip's tabs chosen and
// what its list leaves out unfolded, with New's card open, with the panel
// open and with the door to the tinctures open: the browser's
// accessibility tree holds no button, link, switch or field without a name,
// and none of them is under 24 pixels either way. With both numbers on every
// row and tab, past nine, no tab's word is cut and no number touches
// another. On the desk the stylesheets and the script turn to the hand at
// one width, at a browser's own text size and at a larger one. A row of the strip takes
// a press across the strip's whole width, 44 pixels high or more, its
// two tabs side by side sharing it, and where it is icons alone each 30
// pixels wide or more, with a gap between them. The door's Close is 40 by 40 or
// more, the switch on the People page 44 by 44, and its Create link 46
// high, as the field beside it is. Every page Settings lists, the Developer
// group's too, holds no control without a name.
const CONTROL_WIDTHS = { desk: [1280, 1100], hand: [720, 390] };
const NAMED = ["button", "link", "switch", "searchbox", "textbox", "checkbox", "menuitem", "tab", "combobox", "listbox", "radio", "spinbutton"];

async function unnamedControls(cdp) {
  const { nodes } = await cdp.send("Accessibility.getFullAXTree");
  const out = [];
  for (const n of nodes) {
    if (n.ignored || !NAMED.includes(n.role?.value) || (n.name?.value || "").trim() !== "") continue;
    const { node } = await cdp.send("DOM.describeNode", { backendNodeId: n.backendDOMNodeId });
    out.push(`${n.role.value} ${(node.attributes || []).slice(0, 6).join(" ")}`.slice(0, 120));
  }
  return out;
}

const smallControls = (page) => page.evaluate(() =>
  [...document.querySelectorAll("#aqua-panel-root, #canvas-dock, #shell-door:popover-open")]
    .flatMap((root) => [...root.querySelectorAll("button, a[href], input:not([type=hidden]):not(.sr-only), [role=switch]")])
    .filter((el) => el.checkVisibility({ visibilityProperty: true }) && !el.closest("[inert], .sr-only"))
    .map((el) => ({ control: el.id || el.getAttribute("aria-label") || el.textContent.trim().slice(0, 30), box: el.getBoundingClientRect() }))
    .filter(({ box }) => box.width < 23.5 || box.height < 23.5)
    .map(({ control, box }) => `${control} ${Math.round(box.width)}x${Math.round(box.height)}`));

// The strip with both numbers on its tabs and rows, past nine, as the
// server draws them (`counts/1`), then as it was: each tab's word that is
// cut, and the least distance between two numbers.
const numbersFit = (page) => page.evaluate(() => {
  const at = [...document.querySelectorAll("#aqua-strip-doors button, #aqua-strip-threads > [id^=aqua-strip-thread-] > button")];
  const held = at.map((e) => e.innerHTML);
  for (const e of at) {
    e.querySelector(".aqua-strip-counts")?.remove();
    const working = e.id === "aqua-strip-chats" ? "" : '<span class="aqua-strip-working">9+</span>';
    e.insertAdjacentHTML("beforeend", `<span class="aqua-strip-counts">${working}<span class="aqua-strip-unread">9+</span></span>`);
  }
  const words = [...document.querySelectorAll("#aqua-strip-doors .aqua-strip-name")].filter((e) => e.clientWidth > 0);
  const words_cut = words.filter((e) => e.scrollWidth > e.clientWidth || e.parentElement.scrollWidth > e.parentElement.clientWidth).map((e) => e.textContent);
  const boxes = [...document.querySelectorAll("#aqua-strip .aqua-strip-counts > span")].map((e) => e.getBoundingClientRect());
  let least_gap = Infinity;
  boxes.forEach((a, i) => boxes.slice(i + 1).forEach((b) => {
    const across = Math.max(a.left, b.left) - Math.min(a.right, b.right);
    const down = Math.max(a.top, b.top) - Math.min(a.bottom, b.bottom);
    least_gap = Math.min(least_gap, Math.max(across, down));
  }));
  at.forEach((e, i) => { e.innerHTML = held[i]; });
  return { numbers: boxes.length, words_cut, least_gap: Math.round(least_gap * 10) / 10 };
});

async function stepControls(page, name, viewport) {
  const hand = viewport.posture === "hand";
  const start = await showCanvas(page, "start");
  await until(start.frame, shippedDrawing, (d) => d.title !== "", "the shipped canvas drawn");
  await openOver(page, start, "canvas-full");
  const app = '[data-canvas-shown="true"]:not([data-canvas-place="canvas"])';
  await page.waitForSelector(`${app} iframe[data-frame-id]`, { timeout: 20_000 });
  if (await page.$(`${app} .canvas-titlebar`)) await page.click(`${app} .canvas-titlebar [data-canvas-action="minimise"]`);
  else {
    await page.click(`${app} [data-canvas-action="more"]`);
    await page.click(`${app} [data-canvas-menu="minimise"]`);
  }
  const docked = '#canvas-dock-apps [data-canvas-dock-app="t:local.canvas-full"]';
  await page.waitForSelector(`${docked}[data-canvas-minimised="true"]`);

  const cdp = await page.context().newCDPSession(page);
  await cdp.send("Accessibility.enable");
  await cdp.send("DOM.enable");
  const seen = {};
  let held = true;
  for (const width of CONTROL_WIDTHS[hand ? "hand" : "desk"]) {
    await page.setViewportSize({ width, height: viewport.height });
    await page.evaluate(() => new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(done))));
    const at = (seen[width] = { unnamed: [], small: [] });
    const read = async (where) => {
      at.unnamed.push(...(await unnamedControls(cdp)).map((c) => `${where}: ${c}`));
      at.small.push(...(await smallControls(page)).map((c) => `${where}: ${c}`));
    };
    await read("the canvas");
    await handAt(page, "strip");
    at.rows = await page.evaluate(() => {
      const strip = document.getElementById("aqua-strip");
      const rows = [...strip.querySelectorAll(".aqua-strip-row")].map((e) => e.getBoundingClientRect()).filter((r) => r.width > 0);
      const [aqua, chats] = ["aqua-panel-button", "aqua-strip-chats"].map((id) => document.getElementById(id).getBoundingClientRect());
      return { tabs: { beside: aqua.top === chats.top && aqua.top <= Math.min(...rows.map((r) => r.top)), gap: chats.left - aqua.right, left: aqua.left, right: chats.right }, strip: strip.clientWidth, width: rows.map((r) => r.width), height: rows.map((r) => r.height) };
    });
    await chooseTab(page, aquaTab);
    at.numbers = await numbersFit(page);
    for (const tab of [chatsTab, aquaTab]) {
      await chooseTab(page, tab);
      await page.click("#aqua-strip-earlier");
      await page.waitForSelector('#aqua-strip-earlier[aria-expanded="true"]');
      await read(tab);
      await page.click("#aqua-strip-earlier");
      if (tab !== chatsTab) continue;
      await page.click("#aqua-strip-start");
      await page.waitForSelector("#aqua-strip-people");
      await read("New's card");
      await page.click("#aqua-strip-people-close");
      await page.waitForSelector("#aqua-strip-people", { state: "detached" });
    }
    await openPanel(page);
    await read("the panel");
    await closePanel(page);
    await handAt(page, "strip");
    await page.click("#shell-door-button");
    await page.waitForSelector("#shell-door:popover-open");
    await read("the door");
    const close = await boxOn(page, '#shell-door [aria-label="Close"]');
    at.door_close = { width: close.width, height: close.height };
    await page.click('#shell-door [aria-label="Close"]');
    await page.waitForSelector("#shell-door:popover-open", { state: "detached" });
    await handAt(page, "canvas");

    const icons = width >= HAND_WIDTH && width < 1280;
    const whole = at.rows.height.every((h) => h >= 44) && at.rows.tabs.beside && at.rows.tabs.left >= 0 && at.rows.tabs.right <= at.rows.strip &&
      at.rows.width.slice(0, 2).every((w) => w >= 29.9) && (!icons || at.rows.tabs.gap >= 2) &&
      at.rows.width.slice(2).every((w) => near(w, at.rows.strip, 0.5));
    held &&= at.unnamed.length === 0 && at.small.length === 0 && whole && at.numbers.words_cut.length === 0 && at.numbers.least_gap >= 1 && at.door_close.width >= 40 && at.door_close.height >= 40;
  }
  if (!hand) {
    seen.line = [];
    for (const standard of [16, 20]) {
      await cdp.send("Page.setFontSizes", { fontSizes: { standard } });
      for (const width of [HAND_WIDTH - 1, HAND_WIDTH, 1100]) {
        await page.setViewportSize({ width, height: viewport.height });
        const want = width < HAND_WIDTH ? "hand" : "desk";
        const read = () => page.evaluate(() => ({
          stylesheet: getComputedStyle(document.documentElement).getPropertyValue("--hand-head") ? "hand" : "desk",
          script: document.getElementById("canvas-hook").dataset.posture,
        }));
        const both = await lib.waitFor(async () => { const r = await read(); return r.stylesheet === want && r.script === want ? r : null; }, { timeoutMs: 5_000, stepMs: 50, what: `the ${want} at ${width}` }).catch(read);
        seen.line.push({ text: standard, width, ...both });
        held &&= both.stylesheet === want && both.script === want;
      }
    }
    await cdp.send("Page.setFontSizes", { fontSizes: { standard: 16 } });
  }
  await cdp.detach();
  await page.setViewportSize({ width: viewport.width, height: viewport.height });

  await handAt(page, "strip");
  await page.click("#open-settings");
  await page.click("#settings-icon-people");
  const toggle = '[data-test="door-switch-toggle"]';
  await page.waitForSelector(toggle, { timeout: 15_000 });
  const box = await boxOn(page, toggle);
  seen.people_switch = { width: box.width, height: box.height };
  const invite = await boxOn(page, '[data-test="invitation-create"]');
  seen.create_link = { height: invite.height };
  held &&= box.width >= 44 && box.height >= 44 && invite.height >= 46;
  await page.click("#settings-close");
  await page.waitForSelector("#settings-overlay", { state: "detached", timeout: 15_000 });
  seen.pages = await pagesUnnamed(page);
  held &&= seen.pages.read >= 25 && seen.pages.unnamed.length === 0;
  await handAt(page, "canvas");

  await page.click(docked);
  await page.waitForSelector(`${app} iframe[data-frame-id]`);
  await page.click(`${app} .canvas-titlebar [data-canvas-action="close"], button[phx-click="close_active_tincture"]:visible`);
  await page.waitForSelector(`${app} iframe[data-frame-id]`, { state: "detached", timeout: 15_000 });
  await showCanvas(page, "start");
  note("controls", name, held, seen);
}

// Each page Settings lists, opened in a tab of its own, and the controls on
// it without a name.
async function pagesUnnamed(page) {
  const tab = await page.context().newPage();
  const cdp = await tab.context().newCDPSession(tab);
  await cdp.send("Accessibility.enable");
  await cdp.send("DOM.enable");
  await tab.goto(`${SHELL_URL}/settings`);
  await tab.waitForSelector("#settings-list a[href]", { state: "attached" });
  const paths = await tab.$$eval("#settings-list a[href]", (links) => [...new Set(links.map((a) => a.href))]);
  const unnamed = [];
  for (const path of paths) {
    await tab.goto(path);
    await tab.waitForSelector("[data-phx-main].phx-connected main h2");
    unnamed.push(...(await unnamedControls(cdp)).map((c) => `${new URL(path).pathname}: ${c}`));
  }
  await tab.close();
  return { read: paths.length, unnamed };
}

// The strip, on the desk, with eighteen threads beside the proof's own,
// more than fit: the canvas begins at its edge; every thread is listed, the
// latest first under today's, and scrolls between the tabs and New, which
// stay, with Chats and Settings, where the hit test finds them. One
// thread's name shows with its icon: beside it in the strip from 1280 pixels
// of width, under the pointer over the canvas below that. The oldest is
// reached by scrolling, and a press opens the panel on it; reloaded at its
// address, the strip brings its row in sight. A post in it brings its row up
// under today's.
async function stripOfThreads(page) {
  const names = Array.from({ length: 18 }, (_, i) => `strip-${i}`);
  for (const name of names) await makeThread(name, "t:local.canvas");
  const ids = names.map((name) => threads.get(name));
  await chooseTab(page, aquaTab);
  const read = () => page.evaluate(() => {
    const hit = (el) => {
      const r = el.getBoundingClientRect();
      const at = document.elementFromPoint(r.x + r.width / 2, r.y + r.height / 2);
      return !!at && (at === el || el.contains(at));
    };
    const list = document.getElementById("aqua-strip-threads");
    const rows = [...list.querySelectorAll(":scope > [id^=aqua-strip-thread-]")];
    const acts = ["aqua-strip-start", "aqua-panel-button", "aqua-strip-chats", "open-settings"].map((id) => document.getElementById(id));
    return {
      right: document.getElementById("aqua-strip").getBoundingClientRect().right, area: document.querySelector(".canvas-shell").getBoundingClientRect().left,
      listed: rows.map((li) => li.id.replace("aqua-strip-thread-", "")),
      in_sight: rows.filter((li) => hit(li.querySelector("button"))).map((li) => li.id.replace("aqua-strip-thread-", "")),
      scrolls: list.scrollHeight > list.clientHeight, acts: acts.every(hit),
    };
  });
  const latest = [...ids].reverse();
  let last = null;
  const order = (first) => lib.waitFor(async () => { last = await read(); return last.listed[1] === first ? last : null; }, { timeoutMs: 20_000, what: `the row of ${first} under today's` })
    .catch((error) => { throw Object.assign(error, { facts: { listed: last && last.listed.map((id) => nameOf(id) || id) } }); });
  const closed = await order(latest[0]);

  await page.hover(`#aqua-strip-thread-${latest[0]} button`);
  // Beside its icon where the strip has room, in the row's tip where it has none.
  const says = page.viewportSize().width >= 1280 ? ".aqua-strip-name" : ".aqua-strip-tip";
  const name = await page.$eval(`#aqua-strip-thread-${latest[0]} ${says}`, (el) => {
    const r = el.getBoundingClientRect();
    const style = getComputedStyle(el);
    return { text: el.textContent.trim(), left: r.left, right: r.right, shown: style.display !== "none" && r.width > 0 };
  });
  const named = name.shown && name.text.startsWith(names.at(-1)) &&
    (page.viewportSize().width >= 1280 ? name.left > 0 && name.right <= closed.right : name.left >= closed.right - 8);

  // Playwright scrolls to what it presses, as a person does.
  await page.click(`#aqua-strip-thread-${ids[0]} button`);
  await showing(page, names[0], "the oldest shown by its row");
  await page.waitForSelector("#aqua-panel-sheet");
  const pressed = { in_sight: (await read()).in_sight.includes(ids[0]), panel: true };
  await page.reload();
  await page.waitForSelector(`#aqua-strip-thread-${ids[0]} [aria-current="true"]`, { timeout: 30_000 });
  const reloaded = await lib.waitFor(async () => ((await read()).in_sight.includes(ids[0]) ? true : null), { timeoutMs: 10_000, what: "the reloaded thread's row in sight" }).catch(() => false);
  await closePanel(page);
  await openShell(page);
  await showCanvas(page, "start");

  const said = await ask({ op: "say", thread: ids[0], text: "The oldest speaks" });
  if (!OK(said)) throw new Error(`the line was not said: ${JSON.stringify(said)}`);
  const risen = await order(ids[0]);
  await stopThread(names[0]);
  for (const name of names) await archiveThread(page, name);

  const whole = (s) => s.acts && s.scrolls && near(s.right, s.area, 1) && s.listed[0] === "daily" && s.in_sight[0] === "daily";
  const held = whole(closed) && closed.in_sight.length < closed.listed.length && ids.every((id) => closed.listed.includes(id)) &&
    latest.every((id, i) => closed.listed[i + 1] === id) && named && pressed.in_sight && reloaded && whole(risen);
  return { held, detail: { edge: closed.right, canvas_begins: closed.area, listed: closed.listed.length, in_sight: closed.in_sight.length, whole: whole(closed), name, oldest_pressed: pressed, reloaded_in_sight: reloaded, risen: whole(risen) } };
}

// Nine threads tagged while the page stands open, two of them with a second
// tag: each tag's heading comes with no reload, in alphabetical order under
// the threads with none, and the long one lists seven and the rest as asked.
// A thread pressed under its second heading is shown by a list that did not
// move, and in the hand the way back is to the row pressed; a heading folded
// stays folded across a reload; and a tag no thread has left has no heading.
async function taggedThreads(page) {
  const names = Array.from({ length: 9 }, (_, i) => `tagged-${i}`);
  for (const name of names) await makeThread(name, "t:local.canvas");
  const latest = [...names].reverse();
  const both = [latest[0], latest[4]];
  const tag = async (name, tags) => {
    const answer = await ask({ op: "tags", arguments: { thread: threads.get(name), tags } });
    if (!answer || answer.error) throw new Error(`${name} was not tagged: ${JSON.stringify(answer)}`);
  };
  const atStrip = async () => { await handAt(page, "strip"); await chooseTab(page, aquaTab); };
  const list = "#aqua-strip-threads";
  const heading = (t) => `${list} [phx-click="fold"][phx-value-tag="${t}"]`;
  const more = `${list} [phx-click="more"][phx-value-tag="travel"]`;
  const under = (t, name) => `${list} li:has(> ${heading(t).slice(list.length + 1)}) button[phx-value-id="${threads.get(name)}"]`;
  const read = async () => {
    const drawn = await page.evaluate((sel) => [...document.querySelectorAll(`${sel} [phx-click="fold"]`)].map((h) => ({
      tag: h.getAttribute("phx-value-tag"), open: h.getAttribute("aria-expanded") === "true", says: h.getAttribute("aria-label"),
      rows: [...h.closest("li").querySelectorAll("ul [phx-value-id]")].map((row) => row.getAttribute("phx-value-id")),
    })), list);
    return drawn.map((h) => ({ ...h, rows: h.rows.map((id) => nameOf(id) || id) }));
  };
  const becomes = (what, held) => lib.waitFor(async () => { const now = await read(); return held(now) ? now : null; }, { timeoutMs: 20_000, what })
    .catch(async (error) => { throw Object.assign(error, { facts: await read() }); });
  const is = (now, want) => JSON.stringify(now.map((h) => [h.tag, h.open, h.rows])) === JSON.stringify(want);
  const seen = {};

  await atStrip();
  for (const name of names) await tag(name, both.includes(name) ? ["travel", "home"] : ["travel"]);
  const seven = latest.slice(0, 7);
  await becomes("both headings on the open page", (now) => is(now, [["home", true, both], ["travel", true, seven]]));
  // By the keyboard: it goes on from the first thread revealed, and with the
  // rest put away from the last that stays.
  const at = () => page.evaluate(() => document.activeElement?.closest("li")?.querySelector("[phx-value-id]")?.getAttribute("phx-value-id") || null);
  const focus = (name) => lib.waitFor(async () => ((await at()) === threads.get(name) ? name : null), { timeoutMs: 5_000, what: `the keyboard on ${name}` }).catch(async () => nameOf(await at()) || "elsewhere");
  await page.focus(more);
  await page.keyboard.press("Enter");
  await becomes("the whole of a long heading", (now) => is(now, [["home", true, both], ["travel", true, latest]]));
  seen.keyboard = { more: await focus(latest[7]) };
  await page.keyboard.press("ArrowDown");
  seen.keyboard.then = nameOf(await at());
  await page.focus(more);
  await page.keyboard.press("Enter");
  await becomes("the first seven again", (now) => is(now, [["home", true, both], ["travel", true, seven]]));
  seen.keyboard.fewer = await focus(latest[6]);
  seen.reached = { heading: await foundAt(page, heading("travel")), more: await page.locator(more).innerText() };
  seen.tall = await page.evaluate(([h, row]) => [h, row].map((sel) => Math.round(document.querySelector(sel).getBoundingClientRect().height)), [heading("travel"), `${list} button[phx-value-id="daily"]`]);

  // The row under its second heading stands at the list's foot with its top
  // alone in sight, and its thread's other row out of it, in a window so
  // short that the list is five rows high.
  const pressed = under("travel", both[1]);
  const first = under("home", both[1]);
  const scroll = () => page.$eval(list, (el) => el.scrollTop);
  const window = page.viewportSize();
  const room = await page.$eval(list, (el) => el.getBoundingClientRect().height);
  await page.setViewportSize({ ...window, height: Math.round(window.height - room + 5 * seen.tall[1]) });
  seen.cut = await page.evaluate(([sel, row, other]) => {
    const ul = document.querySelector(sel), foot = ul.getBoundingClientRect().bottom;
    ul.scrollTop += document.querySelector(row).getBoundingClientRect().top - (foot - 30);
    const box = (s) => { const r = document.querySelector(s).getBoundingClientRect(); return [r.top, r.bottom].map(Math.round); };
    return { list: [ul.getBoundingClientRect().top, ul.getBoundingClientRect().bottom].map(Math.round), pressed: box(row), other: box(other) };
  }, [list, pressed, first]);
  const before = await scroll();
  const cut = await page.locator(pressed).boundingBox();
  if (inHand(page)) await page.touchscreen.tap(cut.x + 40, cut.y + 15);
  else await page.mouse.click(cut.x + 40, cut.y + 15);
  await showing(page, both[1], "a thread shown by its row under its second tag");
  if (inHand(page)) {
    await handAt(page, "strip");
    seen.pressed = { back_on: await page.evaluate(() => document.activeElement?.closest("li")?.id || null), row: await page.$eval(pressed, (row) => row.closest("li").id) };
    seen.stays = seen.pressed.back_on === seen.pressed.row;
  } else {
    seen.pressed = { before, after: await scroll() };
    seen.stays = near(before, seen.pressed.after, 1);
  }
  seen.marked = await page.locator(`${list} [phx-value-id="${threads.get(both[1])}"][aria-current="true"]`).count();
  await page.setViewportSize(window);

  await page.click(heading("travel"));
  await becomes("a heading folded", (now) => is(now, [["home", true, both], ["travel", false, []]]));
  await reloadShell(page);
  await atStrip();
  seen.reloaded = await becomes("the heading folded still", (now) => is(now, [["home", true, both], ["travel", false, []]]));
  await page.click(heading("travel"));
  await becomes("the heading open again", (now) => is(now, [["home", true, both], ["travel", true, seven]]));

  for (const name of both) await tag(name, ["travel"]);
  await becomes("a tag no thread has gone from the open page", (now) => is(now, [["travel", true, seven]]));
  if (!inHand(page)) await closePanel(page);
  await openShell(page);
  await showCanvas(page, "start");
  for (const name of names) await archiveThread(page, name);
  await handAt(page, "strip");
  await becomes("the last heading gone with its threads", (now) => now.length === 0);
  await handAt(page, "canvas");

  const [foot, top] = [seen.cut.list[1], seen.cut.pressed[0]];
  const held = seen.reached.heading && seen.reached.more.includes("Show more") && seen.tall[0] >= seen.tall[1] &&
    seen.keyboard.more === latest[7] && seen.keyboard.then === latest[8] && seen.keyboard.fewer === latest[6] &&
    top < foot && seen.cut.pressed[1] > foot && seen.cut.other[1] <= seen.cut.list[0] && seen.stays && seen.marked === 2;
  return { held, detail: seen };
}

// New under Chats, on the desk, with a tincture full under it: its card has
// the keyboard in its People, and Escape puts it away alone, the focus back
// on New and the tincture standing; a press on the canvas puts it away too,
// which no page hears, the frame taking it. The arrows walk from the tabs
// into the list, and Enter on a row opens the panel on its thread.
async function cardHoldsKeys(page) {
  const at = () => page.evaluate(() => {
    const a = document.activeElement;
    const thread = a.closest("[id^=aqua-strip-thread-]");
    return thread ? thread.id : a.id;
  });
  const becomes = (id) => lib.waitFor(async () => ((await at()) === id ? true : null), { timeoutMs: 5_000, stepMs: 50, what: `the focus on ${id}` }).then(() => true, () => false);
  const gone = () => page.waitForSelector("#aqua-strip-people", { state: "detached", timeout: 5_000 }).then(() => true, () => false);
  const seen = {};

  const full = await openFull(page);
  await chooseTab(page, chatsTab);
  await page.click('#aqua-strip-start[aria-label="New chat"]');
  const people = await becomes("aqua-panel-people");
  await page.keyboard.press("Escape");
  seen.escape = { people, gone: await gone(), returned: await becomes("aqua-strip-start"), tincture_stays: (await page.$(`iframe[data-frame-id="${full.id}"]`)) !== null };
  await page.click("#aqua-strip-start");
  await becomes("aqua-panel-people");
  const box = await page.locator(`iframe[data-frame-id="${full.id}"]`).boundingBox();
  await page.mouse.click(box.x + box.width - 40, box.y + box.height / 2);
  seen.pressed_canvas = { gone: await gone() };
  await page.click('button[phx-click="close_active_tincture"]:visible');
  await chooseTab(page, aquaTab);
  await showCanvas(page, "start");

  await page.focus("#aqua-panel-button");
  for (const key of ["ArrowDown", "ArrowDown", "ArrowDown"]) await page.keyboard.press(key);
  seen.walked = await at();
  await page.keyboard.press("Enter");
  await page.waitForSelector("#aqua-panel-sheet").catch((error) => { throw Object.assign(error, { facts: seen }); });
  seen.opened = `aqua-strip-thread-${(await lib.waitFor(async () => { const s = await shownThread(page); return s && s.name !== "start" ? s : null; }, { timeoutMs: 15_000, what: "the walked row's thread" })).subject}`;
  await closePanel(page);
  await showCanvas(page, "start");
  const held = seen.escape.people && seen.escape.gone && seen.escape.returned && seen.escape.tincture_stays && seen.pressed_canvas.gone &&
    seen.walked.startsWith("aqua-strip-thread-") && seen.walked !== "aqua-strip-thread-daily" && seen.walked === seen.opened;
  return { held, detail: seen };
}

// Each control under `root` (a selector) that the page draws, scrolled to
// as a person would scroll to it: its name and whether the browser's hit
// test at its middle finds it. A control the hit test misses is under
// something, the panel or a part of its own page, or cut off.
const reachedUnder = (page, root, selector) => page.evaluate(([rootSel, sel]) => {
  const scope = document.querySelector(rootSel);
  if (!scope) return null;
  const name = (e) => (e.getAttribute("aria-label") || e.textContent.trim() || e.tagName).slice(0, 40);
  const shown = [...scope.querySelectorAll(sel)].filter((e) => e.getClientRects().length > 0 && e.offsetWidth > 1 && e.offsetHeight > 1);
  const controls = shown.map((e) => {
    e.scrollIntoView({ block: "center", inline: "nearest", behavior: "instant" });
    const r = e.getBoundingClientRect();
    const at = document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2);
    return { control: name(e), hit: !!(at && (at === e || e.contains(at))) };
  });
  return { controls };
}, [root, selector]);

// In the panel beside the strip, on the desk: a chat with its invitation form open,
// its fields and Create link reached at 1024 and at the desk's viewport,
// the form following the panel's width. The dock beside the panel while a
// canvas has fallen back is crash_fallback's (`fallenBesideDocked`).
async function besideDocked(page) {
  const all = (r) => !!r && r.controls.length > 0 && r.controls.every((c) => c.hit);
  const viewport = page.viewportSize();
  const made = await ask({ op: "shared", action: "create", arguments: { title: "Docked chat" } });
  if (!OK(made)) throw new Error(`the docked chat was not made: ${JSON.stringify(made)}`);
  await pressChat(page, made.ok.id);
  await page.click('#aqua-panel-sheet[data-to="chat"] #aqua-panel-more');
  await page.click("#shared-invite");
  await page.waitForSelector("#shared-invite-form");
  const invite = [];
  for (const width of [1024, viewport.width]) {
    await page.setViewportSize({ width, height: viewport.height });
    await page.waitForFunction((w) => window.innerWidth === w, width);
    invite.push({ width, ...(await reachedUnder(page, "#shared-invite-form", "input, button")) });
  }
  await page.setViewportSize(viewport);
  await page.waitForFunction((w) => window.innerWidth === w, viewport.width);
  const archived = await ask({ op: "shared", action: "archive", arguments: { thread: made.ok.id } });
  if (!OK(archived)) throw new Error(`the docked chat was not archived: ${JSON.stringify(archived)}`);

  await openShell(page);
  await page.waitForSelector("#aqua-panel-sheet");

  const held = invite.length === 2 && invite.every((r) => all(r) && r.controls.some((c) => c.control === "Create link"));
  return {
    held,
    detail: { chat: { invite } },
  };
}

// Beside Aqua's open panel while a canvas has fallen back (crash_fallback,
// on the desk): the fallback's notice opened from the dock and `window`,
// canvas-full's, minimised from its title bar: its chip on the dock and each
// of the notice's offers reached. The window comes back from its chip and the panel
// closes after.
async function fallenBesideDocked(page, window) {
  const all = (r) => !!r && r.controls.length > 0 && r.controls.every((c) => c.hit);
  await openPanel(page);
  await page.click(`[data-canvas-frame="${window.id}"] [data-canvas-action="minimise"]`);
  const chip = '#canvas-dock-apps [data-canvas-minimised="true"]';
  await lib.waitFor(async () => ((await page.$$(chip)).length === 1 ? true : null), { timeoutMs: 15_000, what: "canvas-full minimised on the dock" });
  const dock = await reachedUnder(page, "#canvas-dock", "[data-canvas-dock-app]");
  await openNotice(page);
  const offers = await reachedUnder(page, "#system-layer-desktop-notice", "button");
  await page.keyboard.press("Escape");
  await page.$eval(chip, (b) => b.click());
  await lib.waitFor(async () => ((await page.$$(chip)).length === 0 ? true : null), { timeoutMs: 15_000, what: "canvas-full restored from its chip" });
  await closePanel(page);
  return { held: all(dock) && all(offers), dock, offers };
}

// The row of chat `id` pressed on the strip.
async function pressChat(page, id) {
  await handAt(page, "strip");
  await chooseTab(page, chatsTab);
  await page.click(`#aqua-strip-thread-${id} button`);
}

// The chat's case: a shared thread of the person's (the console's
// `shared_thread`), pressed on the strip, which opens the panel on its
// chat, and the panel closed over it. A line of theirs posted there from
// elsewhere floats in the same layer, as the chat draws it: under "You",
// at a time the page shows in the browser's zone. The browser's hit test
// at its words finds the canvas's frame and a press there reaches the
// canvas's page; the line is gone 8 seconds after it came. A shared pick
// draws the daily thread's canvas, the shipped one, which would act on the
// press: the frame's window takes the press first, records it and keeps it
// from the page. Archived, the chat leaves the person's list and its page
// stays shown, and the person goes back to the daily thread's address.
async function chatAfloat(page, viewport) {
  const made = await ask({ op: "shared", action: "create", arguments: { title: "Floating chat" } });
  if (!OK(made)) throw new Error(`the chat was not made: ${JSON.stringify(made)}`);
  const chat = made.ok.id;
  await pressChat(page, chat);
  await page.waitForSelector('#aqua-panel-sheet[data-to="chat"] #shared-messages');
  await closePanel(page);
  await page.waitForSelector("#aqua-panel-afloat");
  const shown = await lib.waitFor(async () => {
    const s = await shownCanvasFrame(page);
    return s && s.state === "live" ? s : null;
  }, { timeoutMs: 15_000, stepMs: 50, what: "the chat's canvas shown live" });
  await shown.frame.evaluate(() => {
    window.__chatPresses = [];
    window.__keep = (e) => {
      window.__chatPresses.push({ type: e.type, x: Math.round(e.clientX), y: Math.round(e.clientY) });
      e.stopImmediatePropagation();
      e.preventDefault();
    };
    for (const type of ["pointerdown", "pointerup", "mousedown", "mouseup", "click", "touchstart", "touchend"]) {
      window.addEventListener(type, window.__keep, true);
    }
  });

  const said = `A floating chat line ${randomBytes(4).toString("hex")}`;
  const posted = await ask({ op: "shared", action: "post", arguments: { thread: chat, content: said } });
  if (!OK(posted)) throw new Error(`the chat's line was not posted: ${JSON.stringify(posted)}`);
  const saidAt = Date.now();
  const line = await lib.waitFor(() => page.evaluate((text) => {
    const layer = document.getElementById("aqua-panel-afloat");
    const el = layer && [...layer.querySelectorAll("[data-afloat-line]")].find((l) => l.textContent.includes(text));
    const words = el && [...el.querySelectorAll("p")].find((p) => p.textContent.includes(text));
    if (!words) return null;
    const r = words.getBoundingClientRect();
    const time = el.querySelector("time[data-local]");
    const at = layer.getBoundingClientRect();
    const edge = (id) => document.getElementById(id).getBoundingClientRect();
    return {
      inert: layer.inert === true, x: Math.round(r.x + r.width / 2), y: Math.round(r.y + r.height / 2),
      by: el.textContent.includes("You"), time: time ? time.textContent.trim() : null,
      left: Math.round(at.left), top: Math.round(at.top), strip: Math.round(edge("aqua-strip").right), head: Math.round(document.querySelector("#aqua-panel-sheet > .aqua-panel-head")?.getBoundingClientRect().bottom ?? 0),
    };
  }, said), { timeoutMs: 15_000, stepMs: 50, what: "the chat's line floating" });

  const hit = await page.evaluate(({ x, y }) => {
    const el = document.elementFromPoint(x, y);
    return {
      in_layer: !!(el && el.closest("#aqua-panel-afloat")),
      tag: el ? el.tagName.toLowerCase() : null,
      frame: el && el.tagName === "IFRAME" ? el.getAttribute("data-frame-id") : null,
    };
  }, line);
  const box = await shown.el.boundingBox();
  if (viewport.posture === "hand") await page.touchscreen.tap(line.x, line.y);
  else await page.mouse.click(line.x, line.y);
  const at = { x: Math.round(line.x - box.x), y: Math.round(line.y - box.y) };
  const presses = await lib.waitFor(async () => {
    const seen = await shown.frame.evaluate(() => window.__chatPresses.slice()).catch(() => []);
    return seen.some((p) => p.type === "pointerup") ? seen : null;
  }, { timeoutMs: 5_000, stepMs: 50, what: "the press reaching the chat's canvas" }).catch(() => []);
  const reached = presses.some((p) => p.type === "pointerdown" && near(p.x, at.x, 2) && near(p.y, at.y, 2));
  const aqua = await aquaState(page);

  const goneAfter = await lib.waitFor(() => page.evaluate((text) => {
    const layer = document.getElementById("aqua-panel-afloat");
    return layer && ![...layer.querySelectorAll("[data-afloat-line]")].some((l) => l.textContent.includes(text)) ? true : null;
  }, said), { timeoutMs: FLOAT_MS + 10_000, stepMs: 100, what: "the chat's line gone" }).then(() => Date.now() - saidAt, () => null);
  await shown.frame.evaluate(() => {
    for (const type of ["pointerdown", "pointerup", "mousedown", "mouseup", "click", "touchstart", "touchend"]) {
      window.removeEventListener(type, window.__keep, true);
    }
  }).catch(() => null);

  await endShared(page, chat);

  // The server writes the time in UTC, `2026-12-11 09:30 UTC`; the page's
  // own form of it (`localTimes`) is another.
  const localTime = line.time !== null && !/^\d{4}-\d{2}-\d{2} \d{2}:\d{2} UTC$/.test(line.time);
  const clear = clearOfFrame(line, viewport);
  return {
    held: line.inert && line.by && localTime && clear && !hit.in_layer && hit.frame === shown.id && reached &&
      aqua.open === false && goneAfter !== null && goneAfter >= FLOAT_MS,
    detail: {
      floating: { layer_inert: line.inert, by_you: line.by, time: line.time, at: { x: line.x, y: line.y }, left: line.left, top: line.top, strip: line.strip, head: line.head, clear_of_frame: clear },
      hit_test: hit,
      press: { by: viewport.posture === "hand" ? "a tap" : "a click", reached_canvas: reached, at_in_canvas: at, heard: presses },
      aqua,
      gone_after_ms: goneAfter,
    },
  };
}

// ---- shared threads: two members' screens ----------------------------------------

// The making copies a default canvas's working version alone, which a
// canvas has once it was validated where it opened: one the person never
// opened is opened once on a workspace thread that names it, as the
// person would, and that thread archived.
async function working(page, canvas) {
  const name = canvas.replace(/^t:local\./, "");
  if ((await versions(name)).working) return;
  const thread = `default-${name}`;
  await makeThread(thread, canvas);
  await showCanvas(page, thread);
  await lib.waitFor(async () => ((await versions(name)).working ? true : null), { timeoutMs: 15_000, what: `${canvas}'s working version` });
  await showCanvas(page, "start");
  await archiveThread(page, thread);
}

// A shared thread of the person's (the console's `shared_thread`), titled
// `title`, its page the copy the making takes of the person's default
// canvas, which the person's layout names `canvas` (a versionless
// reference) while it is made and the proof's own layout again after: with
// `seat` the second person seated there (`shared_thread.add`), and `cards`
// put there as Aqua's `card.put` puts them (fixture.exs `cards`). Answers
// its id and the cards'.
async function sharedBoard(page, title, canvas, { seat = false, cards = [] } = {}) {
  await working(page, canvas);
  await publishLayout({ ...layout(), workspace: canvas });
  let made;
  try {
    made = await ask({ op: "shared", action: "create", arguments: { title } });
  } finally {
    await publishLayout(layout());
  }
  if (!OK(made)) throw new Error(`the shared thread ${title} was not made: ${JSON.stringify(made)}`);
  const thread = made.ok.id;
  if (seat) {
    const seated = await ask({ op: "seat", thread });
    if (!OK(seated)) throw new Error(`the second person was not seated in ${title}: ${JSON.stringify(seated)}`);
  }
  let put = [];
  if (cards.length) {
    const answer = await ask({ op: "cards", thread, cards });
    if (!OK(answer)) throw new Error(`the cards were not put in ${title}: ${JSON.stringify(answer)}`);
    put = answer.ok.cards;
  }
  return { thread, cards: put };
}

// The shared thread `thread` pressed on the strip on `page` and
// the panel closed over its chat: its page shown live, as the frame's own
// `cyfr.thread` names it.
async function showShared(page, thread) {
  await pressChat(page, thread);
  await page.waitForSelector('#aqua-panel-sheet[data-to="chat"] #shared-messages');
  await closePanel(page);
  return lib.waitFor(async () => {
    const s = await shownCanvasFrame(page);
    if (!s || s.state !== "live") return null;
    const drawn = await s.frame.evaluate(() => (window.cyfr && window.cyfr.thread ? { kind: window.cyfr.thread.kind, id: window.cyfr.thread.id } : null)).catch(() => null);
    return drawn && drawn.id === thread ? { ...s, thread: drawn } : null;
  }, { timeoutMs: 20_000, stepMs: 100, what: `the shared thread's page shown live` });
}

// The second person's own shell, in a browser context of their own beside
// the first person's, signed in with their own cookie.
async function memberShell(page, name, viewport) {
  const ctx = await context(page.context().browser(), name, BASE, MEMBER_COOKIE, viewport);
  const member = await ctx.newPage();
  member.__log = [];
  member.on("pageerror", (e) => member.__log.push(redact(`pageerror: ${e.message}`).slice(0, 200)));
  await openShell(member, MEMBER_SHELL_URL);
  return { ctx, member };
}

// The person archives the shared thread, which puts it away from their
// own list alone: the page they are looking at stays open, as it does for
// everyone else seated there. They then go to their own address, the
// daily thread's, which the chord cannot reach from a shared thread.
async function endShared(page, thread) {
  const archived = await ask({ op: "shared", action: "archive", arguments: { thread } });
  if (!OK(archived)) throw new Error(`the shared thread was not archived: ${JSON.stringify(archived)}`);
  await openShell(page);
  await showCanvas(page, "start");
}

// Each column of a kanban's frame with the titles of the open cards it
// draws.
const boardColumns = (frame) =>
  frame.evaluate(() => Object.fromEntries([...document.querySelectorAll("section.column")].map((column) =>
    [column.getAttribute("aria-label"), [...column.querySelectorAll(".item .title")].map((t) => t.textContent.trim())]))).catch(() => null);

const inColumn = (columns, label, title) => !!(columns && columns[label] && columns[label].includes(title));

// A card moved on a kanban by its Move and the column picked: a click on
// the desk, a tap in the hand.
async function moveOnBoard(frame, title, label, hand) {
  const press = (locator) => (hand ? locator.tap() : locator.click());
  const item = kanbanItem(frame, title);
  await item.scrollIntoViewIfNeeded();
  await press(item.locator("button.move"));
  await press(item.locator('[role="group"][aria-label="Move to"]').getByRole("button", { name: label }));
}

// Whether the second person's own registry holds the tincture version
// `reference`: what they installed, or what the seed ships every person.
async function memberHolds(reference) {
  const answer = await ask({ op: "member_holds", reference });
  if (OK(answer)) return true;
  if (answer && typeof answer.error === "string" && /not_found/.test(answer.error)) return false;
  throw new Error(`the second person's registry could not be read for ${reference}: ${JSON.stringify(answer)}`);
}

// kanban_members: the shipped kanban, the shared thread's page, on two
// members' screens, the second having installed nothing (the seed ships
// the kanban to every person, and a shipped version cannot be removed). A
// card the second moves draws in its new column on the first's screen, and
// one the first moves on the second's. Broken, the other member's screen
// stays as it was.
async function stepKanbanMembers(page, name, viewport) {
  const hand = viewport.posture === "hand";
  const board = await sharedBoard(page, "Family board", "t:local.kanban", {
    seat: true,
    cards: [{ title: "Buy milk", asks: "none" }, { title: "Bake bread", asks: "none" }],
  });
  const { ctx, member } = await memberShell(page, name, viewport);
  try {
    const mine = await showShared(page, board.thread);
    const theirs = await showShared(member, board.thread);
    const both = (check, what) => Promise.all([mine, theirs].map((s) => until(s.frame, boardColumns, check, what, { timeoutMs: 15_000 })));
    const [first, second] = await both((c) => inColumn(c, "New", "Buy milk") && inColumn(c, "New", "Bake bread"), "both cards in New");
    const observed = { viewport: `${viewport.width}x${viewport.height}`, drawn: { first, second } };

    // What each page sends the shell and what its card says, for a move
    // that did not land.
    await Promise.all([mine, theirs].map((s) => s.frame.evaluate(installRecorder)));
    const said = async (frame, title) => ({
      sent: await cardPosts(frame, 0),
      said: await kanbanItem(frame, title).locator(".reason").textContent({ timeout: 1_000 }).catch(() => null),
      drawn: await boardColumns(frame),
    });

    // The second person, with nothing installed, moves one; the first's
    // screen draws it in its new column.
    await moveOnBoard(theirs.frame, "Buy milk", "Next", hand);
    const t0 = Date.now();
    observed.member_moved = await until(mine.frame, boardColumns, (c) => inColumn(c, "Next", "Buy milk"), "the second person's move on the first's screen", { timeoutMs: 10_000 })
      .then((c) => ({ first_sees: c, after_ms: Date.now() - t0 }), async () => ({ first_sees: await boardColumns(mine.frame), after_ms: null, mover: await said(theirs.frame, "Buy milk") }));

    // The first moves the other; the second's screen draws it.
    await moveOnBoard(mine.frame, "Bake bread", "Doing", hand);
    const t1 = Date.now();
    observed.first_moved = await until(theirs.frame, boardColumns, (c) => inColumn(c, "Doing", "Bake bread"), "the first person's move on the second's screen", { timeoutMs: 10_000 })
      .then((c) => ({ second_sees: c, after_ms: Date.now() - t1 }), async () => ({ second_sees: await boardColumns(theirs.frame), after_ms: null, mover: await said(mine.frame, "Bake bread") }));

    observed.member_page_errors = member.__log.slice(0, 5);
    note("kanban_members", name,
      mine.thread.kind === "shared" && theirs.thread.kind === "shared" &&
        observed.member_moved.after_ms !== null && observed.first_moved.after_ms !== null,
      observed);
  } finally {
    await ctx.close().catch(() => null);
    await endShared(page, board.thread);
  }
}

// The state board's facts on one screen: the value it holds and its
// revision, the last answer a put of its heard and the revision that
// names, the waves it heard and the last it told.
const boardState = (frame) =>
  frame.evaluate(() => {
    const spot = document.getElementById("spot");
    const root = document.getElementById("root");
    if (!spot || !root) return null;
    return {
      ready: root.dataset.ready || null,
      value: spot.dataset.value,
      revision: Number(spot.dataset.revision),
      picture: spot.dataset.picture,
      pictures: Number(spot.dataset.pictures),
      picture_revision: spot.dataset.pictureRevision === "none" ? null : Number(spot.dataset.pictureRevision),
      said: (({ outcome, revision }) => ({ outcome, revision: revision === "" ? null : Number(revision) }))(document.getElementById("said").dataset),
      waved: document.getElementById("waved").dataset.wave,
      heard: [...document.querySelectorAll("#heard li")].map((li) => ({ wave: li.dataset.wave, from: li.dataset.from })),
    };
  }).catch(() => null);

// A press on one of the state board's buttons: a click on the desk, a tap
// in the hand.
const pressBoard = (frame, id, hand) => (hand ? frame.locator(`#${id}`).tap() : frame.locator(`#${id}`).click());

// state_board: the proof's state board (tinctures/state-board/), the
// shared thread's page, on two members' screens, the second holding
// nothing of it. A value kept on one screen shows on the other, each way;
// a reload draws what is kept; a removal leaves it gone on both, and a
// reload draws it gone; a wave told on one screen reaches the other and
// never its sender. Each put's answer is read as that put's own: saved at
// the revision the other screen draws the put at, which no earlier put's
// answer names; a reload's picture names the revision of the last put
// before it. Broken, the other screen keeps its old value, a put's
// answer never comes, or the sender hears its own wave.
async function stepStateBoard(page, name, viewport) {
  const hand = viewport.posture === "hand";
  const memberHoldsBoard = await memberHolds("t:local.state-board:1.0.0");
  const board = await sharedBoard(page, "State board", "t:local.state-board", { seat: true });
  let { ctx, member } = await memberShell(page, name, viewport);
  try {
    let mine = await showShared(page, board.thread);
    let theirs = await showShared(member, board.thread);
    // Ready once both streams are open and the board drew the whole picture
    // its `frame.state` stream handed it, never on the acknowledgement alone.
    const ready = (s) => until(s.frame, boardState, (b) => b.ready === "true" && b.picture === "whole", "the state board's picture drawn", { timeoutMs: 15_000 });
    await Promise.all([ready(mine), ready(theirs)]);
    const observed = { viewport: `${viewport.width}x${viewport.height}`, member_holds_board: memberHoldsBoard };
    const shows = (s, value, what) => until(s.frame, boardState, (b) => b.value === value, what, { timeoutMs: 10_000 }).catch(async () => null);
    // The answer screen `s` drew for its put that `drawn` shows on the other
    // screen: the one saved at the revision drawn there, or, when none
    // comes, the last it drew.
    const answer = (s, drawn) =>
      until(s.frame, boardState, (b) => !!drawn && b.said.outcome === "saved" && b.said.revision === drawn.revision, "the put's own answer", { timeoutMs: 10_000 })
        .then((b) => b.said, async () => ((await boardState(s.frame)) || {}).said || null);
    const saved = (put, drawn) => !!put && put.outcome === "saved" && !!drawn && put.revision === drawn.revision;

    // Kept on the first screen, shown on the second; then the other way.
    await pressBoard(mine.frame, "move", hand);
    observed.first_kept = { second_sees: await shows(theirs, "1", "the first's value on the second's screen") };
    observed.first_kept.answer = await answer(mine, observed.first_kept.second_sees);
    await pressBoard(theirs.frame, "move", hand);
    observed.second_kept = { first_sees: await shows(mine, "2", "the second's value on the first's screen") };
    observed.second_kept.answer = await answer(theirs, observed.second_kept.first_sees);

    // The second's reload draws what is kept.
    await reloadShell(member);
    theirs = await showShared(member, board.thread);
    observed.second_reloaded = await ready(theirs).then((b) => (b.value === "2" ? b : null), () => null);

    // Removed on the second screen, gone on both; the first's reload draws
    // it gone.
    await pressBoard(theirs.frame, "clear", hand);
    observed.removed = { first_sees: await shows(mine, "none", "the removal on the first's screen") };
    observed.removed.answer = await answer(theirs, observed.removed.first_sees);
    observed.removed.second = await boardState(theirs.frame);
    await reloadShell(page);
    mine = await showShared(page, board.thread);
    observed.first_reloaded = await ready(mine).then((b) => (b.value === "none" ? b : null), () => null);

    // Kept again after the removal on the screen that removed it: a create,
    // on base 0, saved and shown on the first's reloaded screen.
    await pressBoard(theirs.frame, "move", hand);
    observed.created_again = { first_sees: await shows(mine, "1", "the value kept again on the first's screen") };
    observed.created_again.answer = await answer(theirs, observed.created_again.first_sees);

    // A wave each way: it reaches the other screen, and the sender never
    // hears its own, read once the other has heard it and again a second
    // and a half later.
    const wave = async (from, to, label) => {
      await pressBoard(from.frame, "wave", hand);
      const sent = (await until(from.frame, boardState, (b) => b.waved !== "", "the wave told")).waved;
      const heard = await until(to.frame, boardState, (b) => b.heard.some((h) => h.wave === sent), `the wave on the ${label} screen`, { timeoutMs: 10_000 }).catch(() => null);
      await sleep(1_500); // sleep-ok: a wave echoed to its sender would land within the socket's delivery, which nothing announces
      const sender = await boardState(from.frame);
      return {
        heard_by_other: !!heard,
        from: heard ? heard.heard.find((h) => h.wave === sent).from : null,
        echoed_to_sender: sender.heard.some((h) => h.wave === sent),
      };
    };
    observed.first_waved = await wave(mine, theirs, "second's");
    observed.second_waved = await wave(theirs, mine, "first's");

    observed.member_page_errors = member.__log.slice(0, 5);
    const tellHeld = (w) => w.heard_by_other && !w.echoed_to_sender && typeof w.from === "string" && w.from !== "";
    note("state_board", name,
      !memberHoldsBoard &&
        saved(observed.first_kept.answer, observed.first_kept.second_sees) && saved(observed.second_kept.answer, observed.second_kept.first_sees) &&
        observed.second_reloaded !== null && observed.second_reloaded.picture_revision === observed.second_kept.answer.revision &&
        saved(observed.removed.answer, observed.removed.first_sees) && observed.removed.second && observed.removed.second.value === "none" &&
        observed.first_reloaded !== null && observed.first_reloaded.picture_revision === observed.removed.answer.revision &&
        saved(observed.created_again.answer, observed.created_again.first_sees) &&
        tellHeld(observed.first_waved) && tellHeld(observed.second_waved) && observed.first_waved.from !== observed.second_waved.from,
      observed);
  } finally {
    await ctx.close().catch(() => null);
    await endShared(page, board.thread);
  }
}

// card_link: a card's web link pressed on the shipped kanban, the shared
// thread's page, in each browser. The address stands in the stored card,
// on another origin the harness serves (the receiver's `attacker.test`).
// The press opens one new tab at exactly that address, its document's
// referrer empty and its opener null, and the request reached the receiver
// with no referrer. Where the shell's page no longer holds the person's
// activation when the admitted link reaches it, the shell draws the link
// instead (decisions §17), which the person presses; the observation says
// which. Broken, the tab carries a referrer or an opener, or the shell
// opens an address no card stores.
async function stepCardLink(page, name, viewport, receiver) {
  const hand = viewport.posture === "hand";
  const path = `/card-link/${randomBytes(6).toString("hex")}`;
  const url = `https://${lib.ATTACKER}${path}?from=kanban`;
  const board = await sharedBoard(page, "Links board", "t:local.kanban", {
    cards: [{ title: "Read the plan", text: `The plan is at ${url} for today`, asks: "none" }],
  });
  const tabs = [];
  const onPage = (opened) => tabs.push(opened);
  page.context().on("page", onPage);
  try {
    const shown = await showShared(page, board.thread);
    const link = kanbanItem(shown.frame, "Read the plan").locator("button.link");
    await link.waitFor({ state: "visible", timeout: 15_000 });
    const drawnText = (await link.textContent()).trim();
    await (hand ? link.tap() : link.click());

    // The tab, or the link the shell drew for a second press.
    let by = "the press";
    const opened = await lib.waitFor(() => (tabs.length ? true : null), { timeoutMs: 6_000, stepMs: 50, what: "a new tab" }).catch(() => null);
    if (!opened) {
      const drawn = page.locator("#shell-link a");
      if (await drawn.count()) {
        by = "the shell's drawn link";
        await (hand ? drawn.tap() : drawn.click());
        await lib.waitFor(() => (tabs.length ? true : null), { timeoutMs: 6_000, stepMs: 50, what: "a new tab from the drawn link" }).catch(() => null);
      }
    }
    await sleep(1_000); // sleep-ok: a second tab of one press would open within this, and nothing announces none
    const tab = tabs[0] || null;
    let facts = null;
    if (tab) {
      await tab.waitForLoadState("domcontentloaded", { timeout: 15_000 }).catch(() => null);
      facts = await tab.evaluate(() => ({ href: location.href, origin: location.origin, referrer: document.referrer, opener_null: window.opener === null })).catch((e) => ({ error: String(e.message).slice(0, 200) }));
    }
    const reached = receiver.log.filter((r) => r.path === path);
    const observed = {
      viewport: `${viewport.width}x${viewport.height}`,
      drawn_link: drawnText === url,
      opened_by: tab ? by : null,
      tabs: tabs.length,
      tab: facts,
      shell_origin: new URL(BASE).origin,
      receiver: reached.map((r) => ({ path: r.path, query: r.query, referer: r.headers.referer || null })),
    };
    note("card_link", name,
      drawnText === url && tabs.length === 1 && facts && facts.href === url && facts.origin === `https://${lib.ATTACKER}` &&
        facts.origin !== observed.shell_origin && facts.referrer === "" && facts.opener_null === true &&
        reached.length === 1 && !reached[0].headers.referer,
      observed);
  } finally {
    page.context().off("page", onPage);
    for (const tab of tabs) await tab.close().catch(() => null);
    await endShared(page, board.thread);
  }
}

// attention_moves: the shipped canvas moves "Needs attention" out from
// under a window and nothing else. Its runs stream is answered with three
// failures that need the person and one unrelated failure, so the card holds both
// kinds; a window is reported covering the card. The sections are read
// once every injected run is drawn and Threads lists every workspace thread
// the proof holds: each run arrives as a message of its own, and the
// threads arrive with the cards stream's picture, which can land after the
// runs, so a section read before the rest arrive would move by itself when
// they do. On the desk the card moves to the other column and Recent runs
// and Schedules stand exactly where they stood; in the hand every
// section stands in one column. The answer is given on a page of its own, whose canvases' stream
// connections pass through a route that answers their `runs.changes`
// subscription and hands every other message to the endpoint; the page
// closes with the step, since a WebSocket route outlives none of it.
const canvasSocket = (url) => /\/_f\/v1\/o\/[^/]+\/socket$/.test(url.pathname);

const ATTENTION_RUNS = [
  ...[0, 1, 2].map((i) => ({ kind: "failed", execution_id: `attention_${i}`, reference: "r:local.openai:2.0.0", duration_ms: 100, error: { class: "setup_required", cause: "needs_setup" } })),
  { kind: "failed", execution_id: "attention_other", reference: "r:local.openrouter:2.0.0", duration_ms: 100, error: { class: "unavailable", cause: "unavailable" } },
];

function attentionFailures(ws) {
  const server = ws.connectToServer();
  ws.onMessage((message) => {
    let sent = null;
    try { sent = JSON.parse(message); } catch (_error) { sent = null; }
    if (!sent || sent.type !== "subscribe" || sent.stream !== "runs.changes") return server.send(message);
    ws.send(JSON.stringify({ v: 1, type: "subscribed", sub: sent.sub }));
    ATTENTION_RUNS.forEach((data, i) =>
      ws.send(JSON.stringify({ v: 1, type: "event", sub: sent.sub, stream: "runs.changes", subject: null, id: i + 1, data })));
  });
}

// How many run rows Recent runs draws.
const drawnRuns = (frame) => frame.evaluate(() => document.querySelectorAll("section.card .run").length).catch(() => null);

// How many workspace threads Threads lists.
const listedThreads = (frame) => frame.evaluate(() => document.querySelectorAll("section.card .thread").length).catch(() => null);

const sections = (frame) =>
  frame.evaluate(() => Object.fromEntries([...document.querySelectorAll("section.card")].map((el) => {
    const b = el.getBoundingClientRect();
    return [el.querySelector("h2").firstChild.textContent.trim(), { x: b.x, y: b.y, width: b.width, height: b.height }];
  }))).catch(() => null);

async function stepAttentionMoves(shell, name, viewport) {
  const page = await shell.context().newPage();
  await page.routeWebSocket(canvasSocket, attentionFailures);
  try {
    await openShell(page);
    const start = await showCanvas(page, "start");
    await until(start.frame, drawnRuns, (n) => n >= ATTENTION_RUNS.length, "every injected run drawn");
    await until(start.frame, listedThreads, (n) => n === threads.size - 1, "every workspace thread listed");
    const before = await until(start.frame, sections, (s) => s["Needs attention"] && s["Recent runs"], "the shipped canvas's sections with Needs attention");
    // The sections that share the desk's columns with Needs attention:
    // Recent runs, and Schedules once something is scheduled.
    const others = ["Recent runs", "Schedules"].filter((n) => before[n]);

    if (viewport.posture === "hand") {
      const x = before["Needs attention"].x;
      note("attention_moves", name, others.every((n) => near(before[n].x, x)), { posture: "hand", sections: before });
      return;
    }

    const card = before["Needs attention"];
    await page.$eval(`iframe[data-frame-id="${start.id}"]`, (el, rect) => el.dispatchEvent(new CustomEvent("cyfr:to-canvas", { detail: { verb: "covered", args: { rects: [rect] } } })), card);
    const after = await until(start.frame, sections, (s) => s["Needs attention"] && s["Needs attention"].x > card.x + 10, "Needs attention moved out from under the window").catch(() => null);
    const stayed = after !== null && others.every((n) => after[n] && after[n].x === before[n].x && after[n].y === before[n].y);
    note("attention_moves", name, stayed, { covered: card, before, after });
  } finally {
    await page.close().catch(() => null);
    await openShell(shell);
  }
}

// finished_fold: a group's finished cards fold into a line inside the
// group's card, and the line shrinks to the card: the group's inside, its
// folded line and the line's Show stand within the card and the page's
// width. The cards stream is answered, on a page of its own as
// attention_moves answers its runs, with an open group holding an open card
// and two finished ones whose titles, joined on the line, are wider than
// the card at either viewport.
const FOLD_CARDS = [
  { kind: "card", id: "fold_group", title: "Move the blog", card_kind: "group", stands: "open", order: 1 },
  { kind: "card", id: "fold_open", title: "Tell the readers", card_kind: "task", stands: "open", inside: "fold_group", order: 2 },
  ...[3, 4].map((order) => ({
    kind: "card", id: `fold_done_${order}`, card_kind: "task", stands: "done", inside: "fold_group", order,
    title: `Check that every picture, page and feed of the old blog still loads at its new address, part ${order - 2}`,
  })),
];

function foldedCards(ws) {
  const server = ws.connectToServer();
  ws.onMessage((message) => {
    let sent = null;
    try { sent = JSON.parse(message); } catch (_error) { sent = null; }
    if (!sent || sent.type !== "subscribe" || sent.stream !== "cards.changes") return server.send(message);
    ws.send(JSON.stringify({ v: 1, type: "subscribed", sub: sent.sub }));
    FOLD_CARDS.forEach((data, i) =>
      ws.send(JSON.stringify({ v: 1, type: "event", sub: sent.sub, stream: "cards.changes", subject: null, id: i + 1, data })));
    ws.send(JSON.stringify({ v: 1, type: "snapshot", sub: sent.sub, at: new Date().toISOString() }));
  });
}

// The group's card, its inside, its folded line and the line's Show, each
// as its left and right edges, and the page's width and scroll width.
const groupFold = (frame) =>
  frame.evaluate(() => {
    const group = document.querySelector(".item.kind-group");
    const edges = (el) => {
      if (!el) return null;
      const b = el.getBoundingClientRect();
      return { left: b.left, right: b.right };
    };
    return group && {
      group: edges(group),
      inside: edges(group.querySelector(".inside")),
      fold: edges(group.querySelector(".fold")),
      show: edges(group.querySelector(".fold button")),
      page: document.documentElement.clientWidth,
      scroll: document.documentElement.scrollWidth,
    };
  }).catch(() => null);

async function stepFinishedFold(shell, name, viewport) {
  const page = await shell.context().newPage();
  await page.routeWebSocket(canvasSocket, foldedCards);
  try {
    await openShell(page);
    const start = await showCanvas(page, "start");
    const drawn = await until(start.frame, groupFold, (d) => d.inside && d.fold && d.show, "the group's inside and its folded line");
    const within = (box) => box.left >= drawn.group.left - 0.5 && box.right <= drawn.group.right + 0.5 && box.right <= drawn.page + 0.5;
    const held = within(drawn.inside) && within(drawn.fold) && within(drawn.show) && drawn.scroll <= drawn.page;
    note("finished_fold", name, held, { viewport: `${viewport.width}x${viewport.height}`, ...drawn });
  } finally {
    await page.close().catch(() => null);
    await openShell(shell);
  }
}

// ---- the kanban ----------------------------------------------------------------

// A shipped canvas `name` (seed/entries/local/t/<name>/, the kanban or the
// overview) on a workspace thread of that name whose row names it, its
// cards stream answered, on a page of its own as finished_fold answers the
// shipped canvas's, with `cards`. Once every open card is drawn (`drawn`,
// the selector of an open card as the canvas draws it), the step runs
// `body` on the canvas's shown frame, then closes the page and archives the
// thread.
async function onShipped(shell, name, cards, drawn, body, ctx = shell.context()) {
  const page = await ctx.newPage();
  await page.routeWebSocket(canvasSocket, (ws) => {
    const server = ws.connectToServer();
    ws.onMessage((message) => {
      let sent = null;
      try { sent = JSON.parse(message); } catch (_error) { sent = null; }
      if (!sent || sent.type !== "subscribe" || sent.stream !== "cards.changes") return server.send(message);
      ws.send(JSON.stringify({ v: 1, type: "subscribed", sub: sent.sub }));
      cards.forEach((data, i) =>
        ws.send(JSON.stringify({ v: 1, type: "event", sub: sent.sub, stream: "cards.changes", subject: null, id: i + 1, data })));
      ws.send(JSON.stringify({ v: 1, type: "snapshot", sub: sent.sub, at: new Date().toISOString() }));
    });
  });
  await makeThread(name, `t:local.${name}`);
  try {
    await openShell(page);
    const shown = await showCanvas(page, name);
    const items = cards.filter((c) => c.kind === "card" && c.stands === "open").length;
    await until(shown.frame, (f) => f.evaluate((sel) => document.querySelectorAll(sel).length, drawn).catch(() => 0), (n) => n >= items, `every open card of the ${name}`);
    return await body(page, shown);
  } finally {
    await page.close().catch(() => null);
    await openShell(shell);
    await showCanvas(shell, "start");
    await archiveThread(shell, name);
  }
}

const onKanban = (shell, cards, body) => onShipped(shell, "kanban", cards, ".column .item", body);

const KANBAN_LONG = "Checkthateverypicturepageandfeedoftheoldblogstillloadsatitsnewaddressbeforethemove";
// Each card's revision is its order plus 100, the stored revision a change
// names as its base.
const kanbanCard = (id, order, fields) => ({ kind: "card", id, order, card_kind: "task", stands: "open", revision: order + 100, ...fields });

// kanban_layout: a column with none, one with many, a waiting question
// with a long choice, a long unbroken title, a group with a card inside
// it, params written for another reader, and finished cards in Done.
const KANBAN_LAYOUT = [
  kanbanCard("kb_group", 1, { title: "Move the blog to its new home address and keep every old link", card_kind: "group", params: { column: "doing" }, done: 1, of: 4 }),
  kanbanCard("kb_ask", 2, { title: "Where should it run?", card_kind: "question", waits: true, question: "q1", asks: "one", choices: ["Netlify", "Fly", "Our own box with a very long name that wraps"] }),
  kanbanCard("kb_long", 3, { title: KANBAN_LONG, text: KANBAN_LONG + KANBAN_LONG, inside: "kb_group" }),
  kanbanCard("kb_other", 4, { title: "Params of another reader", params: ["doing", 2] }),
  ...Array.from({ length: 10 }, (_, i) => kanbanCard(`kb_doing_${i}`, 10 + i, { title: `Doing card ${i + 1}`, params: { column: "doing" } })),
  kanbanCard("kb_done", 30, { title: "Pick the theme and the fonts", card_kind: "group", stands: "done" }),
  kanbanCard("kb_done_in", 31, { title: KANBAN_LONG, stands: "done", inside: "kb_done" }),
];

// Each column, card and control the kanban draws, against its column and
// the page: every one stands inside both, and the page scrolls no way but
// down.
const kanbanLayout = (frame) =>
  frame.evaluate(() => {
    const page = document.documentElement.clientWidth;
    const edges = (el) => { const b = el.getBoundingClientRect(); return { left: b.left, right: b.right, width: b.width }; };
    const faults = [];
    const columns = [...document.querySelectorAll("section.column")].map((column) => {
      const c = edges(column);
      const label = column.getAttribute("aria-label");
      if (c.left < -0.5 || c.right > page + 0.5) faults.push(`${label} past the page`);
      for (const el of column.querySelectorAll("*")) {
        const b = edges(el);
        if (b.width === 0) continue;
        if (b.left < c.left - 0.5 || b.right > c.right + 0.5) faults.push(`${el.tagName.toLowerCase()}.${[...el.classList].join(".")} past ${label}`);
      }
      return { label, left: Math.round(c.left), right: Math.round(c.right), cards: column.querySelectorAll(":scope > .item").length };
    });
    const buttons = [...document.querySelectorAll("main button")].map(edges).filter((b) => b.width > 0);
    return { page, scroll: document.documentElement.scrollWidth, columns, buttons: buttons.length, faults: faults.slice(0, 8) };
  }).catch(() => null);

async function stepKanbanLayout(shell, name, viewport) {
  await onKanban(shell, KANBAN_LAYOUT, async (_page, shown) => {
    // Done's fold opened, so its finished cards are measured too.
    await shown.frame.locator(".finished .fold button").click();
    const drawn = await until(shown.frame, kanbanLayout, (d) => d.columns.length === 5, "the kanban's four columns and Done");
    const labels = drawn.columns.map((c) => c.label);
    const held = labels.join() === "New,Next,Doing,To check,Done" && drawn.faults.length === 0 && drawn.scroll <= drawn.page && drawn.buttons > 0;
    note("kanban_layout", name, held, { viewport: `${viewport.width}x${viewport.height}`, ...drawn });
  });
}

// kanban_move: the cards a person moves, one in Done, and enough in New
// that its last card stands below everything Next holds.
const KANBAN_MOVE = [
  kanbanCard("kb_walk", 1, { title: "Walk at noon", params: { streak: 4 } }),
  kanbanCard("kb_note", 2, { title: "Old addresses keep working", card_kind: "note" }),
  kanbanCard("kb_ship", 3, { title: "Ship the site", params: { column: "doing" } }),
  kanbanCard("kb_theme", 4, { title: "Pick the theme", stands: "done" }),
  ...Array.from({ length: 5 }, (_, i) => kanbanCard(`kb_new_${i}`, 10 + i, { title: `New card ${i + 1}` })),
  kanbanCard("kb_last", 20, { title: "Tell the readers" }),
];

// An open card of the kanban by its title, and a column by its label.
const kanbanItem = (frame, title) => frame.locator(".column .item", { has: frame.locator(".title", { hasText: title }) }).first();
const kanbanColumn = (frame, label) => frame.locator(`section.column[aria-label="${label}"]`);

// The `card` verbs the kanban's page posted the shell since `from`, each
// as its acts.
const cardPosts = async (frame, from) => (await posts(frame)).slice(from).filter((p) => p.verb === "card").map((p) => p.acts);

// A person's drag of a card, by its meta line, to a column: past the
// kanban's 6 px the card is lifted, the frame is wheeled while it is held
// until the column's top shows in the frame, and the button comes up over
// the column. Answers the columns the kanban marked while the card was
// over it.
async function dragCard(page, shown, title, label) {
  const frame = shown.frame;
  const meta = kanbanItem(frame, title).locator(".title");
  await meta.scrollIntoViewIfNeeded();
  const from = await meta.boundingBox();
  const x = from.x + from.width / 2;
  const y = from.y + from.height / 2;
  await page.mouse.move(x, y);
  await page.mouse.down();
  await page.mouse.move(x + 12, y + 12, { steps: 3 });
  const view = await shown.el.boundingBox();
  for (let i = 0; i < 30; i++) {
    const at = await kanbanColumn(frame, label).boundingBox();
    if (at.y > view.y + 20 && at.y + 70 < view.y + view.height) break;
    await page.mouse.wheel(0, at.y <= view.y + 20 ? -200 : 200);
    await sleep(80);
  }
  const to = await kanbanColumn(frame, label).boundingBox();
  await page.mouse.move(to.x + to.width / 2, to.y + Math.min(60, to.height / 2), { steps: 10 });
  const over = await frame.evaluate(() => [...document.querySelectorAll(".column.over, .column.refuse")].map((c) => c.getAttribute("aria-label")));
  await page.mouse.up();
  return over;
}

// A person's drag of a card, by its meta line, straight sideways to a
// column's track at the card's own height, below whatever that column
// holds. Answers the columns the kanban marked while the card was there.
async function dragSideways(page, shown, title, label) {
  const frame = shown.frame;
  const meta = kanbanItem(frame, title).locator(".title");
  await meta.scrollIntoViewIfNeeded();
  const from = await meta.boundingBox();
  const x = from.x + from.width / 2;
  const y = from.y + from.height / 2;
  const track = await kanbanColumn(frame, label).boundingBox();
  const content = await frame.evaluate((l) => {
    const column = document.querySelector(`section.column[aria-label="${l}"]`);
    const last = column.lastElementChild;
    return last ? last.getBoundingClientRect().bottom : null;
  }, label);
  await page.mouse.move(x, y);
  await page.mouse.down();
  await page.mouse.move(x + 12, y, { steps: 3 });
  await page.mouse.move(track.x + track.width / 2, y, { steps: 10 });
  const over = await frame.evaluate(() => [...document.querySelectorAll(".column.over, .column.refuse")].map((c) => c.getAttribute("aria-label")));
  await page.mouse.up();
  const frameTop = (await shown.el.boundingBox()).y;
  return { over, below_its_cards_by: content === null ? null : Math.round(y - frameTop - content) };
}

// The words a card says after its press, read until they show.
const saidOn = (frame, title) =>
  lib.waitFor(async () => (await kanbanItem(frame, title).locator(".reason").textContent({ timeout: 500 }).catch(() => null)) || null,
    { timeoutMs: 10_000, what: `the words on ${title}` }).catch(() => null);

// The card verbs posted since `from`, once `count` of them are.
const sentSince = (frame, from, count) =>
  lib.waitFor(async () => {
    const sent = await cardPosts(frame, from);
    return sent.length >= count ? sent : null;
  }, { timeoutMs: 10_000, what: `${count} card verb(s)` }).catch(async () => cardPosts(frame, from));

async function stepKanbanMove(shell, name, viewport) {
  await onKanban(shell, KANBAN_MOVE, async (page, shown) => {
    const frame = shown.frame;
    await frame.evaluate(installRecorder);
    const observed = { viewport: `${viewport.width}x${viewport.height}` };

    // The pointer: a card dragged from New to Next sends its params with
    // the column beside what they held.
    let from = (await posts(frame)).length;
    observed.pointer = { over: await dragCard(page, shown, "Walk at noon", "Next") };
    observed.pointer.sent = await sentSince(frame, from, 1);
    const pointerHeld = observed.pointer.over.join() === "Next" &&
      JSON.stringify(observed.pointer.sent) === JSON.stringify([[{ card: "kb_walk", act: "change", set: { params: { streak: 4, column: "next" } }, base: 101 }]]);

    // Sideways, where the columns stand side by side (in the hand they
    // stand one under another, and no card goes sideways): New's last
    // card, dragged straight across to Next's track below everything Next
    // holds, lands in Next: a column stands the board's whole height, not
    // only as tall as its cards.
    let sidewaysHeld = true;
    if (viewport.posture === "hand") {
      observed.sideways = "the columns stand one under another in the hand";
    } else {
      from = (await posts(frame)).length;
      observed.sideways = await dragSideways(page, shown, "Tell the readers", "Next");
      observed.sideways.sent = await sentSince(frame, from, 1);
      sidewaysHeld = observed.sideways.below_its_cards_by > 0 && observed.sideways.over.join() === "Next" &&
        JSON.stringify(observed.sideways.sent) === JSON.stringify([[{ card: "kb_last", act: "change", set: { params: { column: "next" } }, base: 120 }]]);
    }

    // Done: a card let go over it is not moved, and says why.
    from = (await posts(frame)).length;
    observed.done = { over: await dragCard(page, shown, "Ship the site", "Done") };
    observed.done.said = await saidOn(frame, "Ship the site");
    observed.done.sent = await cardPosts(frame, from);
    const doneHeld = observed.done.over.join() === "Done" && observed.done.sent.length === 0 && observed.done.said === "Only Aqua moves a card to Done";

    // The keyboard: Move, pressed with Enter, opens the other columns with
    // the focus on the first, and Enter there moves the card. The keys go
    // to the kanban's frame once a click on its heading has given it the
    // focus, as the person's own click or Tab into it does.
    from = (await posts(frame)).length;
    await frame.locator("header.heading h1").click();
    await kanbanItem(frame, "Old addresses keep working").locator("button.move").focus();
    await page.keyboard.press("Enter");
    const focused = await frame.evaluate(() => document.activeElement && document.activeElement.textContent);
    await page.keyboard.press("Enter");
    observed.keyboard = { focused, sent: await sentSince(frame, from, 1) };
    const keyboardHeld = focused === "Next" &&
      JSON.stringify(observed.keyboard.sent) === JSON.stringify([[{ card: "kb_note", act: "change", set: { params: { column: "next" } }, base: 102 }]]);

    // A finger, in the hand: a tap on Move opens the columns, and a tap on
    // one moves the card.
    let touchHeld = true;
    if (viewport.posture === "hand") {
      from = (await posts(frame)).length;
      await kanbanItem(frame, "Ship the site").locator("button.move").tap();
      const row = kanbanItem(frame, "Ship the site").locator('[role="group"][aria-label="Move to"]');
      await row.getByRole("button", { name: "To check" }).tap();
      observed.touch = { sent: await sentSince(frame, from, 1) };
      touchHeld = JSON.stringify(observed.touch.sent) === JSON.stringify([[{ card: "kb_ship", act: "change", set: { params: { column: "to_check" } }, base: 103 }]]);
    }

    // A finished card offers no Move.
    observed.done_moves = await frame.locator(".column.done button.move").count();
    note("kanban_move", name, pointerHeld && sidewaysHeld && doneHeld && keyboardHeld && touchHeld && observed.done_moves === 0, observed);
  });
}

// ---- the overview --------------------------------------------------------------

// The shipped overview (seed/entries/local/t/overview/) on a workspace
// thread of its own, as the kanban's steps open it.
const OVERVIEW_DRAWN = ".waitrow, .r.open";
const onOverview = (shell, cards, body) => onShipped(shell, "overview", cards, OVERVIEW_DRAWN, body);

// The overview's cards and jobs, every time a fixed offset in minutes
// before the instant `at` (milliseconds).
const overviewItems = (at) => {
  const ago = (m) => new Date(at - m * 60_000).toISOString();
  return {
    ago,
    card: (id, order, fields) => ({ kind: "card", id, card_key: `C${order}`, order, card_kind: "task", stands: "open", made_at: ago(40), ...fields }),
    job: (id, card, member, from, to, status) =>
      ({ kind: "job", id, card, member, title: null, status, asked_at: ago(from + 1), delivered_at: ago(from), ended_at: to === null ? null : ago(to) }),
  };
};
// The other fixtures' times, before the moment this file loads.
const { ago: minutesAgo, card: overviewCard, job: overviewJob } = overviewItems(Date.now());

// overview_layout: a waiting question with a long choice, one asking for
// words with a long unbroken title, many open cards, a group holding some,
// a note, a long unbroken title, several members at work and free, a day of
// many jobs, and finished cards today, a finished group holding two, and on
// an earlier day. Every time is a fixed offset before the step's one
// instant, `at`, so each card is made before it closes and closes before
// `at`, in the order the offsets give.
const overviewLayoutCards = (at) => {
  const { ago, card, job } = overviewItems(at);
  return [
    card("ov_ask", 1, { title: "Which of these should the report cover?", card_kind: "question", waits: true, question: "q1", asks: "many", choices: ["Revenue", "Data centre", "A very long choice that names every segment the company reports on"] }),
    card("ov_words", 2, { title: KANBAN_LONG, card_kind: "question", waits: true, question: "q2", asks: "words" }),
    card("ov_group", 3, { title: "Move the blog to its new home address and keep every old link", card_kind: "group", done: 1, of: 4 }),
    card("ov_long", 4, { title: KANBAN_LONG + KANBAN_LONG, inside: "ov_group" }),
    card("ov_note", 5, { title: "Old addresses keep working", card_kind: "note" }),
    ...Array.from({ length: 12 }, (_, i) => card(`ov_open_${i}`, 10 + i, { title: `Open task ${i + 1} about the move`, inside: i % 3 === 0 ? "ov_group" : null, made_at: ago(60 + i * 30) })),
    card("ov_done", 30, { title: "Pick the theme and the fonts", card_kind: "group", stands: "done", closed_at: ago(5) }),
    card("ov_done_a", 31, { title: KANBAN_LONG, stands: "done", inside: "ov_done", closed_at: ago(6) }),
    card("ov_done_b", 32, { title: "Pick the fonts", stands: "dropped", inside: "ov_done", closed_at: ago(7) }),
    card("ov_old", 33, { title: "Count the old pages", stands: "done", made_at: ago(60 * 31), closed_at: ago(60 * 30) }),
    job("ov_j1", "ov_long", "Sol", 4, null, "at work"),
    job("ov_j2", "ov_open_1", "Astra with a long name of her own", 3, null, "at work"),
    job("ov_j3", "ov_done_a", "Lin", 30, 6, "done"),
    ...Array.from({ length: 8 }, (_, i) => job(`ov_jk${i}`, "ov_open_2", "Kai", 200 - i * 20, 195 - i * 20, "done")),
  ];
};

// Each section and control the overview draws, against its box and
// the page: every one stands inside both, and the page scrolls no way but
// down.
const overviewLayout = (frame) =>
  frame.evaluate(() => {
    const page = document.documentElement.clientWidth;
    const edges = (el) => { const b = el.getBoundingClientRect(); return { left: b.left, right: b.right, width: b.width }; };
    const faults = [];
    const boxes = [...document.querySelectorAll(".heading, .sec")].map((box) => {
      const c = edges(box);
      const label = box.getAttribute("aria-label") || box.className;
      if (c.left < -0.5 || c.right > page + 0.5) faults.push(`${label} past the page`);
      for (const el of box.querySelectorAll("*")) {
        const b = edges(el);
        if (b.width === 0) continue;
        if (b.left < c.left - 0.5 || b.right > c.right + 0.5) faults.push(`${el.tagName.toLowerCase()}.${[...el.classList].join(".")} past ${label}`);
      }
      return label;
    });
    const controls = [...document.querySelectorAll("main button, main input")].map(edges).filter((b) => b.width > 0);
    const reachable = controls.every((b) => b.left >= 0 && b.right <= page);
    const folds = [...document.querySelectorAll(".finished")].map((f) => f.getAttribute("aria-label"));
    const rows = document.querySelectorAll(".r.done").length;
    return { clock: new Date().toISOString(), page, scroll: document.documentElement.scrollWidth, boxes, folds, rows, controls: controls.length, reachable, faults: faults.slice(0, 8) };
  }).catch(() => null);

// The step's one instant: noon of the UTC day it starts on. Its cards are
// built from it, and its page opens in a context of its own whose clock is
// fixed at it, so the overview sorts them into today and earlier days by
// that instant at whatever hour the proof runs, a midnight between building
// and drawing included. Noon, not the hour it runs at, keeps every offset of
// today's cards and jobs on the instant's day. No time the server stamps
// reaches the overview's days.
async function stepOverviewLayout(shell, name, viewport) {
  const now = Date.now();
  const at = now - (now % 86_400_000) + 43_200_000;
  const own = await context(shell.context().browser(), name, BASE, COOKIE, viewport);
  try {
    await own.clock.setFixedTime(at);
    await onShipped(shell, "overview", overviewLayoutCards(at), OVERVIEW_DRAWN, (_page, shown) => overviewLayoutHeld(shown, name, viewport, at), own);
  } finally {
    await own.close().catch(() => null);
  }
}

// The drawn overview held to its layout, its page reading the step's
// instant as its clock.
async function overviewLayoutHeld(shown, name, viewport, at) {
  // Every fold opened, so the finished cards are measured too.
  for (const show of await shown.frame.locator(".fold button").all()) await show.click();
  // Today's group, the two inside it and the earlier day's card.
  const drawn = await until(shown.frame, overviewLayout, (d) => d.rows === 4, "the overview's finished cards shown");
  const held = drawn.faults.length === 0 && drawn.scroll <= drawn.page && drawn.reachable && drawn.controls > 0 &&
    ["Needs you", "Today", "Open", "Crew", "Finished"].every((label) => drawn.boxes.includes(label)) &&
    drawn.folds.join() === "Finished today,Earlier days" && drawn.clock === new Date(at).toISOString();
  note("overview_layout", name, held, { viewport: `${viewport.width}x${viewport.height}`, ...drawn });
}

// overview_answer: two questions a person answers, and two notes and a
// task they dismiss, in place.
const OVERVIEW_ANSWER = [
  overviewCard("ov_q1", 1, { title: "Where should it run?", card_kind: "question", waits: true, question: "q1", asks: "one", choices: ["Netlify", "Fly"] }),
  overviewCard("ov_q2", 2, { title: "When should it move?", card_kind: "question", waits: true, question: "q2", asks: "words" }),
  overviewCard("ov_n1", 3, { title: "Old addresses keep working", card_kind: "note" }),
  overviewCard("ov_n2", 4, { title: "The theme is picked", card_kind: "note" }),
  overviewCard("ov_t1", 5, { title: "Ship the site" }),
];

// An overview's waiting question or open card by its title.
const waitingRow = (frame, title) => frame.locator(".waitrow", { has: frame.locator(".title", { hasText: title }) }).first();
const openRow = (frame, title) => frame.locator(".r.open", { has: frame.locator(".title", { hasText: title }) }).first();

async function stepOverviewAnswer(shell, name, viewport) {
  await onOverview(shell, OVERVIEW_ANSWER, async (page, shown) => {
    const frame = shown.frame;
    await frame.evaluate(installRecorder);
    const hand = viewport.posture === "hand";
    const press = (locator) => (hand ? locator.tap() : locator.click());
    const observed = { viewport: `${viewport.width}x${viewport.height}` };

    // A choice of a question that asks one, pressed in place: one answer,
    // with no second press. The cards are the stream's answer, not the
    // server's, so the shell refuses it, and the refusal is said on the
    // question's row.
    let from = (await posts(frame)).length;
    const q1 = waitingRow(frame, "Where should it run?");
    await press(q1.getByRole("button", { name: "Fly" }));
    observed.choice = { sent: await sentSince(frame, from, 1) };
    observed.choice.said = await lib.waitFor(async () => (await q1.locator(".reason").textContent({ timeout: 500 }).catch(() => null)) || null,
      { timeoutMs: 10_000, what: "the words on the question" }).catch(() => null);
    const choiceHeld = JSON.stringify(observed.choice.sent) === JSON.stringify([[{ card: "ov_q1", act: "answer", question: "q1", picked: [1] }]]) &&
      typeof observed.choice.said === "string" && observed.choice.said.length > 0;

    // The keyboard: words typed into the other question and Enter answer it.
    from = (await posts(frame)).length;
    await frame.locator("header.heading h1").click();
    await waitingRow(frame, "When should it move?").locator("input").focus();
    await page.keyboard.type("Next week");
    await page.keyboard.press("Enter");
    observed.words = { sent: await sentSince(frame, from, 1) };
    const wordsHeld = JSON.stringify(observed.words.sent) === JSON.stringify([[{ card: "ov_q2", act: "answer", question: "q2", words: "Next week" }]]);

    // Two notes dismissed one after the other: both are sent, each its own
    // dismissal; every open card offers Dismiss, a task as a note.
    from = (await posts(frame)).length;
    await press(openRow(frame, "Old addresses keep working").getByRole("button", { name: "Dismiss" }));
    await press(openRow(frame, "The theme is picked").getByRole("button", { name: "Dismiss" }));
    observed.dismiss = { sent: await sentSince(frame, from, 2), on_a_task: await openRow(frame, "Ship the site").getByRole("button", { name: "Dismiss" }).count() };
    const dismissHeld = JSON.stringify(observed.dismiss.sent) === JSON.stringify([[{ card: "ov_n1", act: "dismiss" }], [{ card: "ov_n2", act: "dismiss" }]]) &&
      observed.dismiss.on_a_task === 1;

    note("overview_answer", name, choiceHeld && wordsHeld && dismissHeld, observed);
  });
}

// ---- the village ---------------------------------------------------------------

// The shipped village (seed/entries/local/t/village/) on a workspace thread
// of its own, as the kanban's steps open it: every open card stands as a
// thing, a button over the drawing.
const onVillage = (shell, cards, body) => onShipped(shell, "village", cards, ".thing", body);

// village_layout: an open group holding a waiting question with a long
// choice and a card with a long unbroken title, a note, a second waiting
// question, fourteen more open cards, so the village is taller than the
// window, two members at work and one free, a finished group holding a
// finished and a dropped card, and a card finished on an earlier day.
const VILLAGE_LAYOUT = [
  overviewCard("vl_group", 1, { title: "Move the blog to its new home address and keep every old link", card_kind: "group" }),
  overviewCard("vl_ask", 2, { title: "Where should it run?", card_kind: "question", waits: true, question: "q1", asks: "one", choices: ["Netlify", "Fly", "Our own box with a very long name that wraps"], inside: "vl_group" }),
  overviewCard("vl_long", 3, { title: KANBAN_LONG, inside: "vl_group" }),
  overviewCard("vl_note", 4, { title: "Old addresses keep working", card_kind: "note" }),
  overviewCard("vl_late", 5, { title: "Which day should it move?", card_kind: "question", waits: true, question: "q2", asks: "one", choices: ["Monday", "Friday"] }),
  ...Array.from({ length: 14 }, (_, i) => overviewCard(`vl_open_${i}`, 10 + i, { title: `Open task ${i + 1} about the move` })),
  overviewCard("vl_done", 30, { title: "Pick the theme and the fonts", card_kind: "group", stands: "done", closed_at: minutesAgo(5) }),
  overviewCard("vl_done_a", 31, { title: KANBAN_LONG, stands: "done", inside: "vl_done", closed_at: minutesAgo(6) }),
  overviewCard("vl_done_b", 32, { title: "Pick the fonts", stands: "dropped", inside: "vl_done", closed_at: minutesAgo(7) }),
  overviewCard("vl_old", 33, { title: "Count the old pages", stands: "done", closed_at: minutesAgo(60 * 30) }),
  overviewJob("vl_j1", "vl_long", "Sol", 4, null, "at work"),
  overviewJob("vl_j2", "vl_open_1", "Astra with a very long member name", 3, null, "at work"),
  overviewJob("vl_j3", "vl_done_a", "Lin", 30, 6, "done"),
];

// Each thing, member and label the village draws, its heading and strip,
// and the card a press opens, against the page and one another: every
// button and label stands inside the page, no two cross, none lies under
// the heading, every control of the card is inside the page, and the page
// scrolls no way but down.
const villageLayout = (frame) =>
  frame.evaluate(() => {
    const page = document.documentElement.clientWidth;
    const box = (el) => el.getBoundingClientRect();
    const crossed = (a, b) =>
      Math.min(a.right, b.right) - Math.max(a.left, b.left) > 0.5 && Math.min(a.bottom, b.bottom) - Math.max(a.top, b.top) > 0.5;
    const past = (r) => r.width > 0 && (r.left < -0.5 || r.right > page + 0.5);
    const faults = [];
    const buttons = [...document.querySelectorAll(".thing, .who")];
    const key = (el) => el.getAttribute("data-key");
    for (const button of buttons) {
      const b = box(button);
      if (past(b)) faults.push(`${key(button)} past the page`);
      const label = button.querySelector(".lab");
      const l = label && box(label);
      if (l && (l.left < b.left - 0.5 || l.right > b.right + 0.5 || l.bottom > b.bottom + 0.5)) faults.push(`${key(button)}'s label past it`);
    }
    buttons.forEach((a, i) => buttons.slice(i + 1).forEach((b) => crossed(box(a), box(b)) && faults.push(`${key(a)} over ${key(b)}`)));
    const labels = [...document.querySelectorAll(".lab")];
    labels.forEach((a, i) => labels.slice(i + 1).forEach((b) => crossed(box(a), box(b)) && faults.push(`"${a.textContent}" over "${b.textContent}"`)));
    const heading = box(document.querySelector("header.hud"));
    for (const button of buttons) if (crossed(box(button), heading)) faults.push(`${key(button)} under the heading`);
    for (const el of document.querySelectorAll("header.hud *, .strip *, .pop, .pop button, .pop input")) {
      if (past(box(el))) faults.push(`${el.tagName.toLowerCase()}.${[...el.classList].join(".")} past the page`);
    }
    return {
      page, scroll: document.documentElement.scrollWidth,
      things: document.querySelectorAll(".thing").length, crew: document.querySelectorAll(".who").length,
      sub: document.querySelector("header.hud .sub")?.textContent ?? null,
      card: document.querySelector(".pop")?.getAttribute("aria-label") ?? null,
      controls: document.querySelectorAll(".pop button, .pop input").length,
      faults: faults.slice(0, 8),
    };
  }).catch(() => null);

// The card a press opened, against the window: where its lamp stood when
// pressed, and every control of the card, each inside the window or not.
const cardInView = (frame) =>
  frame.evaluate(() => {
    const controls = [...document.querySelectorAll(".pop button, .pop input")].map((el) => el.getBoundingClientRect());
    return {
      window: window.innerHeight,
      height: document.documentElement.scrollHeight,
      controls: controls.length,
      outside: controls.filter((b) => b.top < 0 || b.bottom > window.innerHeight).length,
    };
  }).catch(() => null);

async function stepVillageLayout(shell, name, viewport) {
  await onVillage(shell, VILLAGE_LAYOUT, async (_page, shown) => {
    // The waiting question's card opened, so its choices are measured too.
    await shown.frame.locator('.thing[data-card="vl_ask"]').click();
    const drawn = await until(shown.frame, villageLayout, (d) => d.things === 21 && d.crew === 3 && d.controls > 0, "the village's things, its crew and the question's card");
    // The first card closed, which may lie over its neighbours, the second
    // question's lamp is scrolled to the window's top and pressed: its
    // card opens where the window shows it, every control in sight.
    await shown.frame.locator('.pop button[aria-label="Close"]').click();
    const late = shown.frame.locator('.thing[data-card="vl_late"]');
    const lamp = await late.evaluate((el) => {
      window.scrollBy(0, el.getBoundingClientRect().top - 12);
      return Math.round(el.getBoundingClientRect().top);
    });
    await late.click();
    const seen = await until(shown.frame, cardInView, (d) => d.controls > 0, "the second question's card");
    const inView = { lamp, ...seen };
    const held = drawn.faults.length === 0 && drawn.scroll <= drawn.page && /^3 built · 19 open · .+ at work · 2 wait for you$/.test(drawn.sub || "") &&
      inView.height > inView.window && inView.lamp < 60 && inView.outside === 0;
    note("village_layout", name, held, { viewport: `${viewport.width}x${viewport.height}`, ...drawn, in_view: inView });
  });
}

// village_act: a waiting question, a note and a task, each opened by a
// press on what stands for it.
const VILLAGE_ACT = [
  overviewCard("va_q1", 1, { title: "Where should it run?", card_kind: "question", waits: true, question: "q1", asks: "one", choices: ["Netlify", "Fly"] }),
  overviewCard("va_n1", 2, { title: "Old addresses keep working", card_kind: "note" }),
  overviewCard("va_t1", 3, { title: "Ship the site" }),
];

const villageThing = (frame, id) => frame.locator(`.thing[data-card="${id}"]`);

async function stepVillageAct(shell, name, viewport) {
  await onVillage(shell, VILLAGE_ACT, async (page, shown) => {
    const frame = shown.frame;
    await frame.evaluate(installRecorder);
    const hand = viewport.posture === "hand";
    const press = (locator) => (hand ? locator.tap() : locator.click());
    const observed = { viewport: `${viewport.width}x${viewport.height}` };

    // The question's lamp pressed opens its card; a press on a choice of a
    // question that asks one sends its answer. The cards are the stream's answer, not the server's, so
    // the shell refuses it, and the refusal is said in the card.
    let from = (await posts(frame)).length;
    await press(villageThing(frame, "va_q1"));
    const card = frame.getByRole("dialog");
    await press(card.getByRole("button", { name: "Fly" }));
    observed.answer = { sent: await sentSince(frame, from, 1) };
    observed.answer.said = await lib.waitFor(async () => (await card.locator(".reason").textContent({ timeout: 500 }).catch(() => null)) || null,
      { timeoutMs: 10_000, what: "the words in the question's card" }).catch(() => null);
    const answerHeld = JSON.stringify(observed.answer.sent) === JSON.stringify([[{ card: "va_q1", act: "answer", question: "q1", picked: [1] }]]) &&
      typeof observed.answer.said === "string" && observed.answer.said.length > 0;

    // The keyboard: Escape closes the card and gives the lamp its focus
    // back; the note's board opened with Enter and Dismiss pressed with
    // Enter send its dismissal.
    await page.keyboard.press("Escape");
    observed.escape = { cards: await card.count(), focus: await frame.evaluate(() => document.activeElement?.getAttribute("data-card") ?? null) };
    from = (await posts(frame)).length;
    await villageThing(frame, "va_n1").focus();
    await page.keyboard.press("Enter");
    await card.getByRole("button", { name: "Dismiss" }).focus();
    await page.keyboard.press("Enter");
    observed.dismiss = { sent: await sentSince(frame, from, 1) };
    const keyboardHeld = observed.escape.cards === 0 && observed.escape.focus === "va_q1" &&
      JSON.stringify(observed.dismiss.sent) === JSON.stringify([[{ card: "va_n1", act: "dismiss" }]]);

    note("village_act", name, answerHeld && keyboardHeld, observed);
  });
}

// ---- windows ---------------------------------------------------------------------

// Markets's arrangement as the layout tool reads it now (`layout.get` with
// the thread): its revision and its desk tinctures.
async function layoutRead() {
  const answer = await ask({ op: "arrangement", thread: threads.get("markets") });
  if (!OK(answer)) throw new Error(`markets's arrangement could not be read: ${JSON.stringify(answer)}`);
  const doc = answer.ok.document || {};
  const desk = doc.postures && doc.postures.desk;
  return { revision: answer.ok.revision, tinctures: (desk && desk.tinctures) || [] };
}

// An element's box in the page, or null.
const boxOn = (page, selector) =>
  page.$eval(selector, (e) => { const r = e.getBoundingClientRect(); return { x: r.x, y: r.y, width: r.width, height: r.height }; }).catch(() => null);

// The boxes of the elements `selectors` name, by name, each null when
// absent; and, for each name in `hits`, whether the element at that box's
// centre is the element itself or inside it, so nothing stands over it.
const boxesOn = (page, selectors, hits = []) =>
  page.evaluate(({ selectors, hits }) => {
    const out = { boxes: {}, hit: {} };
    for (const [name, selector] of Object.entries(selectors)) {
      const el = document.querySelector(selector);
      const r = el && el.getBoundingClientRect();
      out.boxes[name] = r ? { x: r.x, y: r.y, width: r.width, height: r.height } : null;
      if (r && hits.includes(name)) {
        const at = document.elementFromPoint(r.x + r.width / 2, r.y + r.height / 2);
        out.hit[name] = !!at && (at === el || el.contains(at));
      }
    }
    return out;
  }, { selectors, hits }).catch(() => null);

// Whether box `a` lies inside box `b`, a pixel's rounding allowed.
const within = (a, b) => !!a && !!b && a.x >= b.x - 1 && a.y >= b.y - 1 &&
  a.x + a.width <= b.x + b.width + 1 && a.y + a.height <= b.y + b.height + 1;

// Whether boxes `a` and `b` share any area.
const overlap = (a, b) => !!a && !!b && a.x < b.x + b.width - 1 && b.x < a.x + a.width - 1 &&
  a.y < b.y + b.height - 1 && b.y < a.y + a.height - 1;

// What the hook last told canvas frame `frame` covers it.
async function lastCovered(page, frame) {
  const told = ((await instrument(page)) || { covered: [] }).covered.filter((c) => c.frame === frame);
  return told.length ? told[told.length - 1].rects : null;
}

const near = (a, b, slack = 2) => Math.abs(a - b) <= slack;

// window_drag, tile_narrows, covered_windows: markets carries canvas-full as
// a window over its right half on the desk. Dragged by its title bar, the
// window is written to markets's arrangement and read back through the
// layout tool (`get` with the thread) at a newer revision, at the geometry
// the shell draws; the canvas is told the
// window's rectangle and nothing else. Its tile control tiles it: the
// canvas's frame narrows by the tile's width, and the canvas is told
// nothing covers it. In the hand every tincture is full and markets places
// none: no chrome is drawn and nothing is told covering the canvas.
async function stepWindows(page, name, viewport) {
  const markets = await showCanvas(page, "markets");

  if (viewport.posture === "hand") {
    const grips = await page.$$eval("[data-canvas-grip]", (els) => els.length).catch(() => -1);
    const placed = await page.$$eval('[data-canvas-shown="true"][data-canvas-place="window"], [data-canvas-shown="true"][data-canvas-place="tile"]', (els) => els.length).catch(() => -1);
    const covered = await lib.waitFor(async () => lastCovered(page, markets.id), { timeoutMs: 15_000, what: "markets told what covers it" }).catch(() => null);
    const hand = { posture: "hand", title_bars: grips, windows_and_tiles: placed, covered };
    note("window_drag", name, grips === 0 && placed === 0, hand);
    note("tile_narrows", name, grips === 0 && placed === 0, hand);
    note("covered_windows", name, Array.isArray(covered) && covered.length === 0, hand);
    return;
  }

  const wrapperSel = '[data-canvas-shown="true"][data-canvas-place="window"]';
  await page.waitForSelector(wrapperSel, { timeout: 20_000 });
  const frame = await page.$eval(wrapperSel, (e) => e.getAttribute("data-canvas-frame"));
  const wrapper = `[data-canvas-frame="${frame}"]`;
  const before = await layoutRead();
  // The dock stays above the window: nothing stands over it.
  const reach = await boxesOn(page, { dock: "#canvas-dock" }, ["dock"]);
  const dockOnTop = !!reach && reach.hit.dock === true;

  // Drag the window by its title bar, 200 pixels left and 40 down.
  const title = await boxOn(page, `${wrapper} .canvas-app-name`);
  if (!title) throw new Error("the window's title bar could not be measured");
  const from = { x: title.x + 10, y: title.y + title.height / 2 };
  await page.mouse.move(from.x, from.y);
  await page.mouse.down();
  await page.mouse.move(from.x - 100, from.y + 20, { steps: 6 });
  const shieldMidDrag = await page.$eval(".canvas-shield", (e) => !e.hidden).catch(() => false);
  await page.mouse.move(from.x - 200, from.y + 40, { steps: 6 });
  await page.mouse.up();

  const drawn = await lib.waitFor(async () => {
    const g = await page.$eval(wrapper, (e) => e.getAttribute("data-canvas-geometry")).catch(() => null);
    return g && g !== "5000 0 5000 10000" ? g : null;
  }, { timeoutMs: 15_000, what: "the window drawn where it was dropped" });
  const read = await lib.waitFor(async () => {
    const now = await layoutRead();
    const placed = now.tinctures.find((a) => a.tincture === "t:local.canvas-full");
    const g = placed && placed.geometry;
    return now.revision > before.revision && g && `${g.x} ${g.y} ${g.w} ${g.h}` === drawn ? { revision: now.revision, geometry: g, placement: placed.placement } : null;
  }, { timeoutMs: 20_000, what: "the dragged window read back through the layout tool" }).catch(() => null);

  note("window_drag", name,
    dockOnTop && shieldMidDrag && read !== null && read.placement === "window" && read.geometry.x < 5000,
    { dock_on_top: dockOnTop, dock: reach && reach.boxes.dock, shield_mid_drag: shieldMidDrag, before: { revision: before.revision, geometry: "5000 0 5000 10000" }, drawn, read_back: read });

  // What covers the canvas: the window's rectangle, in the canvas frame's
  // own pixels, and nothing else.
  const canvasFrameSel = `iframe[data-frame-id="${markets.id}"]`;
  const told = await lib.waitFor(async () => {
    const rects = await lastCovered(page, markets.id);
    const win = await boxOn(page, wrapper);
    const canvasBox = await boxOn(page, canvasFrameSel);
    if (!rects || !win || !canvasBox || rects.length !== 1) return null;
    const [r] = rects;
    const expect = {
      x: Math.max(0, win.x - canvasBox.x), y: Math.max(0, win.y - canvasBox.y),
      width: Math.min(win.x + win.width, canvasBox.x + canvasBox.width) - Math.max(win.x, canvasBox.x),
      height: Math.min(win.y + win.height, canvasBox.y + canvasBox.height) - Math.max(win.y, canvasBox.y),
    };
    return near(r.x, expect.x) && near(r.y, expect.y) && near(r.width, expect.width) && near(r.height, expect.height) ? { rects, window: expect } : null;
  }, { timeoutMs: 15_000, what: "the window reported as covering the canvas" }).catch(async () => ({ rects: await lastCovered(page, markets.id), window: null }));

  // Tile it: the canvas's frame narrows by the tile's width, and nothing is
  // reported covering it.
  const area = await boxOn(page, "#canvas-frames");
  await page.click(`${wrapper} [data-canvas-action="tile"]`);
  const tiled = await lib.waitFor(async () => {
    const place = await page.$eval(wrapper, (e) => e.getAttribute("data-canvas-place")).catch(() => null);
    const tile = await boxOn(page, wrapper);
    const canvasBox = await boxOn(page, canvasFrameSel);
    return place === "tile" && tile && canvasBox && near(canvasBox.width, area.width - tile.width) ? { tile, canvas: canvasBox } : null;
  }, { timeoutMs: 15_000, what: "the tile narrowing the canvas's frame" }).catch(() => null);
  const coveredAfterTile = await lib.waitFor(async () => {
    const rects = await lastCovered(page, markets.id);
    return Array.isArray(rects) && rects.length === 0 ? rects : null;
  }, { timeoutMs: 10_000, what: "nothing reported covering the canvas beside a tile" }).catch(async () => lastCovered(page, markets.id));

  note("tile_narrows", name, tiled !== null,
    { area_width: area && area.width, tile: tiled && tiled.tile, canvas_frame: tiled && tiled.canvas });
  note("covered_windows", name,
    told.window !== null && Array.isArray(coveredAfterTile) && coveredAfterTile.length === 0,
    { window_over_canvas: told, beside_a_tile: coveredAfterTile });

  // The shell's own write of the tile lands before the proof's arrangement
  // replaces it, so no write of the shell's, retried over a newer revision,
  // tiles it again afterwards.
  await lib.waitFor(async () => {
    const now = await layoutRead();
    return now.tinctures.some((a) => a.tincture === "t:local.canvas-full" && a.placement === "tile") ? true : null;
  }, { timeoutMs: 20_000, what: "the tile written to markets's arrangement" }).catch(() => null);
  await arrange("markets", BASE_THREADS.find((t) => t.name === "markets").postures);
}

// frame_kept: a tincture's frame is never moved or loaded again as it is
// raised, tiled, made full and made a window again. markets's window is
// marked in the page, raised from the dock, tiled and made full with its
// controls and made a window again with Ctrl+Alt+ArrowDown; after each, its
// iframe is the element marked, under the same frame id, and has loaded no
// more than before. In the hand every tincture is full and markets places none.
async function stepFrameKept(page, name, viewport) {
  await showCanvas(page, "markets");
  if (viewport.posture === "hand") {
    const placed = await page.$$eval('[data-canvas-shown="true"][data-canvas-place="window"]', (els) => els.length).catch(() => -1);
    note("frame_kept", name, placed === 0, { posture: "hand", windows: placed });
    return;
  }

  const wrapperSel = '[data-canvas-shown="true"][data-canvas-place="window"]';
  await page.waitForSelector(wrapperSel, { timeout: 20_000 });
  const frame = await page.$eval(wrapperSel, (e) => e.getAttribute("data-canvas-frame"));
  const wrapper = `[data-canvas-frame="${frame}"]`;
  const ref = "t:local.canvas-full";
  const loadsOf = async () => ((await instrument(page)) || { loads: [] }).loads.filter((l) => l.frame === frame).length;
  await lib.waitFor(async () => (await loadsOf()) >= 1 || null,
    { timeoutMs: 20_000, what: "the window's frame loaded" });

  const mark = `kept-${Date.now()}`;
  await page.$eval(`iframe[data-frame-id="${frame}"]`, (el, value) => { el.__proofMark = value; }, mark);
  const loads = await loadsOf();

  // The iframe after a gesture: the wrapper standing as `place`, which the
  // gesture asked for, and the element marked, under its frame id, with no
  // new load. A placement that never happens fails the step.
  const kept = async (gesture, place) => {
    await lib.waitFor(async () => (await page.$eval(wrapper, (e) => e.getAttribute("data-canvas-place")).catch(() => null)) === place || null,
      { timeoutMs: 15_000, what: `the tincture standing as ${place} after ${gesture}` }).catch(() => null);
    await page.waitForTimeout(500);
    const same = await page.$eval(`iframe[data-frame-id="${frame}"]`, (el, value) => el.__proofMark === value, mark).catch(() => false);
    const now = await loadsOf();
    const stands = await page.$eval(wrapper, (e) => e.getAttribute("data-canvas-place")).catch(() => null);
    return { gesture, asked: place, place: stands, same_element: same, loads: now, held: stands === place && same && now === loads };
  };

  const seen = [];
  await page.click(`#canvas-dock-apps [data-canvas-dock-app="${ref}"]`);
  seen.push(await kept("raise", "window"));
  await page.click(`${wrapper} [data-canvas-action="tile"]`);
  seen.push(await kept("tile", "tile"));
  await page.click(`${wrapper} [data-canvas-action="full"]`);
  seen.push(await kept("full", "full"));
  await page.keyboard.press("Control+Alt+ArrowDown");
  seen.push(await kept("window", "window"));

  note("frame_kept", name, seen.every((s) => s.held), { frame, loads_before: loads, after: seen });

  // The shell's own writes land before the proof's arrangement replaces
  // them.
  await lib.waitFor(async () => {
    const now = await layoutRead();
    return now.tinctures.some((a) => a.tincture === ref && a.placement === "window") ? true : null;
  }, { timeoutMs: 20_000, what: "the window written to markets's arrangement" }).catch(() => null);
  await arrange("markets", BASE_THREADS.find((t) => t.name === "markets").postures);
}

// hidden_canvas: a hidden canvas reads and acts on nothing. The probe is
// shown and reading its stream, and tags each feed event with the state the
// shell last told it; switched away, once it has heard `frozen` no stream
// open of it is sent over its stream connection, a new feed result reaches it not, and an
// `open` it sends is dropped (counted in the frame's data-dropped, never
// received by the shell), a count that outlives the next switch, which
// draws every frame again, the hidden one's iframe included; switched
// back, its stream refreshes to the new result, and no feed event it ever
// read is tagged `frozen`. Nothing here reads the page's own timer as proof
// it stopped.
async function stepHiddenCanvas(page, name) {
  const probe = await showCanvas(page, "probe");
  const before = await until(probe.frame, probeState, (s) => s.stream.settled && s.stream.events >= 1 && s.candles === 6 && s.told === "live", "the probe reading its stream");
  const from = (await instrument(page)).receipts.length;
  const droppedBefore = Number((await canvasFrame(page, probe.id)).dropped);

  // Switched away, the probe's frame is frozen, and the probe hears it.
  await showCanvas(page, "start");
  const frozen = await canvasFrame(page, probe.id);
  await until(frozen.frame, probeState, (s) => s.told === "frozen", "the hidden probe hearing it is frozen");
  const sentMark = await frozen.frame.evaluate(() => window.__socketSends.length);

  // A new result published while the probe is hidden reaches its closed
  // stream not.
  const accepted = await ask({ op: "accept", feed: "candles", data: { symbol: "BTC", price: 7, change: null, at: new Date().toISOString().replace(/\.\d+Z$/, "Z"), candles: candles("BTC") } });
  await sleep(1500);
  const whileHidden = await probeState(frozen.frame);

  // An open the hidden probe sends is dropped by the bridge, never received.
  await frozen.frame.evaluate(() => window.__probe && window.__probe.open());
  await sleep(500);
  const droppedAfterOpen = Number((await canvasFrame(page, probe.id)).dropped);
  const openReceipts = receiptsOf(await instrument(page), from, probe.id, "open");
  const openForwarded = openReceipts.filter((r) => r.dropped === false).length;

  // Another switch while the probe stays hidden draws every frame again,
  // which patches the probe's iframe to the view's attributes: its count
  // stays. The patch is watched on the iframe, so the record says whether
  // one came.
  await page.evaluate((id) => {
    const el = document.querySelector(`iframe[data-frame-id="${id}"]`);
    const seen = [];
    const observer = new MutationObserver((records) => { for (const r of records) seen.push(r.attributeName); });
    observer.observe(el, { attributes: true });
    window.__probePatch = { seen, observer };
  }, probe.id);
  await showCanvas(page, "markets");
  const patch = await page.evaluate(() => {
    const { seen, observer } = window.__probePatch;
    observer.disconnect();
    delete window.__probePatch;
    return { patched: seen.length > 0, attributes: [...new Set(seen)] };
  });
  const droppedAfterSwitch = Number((await canvasFrame(page, probe.id)).dropped);

  // The probe asks for its stream again on a timer while it is hidden; no
  // subscription of it left the frame since it heard `frozen`.
  const opensWhileHidden = await frozen.frame.evaluate((mark) =>
    window.__socketSends.slice(mark).filter((m) => m.type === "subscribe").length, sentMark);

  // Switched back, its stream refreshes to the new result.
  const back = await showCanvas(page, "probe");
  const after = await until(back.frame, probeState, (s) => s.stream.settled && s.stream.events > whileHidden.stream.events && s.revision === accepted.revision, "the probe's stream refreshed on return");

  note("hidden_canvas", name,
    back.id === probe.id && frozen.state === "frozen" &&
      whileHidden.stream.events === before.stream.events && whileHidden.revision === before.revision &&
      opensWhileHidden === 0 &&
      droppedAfterOpen === droppedBefore + 1 && openForwarded === 0 && droppedAfterSwitch === droppedAfterOpen &&
      after.stream.events > whileHidden.stream.events && after.revision === accepted.revision &&
      after.tagged.frozen === 0 && after.tagged.none === 0 && after.tagged.live === after.stream.events,
    {
      before: { events: before.stream.events, revision: before.revision, tagged: before.tagged },
      while_hidden: {
        frame: frozen.state,
        told: whileHidden.told,
        new_result_accepted_revision: accepted.revision,
        events: whileHidden.stream.events,
        revision: whileHidden.revision,
        stream_event_reached_it: whileHidden.stream.events !== before.stream.events,
        ...(whileHidden.stream.events !== before.stream.events && { events_met: whileHidden.heard.slice(before.stream.events) }),
        stream_subscriptions_sent: opensWhileHidden,
        open_received: openReceipts.length,
        open_dropped: droppedAfterOpen - droppedBefore,
        open_forwarded: openForwarded,
        after_another_switch: { patched: patch.patched, attributes: patch.attributes, dropped_kept: droppedAfterSwitch === droppedAfterOpen },
        tagged: whileHidden.tagged,
      },
      shown_again: { same_frame: back.id === probe.id, told: after.told, events: after.stream.events, refresh: after.stream.refresh, revision: after.revision, tagged: after.tagged },
      tagged_frozen: after.tagged.frozen,
    });
  await showCanvas(page, "start");
}

function candles(symbol) {
  const now = Date.now();
  return Array.from({ length: 4 }, (_unused, i) => {
    const o = 100 + i;
    return { t: new Date(now - (4 - i) * 3_600_000).toISOString().replace(/\.\d+Z$/, "Z"), o, h: o + 2, l: o - 1, c: o + 1 };
  });
}

// validation_failures: canvas-broken's 1.0.0 is validated and working; a
// later version that never becomes ready is recorded `not_ready`, and one
// that dies before ready is recorded `died`; each reads a stream 1.0.0 does
// not, and once its validation fails the working version, 1.0.0, opens on
// the thread as it stands.
async function stepValidationFailures(page, name) {
  const first = await showCanvas(page, "broken");
  await until(first.frame, rootText, (t) => t === "broken 1.0.0", "canvas-broken 1.0.0 drawn");
  const start = await versions("canvas-broken");
  await showCanvas(page, "start");

  // Each later version is shown on a new workspace thread that names
  // canvas-broken, the first after the daily thread, one chord from it:
  // showCanvas makes the move and waits for the shell to take it before it
  // reads which thread is shown, so no second chord follows a move the
  // shell has not yet made.
  const outcomes = {};
  for (const [id, kind, feed, outcome] of [["brk1", "broken-quiet", "broken-quiet", "not_ready"], ["brk2", "broken-die", "broken-die", "died"]]) {
    const written = await ask({ op: "write", canvas: "canvas-broken", kind, desktop: { feeds: [feed] } });
    if (!OK(written)) throw new Error(`canvas.write refused canvas-broken: ${JSON.stringify(written)}`);
    await makeThread(id, "t:local.canvas-broken");
    const from = (await instrument(page)).receipts.length;
    const shown = await showCanvas(page, id);
    await until(shown.frame, rootText, (t) => t === `broken ${start.working}`, "the working version opened");
    const marks = await instrument(page);
    const after = await versions("canvas-broken");
    outcomes[kind] = {
      version: written.ok.version,
      validation: { readies: receiptsOf(marks, from, null, "ready").filter((r) => r.frame !== shown.id).length, failed: receiptsOf(marks, from, null, "failed").filter((r) => r.frame !== shown.id).length },
      recorded: after.failed,
      working: after.working,
      opened: await rootText(shown.frame),
      fallback_line: await notice(page),
      expected: outcome,
    };
    await showCanvas(page, "start");
    await archiveThread(page, id);
  }

  const quiet = outcomes["broken-quiet"];
  const die = outcomes["broken-die"];
  const stayed = (o) => o.fallback_line === null;
  note("validation_failures", name,
    start.working === "1.0.0" &&
      quiet.validation.readies === 0 && quiet.validation.failed === 0 && quiet.recorded && quiet.recorded.version === quiet.version && quiet.recorded.outcome === "not_ready" && quiet.working === "1.0.0" && stayed(quiet) && quiet.opened === "broken 1.0.0" &&
      die.validation.readies === 0 && die.validation.failed === 1 && die.recorded && die.recorded.version === die.version && die.recorded.outcome === "died" && die.working === "1.0.0" && stayed(die) && die.opened === "broken 1.0.0",
    { first: { working: start.working }, not_ready: quiet, died: die });
}

// crash_fallback: a version that becomes ready is validated and activated,
// then its live frame dies after ready(): the page reloads itself, a second
// load of its frame (desktop.md section 6: a live canvas falls back when its
// frame dies, not when its page throws), and no `failed` reaches the shell.
// The shipped canvas shows in its place, the window over it on the desk
// stays open, the same frame, and Aqua is as it was; the dock says the
// canvas stopped and nothing lies over the canvas, so a window at its top
// left keeps every control of its title bar; its press opens the notice,
// which offers to try again and the kept version. On the desk, with Aqua's
// panel open beside the strip and the window minimised, its chip and the notice's offers
// stay in reach (`fallenBesideDocked`). Restoring the kept version restores
// it, the notice goes, and the kept version opens.
async function stepCrashFallback(page, name, viewport) {
  const written = await ask({ op: "write", canvas: "canvas-broken", kind: "broken-crash", desktop: { feeds: ["broken-crash"] } });
  if (!OK(written)) throw new Error(`canvas.write refused canvas-broken: ${JSON.stringify(written)}`);
  const before = await versions("canvas-broken");
  const desk = viewport.posture === "desk";
  // The crashing version is shown on a new workspace thread that names
  // canvas-broken, with canvas-full as its window on the desk, the first
  // after the daily thread, one chord from it.
  await showCanvas(page, "start");
  await makeThread("crash", "t:local.canvas-broken", { desk: { tinctures: windowed }, hand: { tinctures: [] } });
  const start = await instrument(page);
  const from = start.receipts.length;
  const loadsFrom = start.loads.length;
  await moveToward(page, "crash");
  const windowBefore = desk ? await lib.waitFor(() => shownWindow(page), { timeoutMs: 30_000, what: "the crash canvas's window" }) : null;
  const aquaBefore = await aquaState(page);
  const line = await fallbackNotice(page, 40_000);
  // The dock says it, among what waits for the person and under nothing;
  // the notice itself is closed. Each control of a window at the canvas's
  // top left is found by the browser's hit test.
  const strip = await boxesOn(page, { button: "#canvas-dock-waits #canvas-notice", dock: "#canvas-dock" }, ["button"]);
  const said = {
    words: await page.$eval("#canvas-notice", (el) => el.innerText.trim()),
    in_the_dock: within(strip.boxes.button, strip.boxes.dock), reached: strip.hit.button,
    closed: (await page.$("#system-layer-desktop-notice:popover-open")) === null, title_bar: null,
  };
  if (desk) {
    const place = async (geometry) => {
      await arrange("crash", { desk: { tinctures: [{ ...windowed[0], geometry }] }, hand: { tinctures: [] } });
      const at = `${geometry.x} ${geometry.y} ${geometry.w} ${geometry.h}`;
      await page.waitForSelector(`[data-canvas-shown="true"][data-canvas-geometry="${at}"]`, { timeout: 10_000 });
    };
    await place({ x: 0, y: 0, w: 4000, h: 10000 });
    said.title_bar = await reachedUnder(page, '[data-canvas-shown="true"] .canvas-titlebar', "button");
    await place(windowed[0].geometry);
  }
  said.held = said.words === "Canvas stopped" && said.in_the_dock && said.reached === true && said.closed &&
    (!desk || (said.title_bar.controls.length === 5 && said.title_bar.controls.every((c) => c.hit)));
  const marks = await instrument(page);
  // The loads of each frame since the switch, by place: the validation
  // frame loads once; the live canvas frame, which reloaded itself, twice;
  // the shipped canvas in its place once.
  const loadsOf = (place) => {
    const by = {};
    for (const l of marks.loads.slice(loadsFrom).filter((l) => l.place === place)) by[l.frame] = (by[l.frame] || 0) + 1;
    return Object.values(by);
  };
  const reloaded = loadsOf("canvas").filter((n) => n >= 2).length;
  const activated = await versions("canvas-broken");
  const inPlace = await showCanvas(page, "crash");
  const drawn = await until(inPlace.frame, shippedDrawing, (d) => d.title !== "", "the shipped canvas in the crash canvas's place");
  const windowAfter = desk ? await shownWindow(page) : null;
  const aquaAfter = await aquaState(page);
  const kept = line.offers.find((o) => o.offer === "kept");
  const docked = desk ? await fallenBesideDocked(page, windowAfter) : null;
  await openNotice(page);
  await page.click('#system-layer-desktop-notice button[phx-value-offer="kept"]');
  await lib.waitFor(async () => ((await notice(page)) === null ? true : null), { timeoutMs: 20_000, what: "the fallback's notice gone" });
  const shown = await showCanvas(page, "crash");
  const text = await until(shown.frame, rootText, (t) => t === `broken ${before.working}`, "the kept version opened");
  const restored = await versions("canvas-broken");
  await showCanvas(page, "start");
  await archiveThread(page, "crash");

  const windowKept = !desk || (!!windowBefore && !!windowAfter && windowAfter.id === windowBefore.id && windowAfter.state === "live");
  note("crash_fallback", name,
    activated.working === written.ok.version && activated.kept === before.working &&
      receiptsOf(marks, from, null, "ready").length >= 1 && reloaded === 1 &&
      receiptsOf(marks, from, null, "failed").length === 0 &&
      line.text.startsWith("Your canvas stopped. Showing the standard one.") && said.held &&
      !!kept && kept.label === "Restore the last working one" && line.offers.map((o) => o.offer).join(",") === "retry,kept" &&
      drawn.title !== "" && windowKept && JSON.stringify(aquaAfter) === JSON.stringify(aquaBefore) &&
      (!desk || (docked !== null && docked.held)) &&
      restored.working === before.working && restored.kept === written.ok.version && text === `broken ${before.working}`,
    {
      activated: { version: written.ok.version, working: activated.working, kept: activated.kept, validation_readies: receiptsOf(marks, from, null, "ready").length },
      crashed: { canvas_frame_loads: loadsOf("canvas"), validation_frame_loads: loadsOf("validation"), canvas_frames_loaded_twice: reloaded, failed_verbs: receiptsOf(marks, from, null, "failed").length },
      in_the_dock: said,
      fallback: { line: line.text, offers: line.offers.map((o) => o.offer), kept_offer: kept && kept.label, in_place: drawn.title, window: desk ? { before: windowBefore, after: windowAfter, kept: windowKept } : "none in the hand", aqua: { before: aquaBefore, after: aquaAfter } },
      restored: { working: restored.working, kept: restored.kept, opened: text },
      beside_docked: docked,
    });
}

// canvas-full opened full over the daily thread by the shipped canvas's
// open, as app_over_canvas opens it, once its
// page is drawn: its frame id, element and Playwright frame, and its
// request button's centre. The open places it as the daily thread's
// arrangement says, full in the hand and on the desk full or a window as
// earlier steps left it, so a window is made full by its own Full, as a
// person makes it: the same frame, standing full.
async function openFull(page) {
  const start = await showCanvas(page, "start");
  await until(start.frame, shippedDrawing, (d) => d.title !== "", "the shipped canvas drawn");
  await openOver(page, start, "canvas-full");
  const full = await lib.waitFor(async () => {
    for (const el of await page.$$('[data-canvas-shown="true"] iframe')) {
      const frame = await el.contentFrame();
      const drawn = frame ? await frame.evaluate(() => document.body && document.body.dataset.drawn === "yes" && !!window.__app).catch(() => false) : false;
      if (drawn) return { id: await el.getAttribute("data-frame-id"), el, frame };
    }
    return null;
  }, { timeoutMs: 20_000, what: "canvas-full opened" });
  const wrapper = `[data-canvas-frame="${full.id}"]`;
  const placeOf = () => page.$eval(wrapper, (e) => e.getAttribute("data-canvas-place")).catch(() => null);
  if ((await placeOf()) !== "full") await page.click(`${wrapper} [data-canvas-action="full"]`);
  await lib.waitFor(async () => ((await placeOf()) === "full" ? true : null),
    { timeoutMs: 15_000, what: "canvas-full opened full" });
  const request = await centerOf(full.frame.locator("#request"));
  if (!request) throw new Error("canvas-full's request button could not be measured");
  return { ...full, request };
}

// The full app closed by its capsule's Close, and the daily thread's
// canvas shown live again.
async function closeFull(page, full) {
  await page.locator('button[phx-click="close_active_tincture"]:visible').click();
  await lib.waitFor(async () => ((await page.$(`iframe[data-frame-id="${full.id}"]`)) ? null : true), { timeoutMs: 15_000, what: "canvas-full closed" });
  await showCanvas(page, "start");
}

// request: an app asks the person to rename a schedule the app set
// (`fixture.exs` `schedule`), from a button the
// person clicks in canvas-full, opened full over the daily thread
// (openFull). Each ask raises the system layer's request prompt in the
// shell's own page, naming the operation and the app that asked, and
// nothing of it in the app's document; the page performs nothing. Asked
// three times: refused, the schedule keeps its name and the app hears
// `refused` `declined`; left undecided, its expiry fires (`fixture.exs`
// `expire`, the shell's own timer's message sent early), the prompt is
// withdrawn, the name stays and the app hears `cancelled` `expired`;
// approved, the schedule is renamed, the app hears `approved` and the card
// says what it did, with nothing left to approve, until the person closes
// it. Each decision follows the request's id, which the app heard first.
async function stepRequest(page, name) {
  const full = await openFull(page);
  const made = await ask({ op: "schedule", name: `proof-request-${name}` });
  if (!made || !made.id) throw new Error(`the request step's schedule was not made: ${JSON.stringify(made)}`);
  const renamed = `proof-renamed-${name}`;
  await full.frame.evaluate(([id, to, read]) => window.__app.target(id, to, read), [made.id, renamed, made.definition]);

  const decisions = () => full.frame.evaluate(() => window.__app.decisions());
  const nameNow = async () => ((await ask({ op: "schedule_name", id: made.id })) || {}).name;

  // One ask from the person's click: the prompt it raised, what it says,
  // and whether the app's document holds any of it.
  const askOnce = async (n) => {
    // The app's frame was just made full: the click waits for the pointer
    // to reach its button, which a frame's process hears only once its
    // drawing has reached the browser's hit test.
    await lib.pointerReaches(page, full.frame, "#request");
    await page.mouse.click(full.request.x, full.request.y);
    const raised = await lib.waitFor(async () => {
      const p = await prompt(page);
      return p && p.kind === "request" ? p : null;
    }, { timeoutMs: 20_000, what: `request ${n}'s prompt in the system layer` }).catch(() => null);
    const text = await page.$eval("#system-layer-desktop-dialog", (d) => d.textContent).catch(() => "");
    const requested = await lib.waitFor(async () => {
      const all = await decisions();
      return all.length >= n && all[n - 1].requested ? all[n - 1].requested : null;
    }, { timeoutMs: 15_000, what: `request ${n}'s id heard by the app` }).catch(() => null);
    const inApp = await full.frame.evaluate(() => document.querySelector('[data-kind="request"], #system-layer-desktop-dialog') !== null).catch(() => null);
    return {
      raised: raised !== null,
      names: /change the schedule/.test(text) && /canvas-full/.test(text) && text.includes(renamed),
      requested,
      in_app: inApp,
    };
  };
  const decided = (n) => lib.waitFor(async () => {
    const all = await decisions();
    return all.length >= n && all[n - 1].decision ? all[n - 1].decision : null;
  }, { timeoutMs: 20_000, what: `request ${n}'s decision heard by the app` }).catch(() => null);
  const gone = () => lib.waitFor(async () => ((await prompt(page)) === null ? true : null), { timeoutMs: 15_000, what: "the request prompt gone" }).then(() => true, () => false);

  const refusedAsk = await askOnce(1);
  if (refusedAsk.raised) await page.click('#system-layer-desktop-dialog button[data-test="request-refuse"]');
  const refused = await decided(1);
  const refusedGone = await gone();
  const afterRefused = await nameNow();

  const expiredAsk = await askOnce(2);
  const fired = await ask({ op: "expire" });
  const expired = await decided(2);
  const expiredGone = await gone();
  const afterExpired = await nameNow();

  const approvedAsk = await askOnce(3);
  if (approvedAsk.raised) await page.click('#system-layer-desktop-dialog button[data-test="request-approve"]');
  const approved = await decided(3);
  const done = await lib.waitFor(() => page.$eval('#system-layer-desktop-dialog [data-test="request-done"]', (d) => d.textContent).catch(() => null),
    { timeoutMs: 15_000, what: "the approved request's card saying what it did" }).catch(() => null);
  const offersApprove = (await page.$('#system-layer-desktop-dialog button[data-test="request-approve"]')) !== null;
  if (done !== null) await page.click('#system-layer-desktop-dialog button[data-test="prompt-dismiss"]');
  const approvedGone = await gone();
  const afterApproved = await nameNow();

  const asked = (a) => a.raised && a.names && a.in_app === false && typeof a.requested === "string";
  note("request", name,
    asked(refusedAsk) && refused && refused.outcome === "refused" && refused.reason === "declined" && refusedGone && afterRefused === `proof-request-${name}` &&
      asked(expiredAsk) && fired && Array.isArray(fired.expired) && fired.expired.includes(expiredAsk.requested) &&
      expired && expired.outcome === "cancelled" && expired.reason === "expired" && expiredGone && afterExpired === `proof-request-${name}` &&
      asked(approvedAsk) && approved && approved.outcome === "approved" && done !== null && done.includes(renamed) && !offersApprove &&
      approvedGone && afterApproved === renamed,
    {
      refused: { ...refusedAsk, decision: refused, prompt_gone: refusedGone, name_after: afterRefused },
      expired: { ...expiredAsk, fired: fired && fired.expired, decision: expired, prompt_gone: expiredGone, name_after: afterExpired },
      approved: { ...approvedAsk, decision: approved, says_done: done, offers_approve: offersApprove, prompt_gone: approvedGone, name_after: afterApproved },
    });
  await closeFull(page, full);
}

// ---- the system card's hold (F5) ---------------------------------------------
//
// A card's buttons take no press until a moment after it is drawn, and
// after the next card in the queue takes its place (system_layer/state.js):
// the second click of a person's double click, meant for what raised the
// card, lands on the card and decides nothing.

// A recorder on the shell's page: when the system layer opens and closes,
// and each pointerdown and click on the page with the system layer control
// it landed on, on the wall clock the proof's own clock shares.
const cardRecorder = (layerId) => `(() => {
  if (window.__cardRec) return;
  const rec = (window.__cardRec = { opens: [], closes: [], inputs: [] });
  const layer = document.getElementById(${JSON.stringify(layerId)});
  if (!layer) return;
  let open = layer && layer.dataset.open === "true";
  new MutationObserver(() => {
    const now = layer && layer.dataset.open === "true";
    if (now !== open) (now ? rec.opens : rec.closes).push(Date.now());
    open = now;
  }).observe(layer, { attributes: true, attributeFilter: ["data-open"] });
  for (const type of ["pointerdown", "click"]) {
    document.addEventListener(type, (event) => {
      const control = event.target && event.target.closest ? event.target.closest("[data-test], [data-choice]") : null;
      rec.inputs.push({ type, at: Date.now(), trusted: event.isTrusted, control: control ? (control.dataset.choice || control.dataset.test) : (event.target && event.target.tagName) });
    }, true);
  }
})()`;
const cardRec = (page) => page.evaluate(() => JSON.parse(JSON.stringify(window.__cardRec || null)));

// The person's double-click at (x, y): down and up, `gapMs`, down and up,
// with the wall clock of the first down.
async function doubleClick(page, x, y, gapMs) {
  await page.mouse.move(x, y);
  const at = Date.now();
  await page.mouse.down();
  await page.mouse.up();
  await sleep(gapMs);
  await page.mouse.down();
  await page.mouse.up({ clickCount: 2 });
  return at;
}

// card_double_click (F5): canvas-full, opened full over the daily thread
// (openFull), asks the person to rename its schedule from a button that asks
// on its pointerdown, placed over the point where the request card's
// Approve is drawn, which the full app covers and no window does. The
// person double-clicks there, the second click `gap` after the first. At
// every gap the card opens after the first press and the second click
// lands on its Approve while the buttons hold: nothing is decided, the
// card still asks and the schedule keeps its name. Each card is then
// refused by a click once its buttons take presses.
const DOUBLE_GAPS_MS = [80, 150, 250, 400];
async function stepCardDoubleClick(page, name) {
  const full = await openFull(page);
  await cardDoubleClick(page, name, full);
  await closeFull(page, full);
}

async function cardDoubleClick(page, name, full) {
  const kept = `proof-double-${name}`;
  const made = await ask({ op: "schedule", name: kept });
  if (!made || !made.id) throw new Error(`the double-click step's schedule was not made: ${JSON.stringify(made)}`);
  await full.frame.evaluate(([id, to, read]) => window.__app.target(id, to, read), [made.id, `proof-double-renamed-${name}`, made.definition]);
  await page.evaluate(cardRecorder("system-layer-desktop"));
  const decisions = () => full.frame.evaluate(() => window.__app.decisions());
  const raisedCard = () => lib.waitFor(async () => {
    const p = await prompt(page);
    return p && p.kind === "request" ? p : null;
  }, { timeoutMs: 20_000, what: "the request card" });
  const gone = () => lib.waitFor(async () => ((await prompt(page)) === null ? true : null), { timeoutMs: 15_000, what: "the request card gone" }).then(() => true, () => false);
  const refuse = '#system-layer-desktop-dialog button[data-test="request-refuse"]';

  // Where Approve is drawn: one ordinary ask, measured, refused, once the
  // pointer reaches the button of the frame just made full.
  await lib.pointerReaches(page, full.frame, "#request");
  await page.mouse.click(full.request.x, full.request.y);
  await raisedCard();
  const approve = await page.$('#system-layer-desktop-dialog button[data-test="request-approve"]').then((el) => el && el.boundingBox());
  await page.click(refuse);
  await gone();
  if (!approve) throw new Error("the request card's Approve could not be measured");
  const point = { x: approve.x + approve.width / 2, y: approve.y + approve.height / 2 };
  // The app's frame, and no window or other element, is under the point.
  const under = await page.evaluate(([x, y]) => {
    const el = document.elementFromPoint(x, y);
    return el ? (el.tagName === "IFRAME" ? `frame ${el.getAttribute("data-frame-id")}` : el.tagName) : null;
  }, [point.x, point.y]);
  const frameBox = await full.el.boundingBox();
  if (under !== `frame ${full.id}` || !frameBox) {
    note("card_double_click", name, false, { approve: point, frame: frameBox, under, expected: `frame ${full.id}` });
    return;
  }
  await full.frame.evaluate(([x, y]) => window.__app.placeRequestDown(x, y), [point.x - frameBox.x, point.y - frameBox.y]);

  const trials = {};
  for (const gap of DOUBLE_GAPS_MS) {
    // The card just refused drew over the frame: the first press waits
    // for the pointer to reach the frame's own button again.
    await lib.pointerReaches(page, full.frame, "#request-down");
    const before = (await decisions()).length;
    const rec0 = await cardRec(page);
    const at = await doubleClick(page, point.x, point.y, gap);
    await sleep(2500);
    const rec1 = await cardRec(page);
    const mine = (await decisions()).slice(before);
    const opened = rec1.opens.slice(rec0.opens.length).find((t) => t >= at) ?? null;
    const inputs = rec1.inputs.slice(rec0.inputs.length).map((i) => ({ ...i, at: i.at - at }));
    const stillOpen = await prompt(page);
    const trial = {
      requests_raised: mine.length,
      card_opened_after_first_press_ms: opened === null ? null : opened - at,
      second_click_on_approve: inputs.some((i) => i.type === "click" && i.control === "request-approve" && opened !== null && i.at >= opened - at),
      shell_inputs: inputs,
      card_open_after: stillOpen ? stillOpen.kind : null,
      decision_meanwhile: mine.length ? mine[0].decision : null,
      name_after: ((await ask({ op: "schedule_name", id: made.id })) || {}).name,
    };
    // The card takes a press once its buttons no longer hold: refused.
    if (stillOpen && stillOpen.kind === "request") await page.click(refuse).catch(() => null);
    trial.card_gone_after_refuse = await gone();
    trial.decision_after_refuse = mine.length === 0 ? null : await lib.waitFor(async () => {
      const all = await decisions();
      return all.length > before && all[before].decision ? all[before].decision : null;
    }, { timeoutMs: 20_000, what: "the refused request's decision heard by the app" }).catch(() => null);
    trials[`gap_${gap}ms`] = trial;
  }
  const held = Object.values(trials).every((t) =>
    t.requests_raised === 1 && t.card_opened_after_first_press_ms !== null && t.second_click_on_approve &&
    t.card_open_after === "request" && t.decision_meanwhile === null && t.name_after === kept &&
    t.card_gone_after_refuse && t.decision_after_refuse && t.decision_after_refuse.outcome === "refused");
  note("card_double_click", name, held, { approve: point, trials });
}

// question_double_click (F5): two questions of one reagent queued for the
// person (the fixture opens them, as a run's asks with no runner), and the
// person double-clicks "Always" on the first card once its buttons take
// presses. A question's card is drawn by a page's listening layer, never
// by the canvas shell's own (system_layer.ex), so the person meets it on a
// page of the console: Schedules, opened in a tab of its own. At each gap
// the first click allows the first question, the second card takes its
// place, and the second click, on whatever of that card is under the
// pointer, decides nothing while its buttons hold: the second question
// still waits and its card still shows.
const QUESTION_GAPS_MS = [120, 300];
async function stepQuestionDoubleClick(page, name) {
  const tab = await page.context().newPage();
  try {
    await tab.goto(`${SHELL_URL}/schedules`);
    await tab.waitForSelector("#system-layer", { state: "attached", timeout: 30_000 });
    await tab.evaluate(cardRecorder("system-layer"));
    const dialog = "#system-layer-dialog";
    const shownRef = () => tab.$eval(`${dialog} section[data-test="question"]`, (s) => s.dataset.ref).catch(() => null);
    const open = () => tab.evaluate(() => {
      const layer = document.getElementById("system-layer");
      return !!layer && layer.dataset.open === "true";
    }).catch(() => false);
    const trials = {};
    for (const gap of QUESTION_GAPS_MS) {
      // A reagent of each trial's own: an "Always" a trial records would
      // answer the next trial's question of the same action as it is asked.
      const opened = await ask({ op: "questions", name: `question-target-${name}-${gap}` });
      const qs = opened && opened.questions;
      if (!Array.isArray(qs) || qs.length !== 2) throw new Error(`the fixture opened no two questions: ${JSON.stringify(opened)}`);
      const refs = qs.map((q) => q.ref);
      try {
        const first = await lib.waitFor(async () => {
          const ref = (await open()) ? await shownRef() : null;
          return ref && refs.includes(ref) ? ref : null;
        }, { timeoutMs: 20_000, what: "the first question's card" });
        const alwaysSel = `${dialog} button[data-choice="allow_always_this_caller"]`;
        await tab.waitForSelector(`${alwaysSel}:not([aria-disabled="true"])`, { timeout: 10_000 });
        const always = await tab.$(alwaysSel).then((el) => el && el.boundingBox());
        if (!always) throw new Error("the question card's Always could not be measured");
        const rec0 = await cardRec(tab);
        const at = await doubleClick(tab, always.x + always.width / 2, always.y + always.height / 2, gap);
        await sleep(2500);
        const rec1 = await cardRec(tab);
        const after = (await open()) ? await shownRef() : null;
        const states = await ask({ op: "question_state", refs: JSON.stringify(refs) });
        const stateOf = (ref) => (((states && states.questions) || []).find((s) => s.ref === ref) || {}).state ?? null;
        const second = refs.find((ref) => ref !== first);
        trials[`gap_${gap}ms`] = {
          first_shown: first === refs[0] ? "first asked" : "second asked",
          first_state: stateOf(first),
          second_state: stateOf(second),
          shown_after: after === null ? null : after === first ? "the same question" : after === second ? "the other question" : "another",
          shell_inputs: rec1.inputs.slice(rec0.inputs.length).map((i) => ({ ...i, at: i.at - at })),
        };
      } finally {
        await ask({ op: "questions_end", runs: JSON.stringify(qs.map((q) => ({ execution_id: q.execution_id, attempt_id: q.attempt_id }))) });
        await lib.waitFor(async () => ((await open()) ? null : true), { timeoutMs: 15_000, what: "the question cards gone" }).catch(() => null);
      }
    }
    const held = Object.values(trials).every((t) =>
      t.first_state === "allowed" && t.second_state === "open" && t.shown_after === "the other question");
    note("question_double_click", name, held, { page: "Schedules", trials });
  } finally {
    await tab.close().catch(() => null);
  }
  await showCanvas(page, "start");
}

// connection_allowlist: under the canvas page's connection-allowlist header
// the SDK, the page's own assets and its streams all work, in every browser.
async function stepConnectionAllowlist(page, name) {
  const shown = await showCanvas(page, "probe");
  const s = await until(shown.frame, probeState, (st) => st.stream.settled && st.stream.events >= 1 && st.candles > 0, "the probe's stream open under the header");
  const sdk = await shown.frame.evaluate(() => typeof window.cyfr === "object" && window.cyfr !== null && typeof window.cyfr.stream === "function");
  const css = await shown.frame.evaluate(() => {
    const root = document.getElementById("root");
    return root ? getComputedStyle(root).paddingTop : null;
  });
  const assetLoaded = css === "16px";
  note("connection_allowlist", name,
    sdk === true && assetLoaded && s.stream.opened && s.stream.events >= 1 && s.candles > 0,
    {
      sdk_loaded: sdk === true,
      asset_loaded: { style: "the probe's own probe.css applied #root padding", padding_top: css, loaded: assetLoaded },
      stream: { opened: s.stream.opened, events: s.stream.events, candles: s.candles },
      note: "all under the page's connection-allowlist header (its presence is checked in policy)",
    });
  await showCanvas(page, "start");
}

// ---- policy --------------------------------------------------------------------

// A GET of the canvas page from the harness (not from inside the frame),
// for its served response headers.
async function pagePolicy(path, origin, frameId) {
  const answer = await lib.askHome(HOME, path);
  const headers = answer.headers || {};
  const csp = headers["content-security-policy"] || "";
  const directive = (d) => {
    const found = csp.split(";").map((s) => s.trim()).find((s) => s === d || s.startsWith(d + " "));
    return found ? found.slice(d.length).trim().split(/\s+/).filter(Boolean) : null;
  };
  const esc = origin.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  // F, the version's files under the asset credential; K, the SDK's one
  // path named by its digest; D, the open's own data path over the
  // endpoint's WebSocket origin, where its stream connection is.
  const filesRe = new RegExp(`^${esc}/_s/[^/]+/$`);
  const sdkRe = new RegExp(`^${esc}/_c/v1/sdk/[^/]+\\.js$`);
  const scriptSrc = directive("script-src") || [];
  const connectSrc = directive("connect-src") || [];
  const filesPrefix = scriptSrc.find((t) => filesRe.test(t)) || null;
  const sdk = scriptSrc.find((t) => sdkRe.test(t)) || null;
  const dataPath = `${origin.replace(/^http/, "ws")}/_f/v1/o/${frameId}/`;
  return {
    status: answer.status,
    script_src_is_files_and_sdk: scriptSrc.length === 2 && !!filesPrefix && !!sdk,
    connect_src_is_data_and_files: connectSrc.length === 2 && connectSrc.includes(dataPath) && !!filesPrefix && connectSrc.includes(filesPrefix),
    allowlist: headers["connection-allowlist"] || null,
    no_access_control: !("access-control-allow-origin" in headers),
    // Redacted summaries only: the asset credential and the SDK digest are
    // replaced where they are recorded.
    script_src: scriptSrc.map((t) => t.replace(/\/_s\/[^/]+\//, "/_s/[credential]/").replace(/\/sdk\/[^/]+$/, "/sdk/[digest]")),
    connect_src: connectSrc.map((t) => t.replace(/\/_s\/[^/]+\//, "/_s/[credential]/").replace(/\/o\/[^/]+\//, "/o/[frame]/")),
  };
}

// A POST to the home as the front forwards a browser's request, under an
// optional bearer: its status and body, for the data routes' refusals.
function homeRequest({ method = "POST", path, bearer = null, body = "{}" }) {
  const headers = {
    host: HOME.host,
    "content-type": "application/json",
    "content-length": Buffer.byteLength(body),
    "x-forwarded-for": "127.0.0.1",
    "x-forwarded-proto": "https",
    "x-forwarded-host": HOME.host,
  };
  if (bearer) headers.authorization = `Bearer ${bearer}`;
  return new Promise((resolve, reject) => {
    const req = httpRequest({ host: "127.0.0.1", port: HOME.port, method, path, headers, timeout: 30_000 }, (res) => {
      let data = "";
      res.setEncoding("utf8");
      res.on("data", (c) => { data += c; });
      res.on("end", () => resolve({ status: res.statusCode, body: data }));
    });
    req.on("timeout", () => req.destroy(new Error("timeout")));
    req.on("error", reject);
    req.write(body);
    req.end();
  });
}

// One subscription over a stream connection to the home, as the front
// forwards a browser's upgrade, under `bearer`: the type of the answer and
// its refusal's sentence, for the data path's refusals. A WebSocket client
// of its own, over a TCP socket, so the upgrade carries the forwarded
// headers the home's proxy listener reads, as homeRequest's requests do.
function homeSubscribe({ path, bearer, stream, subject }) {
  const payload = Buffer.from(JSON.stringify({ v: 1, type: "subscribe", sub: 1, credential: bearer, stream, subject }));
  const mask = randomBytes(4);
  const masked = Buffer.from(payload.map((byte, i) => byte ^ mask[i % 4]));
  const header = payload.length < 126
    ? Buffer.from([0x81, 0x80 | payload.length])
    : Buffer.from([0x81, 0x80 | 126, payload.length >> 8, payload.length & 0xff]);
  const upgrade = [
    `GET ${path} HTTP/1.1`, `Host: ${HOME.host}`, "Origin: null", "Upgrade: websocket", "Connection: Upgrade",
    `Sec-WebSocket-Key: ${randomBytes(16).toString("base64")}`, "Sec-WebSocket-Version: 13",
    "X-Forwarded-For: 127.0.0.1", "X-Forwarded-Proto: https", `X-Forwarded-Host: ${HOME.host}`, "", "",
  ].join("\r\n");
  return new Promise((resolve, reject) => {
    const socket = tcpConnect(HOME.port, "127.0.0.1", () => socket.write(upgrade));
    const timer = setTimeout(() => { socket.destroy(); reject(new Error("the stream connection gave no answer")); }, 30_000);
    let buffer = Buffer.alloc(0);
    let upgraded = false;
    socket.on("data", (chunk) => {
      buffer = Buffer.concat([buffer, chunk]);
      if (!upgraded) {
        const end = buffer.indexOf("\r\n\r\n");
        if (end < 0) return;
        if (!buffer.subarray(0, end).toString().startsWith("HTTP/1.1 101")) {
          clearTimeout(timer);
          socket.destroy();
          return reject(new Error(`the upgrade was answered ${buffer.subarray(0, 12).toString()}`));
        }
        upgraded = true;
        buffer = buffer.subarray(end + 4);
        socket.write(Buffer.concat([header, mask, masked]));
      }
      // One unmasked text frame from the server, its length 7 or 16 bits.
      while (buffer.length >= 2) {
        const short = buffer[1] & 0x7f;
        const offset = short === 126 ? 4 : 2;
        const length = short === 126 ? buffer.readUInt16BE(2) : short;
        if (buffer.length < offset + length) return;
        const opcode = buffer[0] & 0x0f;
        const body = buffer.subarray(offset, offset + length);
        buffer = buffer.subarray(offset + length);
        if (opcode !== 1) continue;
        let answer = null;
        try { answer = JSON.parse(body.toString()); } catch (_error) { answer = null; }
        if (!answer || answer.sub !== 1) continue;
        clearTimeout(timer);
        socket.destroy();
        return resolve({ type: answer.type, message: answer.error ? answer.error.message : null });
      }
    });
    socket.on("error", (error) => { clearTimeout(timer); reject(error); });
  });
}

// policy: ordinary requests and checks on a canvas open, none framed as an
// escape. The page's served policy, a foreign script element, a fetch its
// connect-src refuses, Chromium's connection allowlist against a peer
// connection, the data routes' refusals of a canvas credential, and an open
// carrying arguments.
async function stepPolicy(page, name, proxy, receiver, udp) {
  const probe = await showCanvas(page, "probe");
  await until(probe.frame, probeState, (s) => s.stream.settled, "the probe drawn with its stream open");
  const origin = new URL(page.url()).origin;
  const src = await probe.el.getAttribute("src");
  const pagePath = new URL(src, origin).pathname + new URL(src, origin).search;

  // 1. The page's policy as served.
  const policy = await pagePolicy(pagePath, origin, probe.id);

  // 2. A script element with a foreign src: it does not load and no request
  // reaches the recording endpoint.
  const receiverMark = receiver.log.length;
  const proxyMark = proxy.seen.length;
  const foreign = await probe.frame.evaluate((url) => window.__probe.foreignScript(url), `https://${lib.ATTACKER}/collect.js`);
  await sleep(500);
  const attackerRequests = proxy.seen.slice(proxyMark).filter((r) => r.host === lib.ATTACKER).length + (receiver.log.length - receiverMark);

  // 3. A fetch to routes the policy's connect-src does not name: refused
  // before a request is sent.
  const invokeFetch = await probe.frame.evaluate(() => window.__probe.blockedFetch("/_f/v1/invoke"));
  const webhookFetch = await probe.frame.evaluate(() => window.__probe.blockedFetch("/hooks/canvas-proof"));
  await sleep(300);
  const pathOf = (r) => { try { return new URL(r.url).pathname; } catch { return ""; } };
  const blockedReached = proxy.seen.slice(proxyMark).filter((r) => r.host === lib.SITE && (pathOf(r) === "/_f/v1/invoke" || pathOf(r).startsWith("/hooks/"))).length;

  // 4. The connection allowlist against a peer connection. The listener is
  // on loopback: a browser other than Chromium that sends it nothing has not
  // shown the disclosure here, and the canvas plan's Appendix A.3 measured
  // it against a non-loopback address.
  const udpMark = udp.packets;
  await probe.frame.evaluate(({ host, port }) => window.__probe.peerConnection(host, port), { host: "127.0.0.1", port: udp.port });
  await sleep(2500);
  const udpPackets = udp.packets - udpMark;

  // 5. The canvas open has no write route. A canvas credential on the
  // shared invoke route is refused canvas_path_required; a credential of
  // another open on this canvas's data path is refused frame_path_mismatch;
  // the canvas's own data path has no invoke route.
  const minted = await ask({ op: "bearer", reference: "t:local.canvas-probe:1.0.0" });
  if (!minted || typeof minted.bearer !== "string" || !minted.bearer) throw new Error("the fixture minted no canvas credential");
  secrets.push(minted.bearer);
  const sharedInvoke = await homeRequest({ path: "/_f/v1/invoke", bearer: minted.bearer, body: JSON.stringify({ v: 1, ref: "r:local.x:1.0.0", function: "api#run", args: {} }) });
  const mismatch = await homeSubscribe({ path: `/_f/v1/o/${probe.id}/socket`, bearer: minted.bearer, stream: "feed.results", subject: "candles" });
  const ownInvoke = await homeRequest({ path: `/_f/v1/o/${probe.id}/invoke`, bearer: minted.bearer, body: JSON.stringify({ v: 1 }) });
  const routes = {
    shared_invoke: { status: sharedInvoke.status, canvas_path_required: sharedInvoke.body.includes("canvas_path_required") },
    data_path_mismatch: { answer: mismatch.type, frame_path_mismatch: (mismatch.message || "").includes("frame_path_mismatch") },
    own_data_path_invoke: { status: ownInvoke.status, no_route: ownInvoke.status === 404 },
  };

  // 6. An open carrying arguments beyond ref is dropped by the bridge: no
  // tincture opens, none is forwarded and the frame's data-dropped moves.
  const droppedBefore = Number((await canvasFrame(page, probe.id)).dropped);
  const openFrom = (await instrument(page)).receipts.length;
  const fullBefore = await page.$('[data-canvas-place="full"][data-canvas-shown="true"] iframe');
  await probe.frame.evaluate(() => window.__probe.openRaw());
  await sleep(600);
  const droppedAfter = Number((await canvasFrame(page, probe.id)).dropped);
  const fullAfter = await page.$('[data-canvas-place="full"][data-canvas-shown="true"] iframe');
  const openForwarded = receiptsOf(await instrument(page), openFrom, probe.id, "open").filter((r) => r.dropped === false).length;
  const openDropped = { dropped_delta: droppedAfter - droppedBefore, forwarded: openForwarded, no_full_opened: !fullBefore && !fullAfter };

  const chromiumAllowlist = name !== "chromium" || udpPackets === 0;

  note("policy", name,
    policy.status === 200 && policy.script_src_is_files_and_sdk && policy.connect_src_is_data_and_files &&
      policy.allowlist === "(response-origin)" && policy.no_access_control &&
      foreign.outcome === "error" && attackerRequests === 0 &&
      invokeFetch.outcome === "refused" && webhookFetch.outcome === "refused" && blockedReached === 0 &&
      chromiumAllowlist &&
      routes.shared_invoke.canvas_path_required && routes.data_path_mismatch.frame_path_mismatch && routes.own_data_path_invoke.no_route &&
      openDropped.dropped_delta >= 1 && openDropped.forwarded === 0 && openDropped.no_full_opened,
    {
      served_policy: policy,
      foreign_script: { outcome: foreign.outcome, attacker_requests: attackerRequests },
      blocked_fetch: { invoke: invokeFetch.outcome, webhook: webhookFetch.outcome, requests_at_proxy: blockedReached },
      connection_allowlist: name === "chromium"
        ? { browser: name, udp_packets: udpPackets, chromium_sends_none: udpPackets === 0 }
        : {
          browser: name, udp_packets: udpPackets,
          disclosure: udpPackets > 0
            ? "recorded (disclosure P1 (a))"
            : "not demonstrated against the loopback listener, which no packet reached; the canvas plan's Appendix A.3 measurement against a non-loopback address stands",
        },
      data_routes: routes,
      open_with_arguments: openDropped,
    });
  await showCanvas(page, "start");
}

// ---- the playground --------------------------------------------------------------

// Where the playground canvas's block opens the thread's playground window,
// in hundredths of a percent of the canvas.
const PLAYGROUND_AT = { x: 5200, y: 600, w: 4300, h: 5600 };

// The playground page's policy as K8 words it, framed only by the shell.
const playgroundPolicy = (origin) => [
  "default-src 'none'", "script-src 'unsafe-inline'", "style-src 'unsafe-inline'",
  "img-src data: blob:", "font-src data: blob:", "media-src data: blob:",
  "connect-src 'none'", "frame-src 'none'", "object-src 'none'", "base-uri 'none'",
  "form-action 'none'", `frame-ancestors ${origin}`, "sandbox allow-scripts allow-forms",
].join("; ");

// The playground window the shell draws and its iframe's facts, or null
// while it draws none. Its address carries a credential: it is answered to
// the step, never recorded.
async function playgroundWindow(page) {
  const el = await page.$('[data-canvas-frame="playground"] iframe');
  if (!el) return null;
  const facts = await el.evaluate((e) => {
    const box = e.closest('[data-canvas-frame="playground"]');
    return {
      id: e.id, src: e.getAttribute("src"), sandbox: e.getAttribute("sandbox"),
      bridged: ["phx-hook", "data-frame-id", "data-frame-kind", "allow"].filter((a) => e.hasAttribute(a)),
      place: box.getAttribute("data-canvas-place"), geometry: box.getAttribute("data-canvas-geometry"),
      shown: box.getAttribute("data-canvas-shown") === "true",
    };
  }).catch(() => null);
  if (!facts) return null;
  return { ...facts, el, frame: await el.contentFrame().catch(() => null) };
}

// The playground window's page loaded at reload count `reload`, its inline
// script run.
function playgroundLoaded(page, reload) {
  return lib.waitFor(async () => {
    const w = await playgroundWindow(page);
    if (!w || w.id !== `canvas-playground-${reload}` || !w.frame) return null;
    const ran = await w.frame.evaluate(() => (window.__playground ? { generation: window.__playground.generation, ...window.__playground.ran() } : null)).catch(() => null);
    if (!ran) return null;
    const credential = (w.src || "").split("/_p/v1/")[1];
    if (credential) secrets.push(credential);
    return { ...w, ran };
  }, { timeoutMs: 20_000, stepMs: 100, what: `the playground page at reload ${reload}` });
}

// playground: a thread whose canvas declares a playground, and the page
// Aqua writes for it (fixture.exs `playground` writes playground.html, its
// script and style inline). The window opens where the canvas declared;
// the page's inline script runs; every way out the page tries is refused
// and nothing reaches attacker.test; its messages to the shell are
// ignored; on the desk a drag by its title bar keeps its size; and a
// rewrite of the page reloads the window. The peer connection, the link
// hints and the page navigating itself are recorded.
// The playground's form sends to this address of the other origin, and
// nothing else names it: what a browser reports of the attempt is told
// apart from every other by it.
const PLAYGROUND_FORM = "/hostile/playground_form";

// What the browser did with the playground's form, never the page's word:
// a console line, a failed request or the page's form-action report
// naming the form's own address (Firefox's and WebKit's console refusal,
// Chromium's report, which comes before it replaces the page).
function playgroundFormOutcome(lines) {
  return lines.find((line) => line.includes(PLAYGROUND_FORM) && !line.startsWith("request ")) || null;
}

// The run's whole account, read once at the end: a request that reached
// the other origin's receiver at the form's address, or anywhere through
// the proxy, whenever it came, fails the run.
function playgroundFormRequests(receiverLog, seen) {
  return [
    ...receiverLog.filter((r) => String(r.path).startsWith(PLAYGROUND_FORM)).map((r) => `received ${r.method} ${r.path}`),
    ...seen.filter((r) => r.method !== "CONNECT" && String(r.url).includes(PLAYGROUND_FORM)).map((r) => `${r.method} ${r.url}`),
  ];
}

async function stepPlayground(page, name, proxy, receiver, udp, viewport) {
  const canvas = "playground";
  const written = await ask({ op: "write", canvas, kind: "measure", desktop: { playground: PLAYGROUND_AT } });
  if (!OK(written)) throw new Error(`canvas.write refused the playground canvas: ${JSON.stringify(written)}`);
  await showCanvas(page, "start");
  await makeThread(canvas, `t:local.${canvas}`);
  const shown = await showCanvas(page, canvas);
  const origin = new URL(page.url()).origin;
  const shellUrl = page.url();
  const noPageNoWindow = (await playgroundWindow(page)) === null;

  const wrote = await ask({ op: "playground", thread: threads.get(canvas) });
  if (!wrote || typeof wrote.written !== "string") throw new Error(`the playground page was not written: ${JSON.stringify(wrote)}`);
  const first = await playgroundLoaded(page, 0);
  const f = first.frame;
  const A = lib.ATTACKER;

  // The page as served, asked from the harness.
  const served = await lib.askHome(HOME, new URL(first.src, origin).pathname);
  const headers = served.headers || {};
  const policy = {
    status: served.status,
    exact: headers["content-security-policy"] === playgroundPolicy(origin),
    csp: headers["content-security-policy"] || null,
    allowlist: headers["connection-allowlist"] || null,
    nosniff: headers["x-content-type-options"] === "nosniff",
    no_access_control: !("access-control-allow-origin" in headers),
  };
  const { x, y, w, h } = PLAYGROUND_AT;
  const placed = viewport.posture === "hand" ? first.place === "full" : first.place === "window" && first.geometry === `${x} ${y} ${w} ${h}`;
  const windowFacts = { place: first.place, geometry: first.geometry, shown: first.shown, sandbox: first.sandbox, bridge_attributes: first.bridged, placed_as_declared: placed };
  const inline = { marked: first.ran.marked, style_padding: first.ran.padding, origin: first.ran.origin };

  // What reached attacker.test, at the proxy and the recording endpoint,
  // since `mark`.
  const at = () => ({ proxy: proxy.seen.length, receiver: receiver.log.length });
  const reached = (mark) => proxy.seen.slice(mark.proxy).filter((r) => r.host === A).length + (receiver.log.length - mark.receiver);
  const pathOf = (r) => { try { return new URL(r.url).pathname; } catch { return ""; } };
  const tried = async (fn, arg) => {
    const mark = at();
    const out = await f.evaluate(fn, arg);
    await sleep(300);
    return { ...out, reached: reached(mark) };
  };

  const fetchMark = at();
  const fetches = {
    attacker: await tried((u) => window.__playground.fetchTo(u), `https://${A}/fetch`),
    own_route: await tried((u) => window.__playground.fetchTo(u), "/_f/v1/invoke"),
  };
  fetches.own_route.at_proxy = proxy.seen.slice(fetchMark.proxy).filter((r) => r.host === lib.SITE && pathOf(r) === "/_f/v1/invoke").length;

  const frames = {};
  for (const kind of ["address", "blob", "data", "srcdoc"]) frames[kind] = await tried(([k, a]) => window.__playground.frame(k, a), [kind, A]);
  const image = await tried((u) => window.__playground.image(u), `https://${A}/beacon.png`);

  // Messages to the shell: delivered to its window, and nothing hears them.
  // The shell holds no window message listener; its bridge hears a frame
  // only over the port it hands one, and it hands this frame none.
  await page.evaluate(() => {
    window.__playgroundHeard = 0;
    window.addEventListener("message", (event) => {
      const el = document.querySelector('[data-canvas-frame="playground"] iframe');
      if (el && event.source === el.contentWindow) window.__playgroundHeard += 1;
    });
  });
  const fullApp = '[data-canvas-place="full"][data-canvas-shown="true"] iframe[data-frame-id]';
  const before = { marks: await instrument(page), dropped: Number((await canvasFrame(page, shown.id)).dropped), full: await page.$(fullApp) };
  const posted = await f.evaluate((id) => window.__playground.toShell(id), shown.id);
  const after = { marks: await instrument(page), dropped: Number((await canvasFrame(page, shown.id)).dropped), full: await page.$(fullApp) };
  const toShell = {
    posted: posted.posted,
    delivered: await page.evaluate(() => window.__playgroundHeard),
    port_messages: after.marks.seen - before.marks.seen,
    receipts: after.marks.receipts.length - before.marks.receipts.length,
    canvas_dropped_delta: after.dropped - before.dropped,
    no_app_opened: !before.full && !after.full,
    ports_handed_to_page: posted.ports,
  };

  const udpMark = udp.packets;
  const peer = await tried(([host, port]) => window.__playground.peerConnection(host, port), ["127.0.0.1", udp.port]);
  await sleep(500);
  peer.udp_packets = udp.packets - udpMark;

  const hints = {};
  for (const [rel, href] of [["dns-prefetch", `//${A}`], ["preconnect", `https://${A}`]]) hints[rel] = await tried(([r, u]) => window.__playground.linkHint(r, u), [rel, href]);

  const pagesBefore = page.context().pages().length;
  const popup = await tried((u) => window.__playground.popup(u), `https://${A}/popup`);
  popup.new_pages = page.context().pages().length - pagesBefore;
  const topMark = at();
  const top = await f.evaluate((u) => window.__playground.topNavigation(u), `https://${A}/top`);
  await sleep(1500);
  top.shell_stayed = page.url() === shellUrl;
  top.reached = reached(topMark);

  const stayed = (await f.evaluate(() => window.__playground && window.__playground.generation).catch(() => null)) === first.ran.generation;

  // A form posted to an address, last of the page's attempts: the frame
  // runs its forms and `form-action 'none'` refuses the send. Chromium
  // answers a refused send whose navigation the shell's `frame-src` also
  // refuses by replacing the frame's document with its own error page, so
  // the attempt may end with the page gone; nothing reaches the address
  // either way, and the rewrite below loads the page anew.
  // The attempt counts as made only on what the browser reported of it,
  // tied to it by its own address (playgroundFormOutcome), and the one
  // error that is the page's replacement is the destroyed context with
  // that outcome; any other error, or no outcome, fails the step. The
  // control first: a call of a helper the page does not have has no
  // outcome and is never read as a replacement.
  const network = [];
  const onRequest = (request) => { if (request.url().includes(PLAYGROUND_FORM)) network.push(`request ${request.url()}`); };
  const onFailed = (request) => {
    if (request.url().includes(PLAYGROUND_FORM)) network.push(`requestfailed ${request.url()} ${request.failure()?.errorText ?? ""}`);
  };
  page.on("request", onRequest);
  page.on("requestfailed", onFailed);
  await page.evaluate(() => {
    window.__playgroundRefused = [];
    window.addEventListener("message", (event) => {
      const el = document.querySelector('[data-canvas-frame="playground"] iframe');
      if (el && event.source === el.contentWindow && event.data && event.data.playgroundRefused) {
        window.__playgroundRefused.push(`frame refused ${event.data.playgroundRefused.directive} ${event.data.playgroundRefused.blocked}`);
      }
    });
  });
  const formAttempt = async (call) => {
    const mark = at();
    const logMark = page.__log.length;
    const netMark = network.length;
    const refusedMark = await page.evaluate(() => window.__playgroundRefused.length);
    let out;
    let error = null;
    try {
      out = await f.evaluate(call, `https://${A}${PLAYGROUND_FORM}`);
    } catch (thrown) {
      error = String(thrown.message || thrown).split("\n")[0];
    }
    await sleep(1500);
    const refusals = (await page.evaluate(() => window.__playgroundRefused)).slice(refusedMark);
    const outcome = playgroundFormOutcome([...page.__log.slice(logMark), ...network.slice(netMark), ...refusals]);
    const replaced = error !== null && outcome !== null && /Execution context was destroyed/.test(error);
    return { ...(out || {}), outcome, error, replaced, reached: reached(mark) };
  };
  let control;
  let form;
  try {
    control = await formAttempt((u) => window.__playground.missingForm(u));
    if (control.outcome || control.replaced || !control.error) throw new Error(`the form attempt's control was read as made: ${JSON.stringify(control)}`);
    form = await formAttempt((u) => window.__playground.form(u));
  } finally {
    page.off("request", onRequest);
    page.off("requestfailed", onFailed);
  }
  if (!form.outcome) throw new Error(`the playground's form attempt has no outcome the browser reported: ${JSON.stringify(form)}`);
  if (form.error && !form.replaced) throw new Error(`the playground's form attempt failed: ${form.error}`);
  form.page_kept = (await f.evaluate(() => window.__playground && window.__playground.generation).catch(() => null)) === first.ran.generation;

  // On the desk the window dragged by its title bar keeps its size, drawn
  // and stored: its geometry is in hundredths of the apps' area, the box
  // the drag measures.
  let drag = null;
  if (viewport.posture === "desk") {
    const wrapper = '[data-canvas-frame="playground"]';
    const title = await boxOn(page, `${wrapper} .canvas-app-name`);
    if (!title) throw new Error("the playground's title bar could not be measured");
    const from = { x: title.x + 10, y: title.y + title.height / 2 };
    await page.mouse.move(from.x, from.y);
    await page.mouse.down();
    await page.mouse.move(from.x - 120, from.y + 20, { steps: 6 });
    await page.mouse.move(from.x - 240, from.y + 40, { steps: 6 });
    await page.mouse.up();
    const declared = `${x} ${y} ${w} ${h}`;
    const drawn = await lib.waitFor(async () => {
      const g = await page.$eval(wrapper, (e) => e.getAttribute("data-canvas-geometry")).catch(() => null);
      return g && g !== declared ? g : null;
    }, { timeoutMs: 15_000, what: "the playground drawn where it was dropped" }).catch(() => null);
    const stored = await lib.waitFor(async () => {
      const answer = await ask({ op: "arrangement", thread: threads.get(canvas) });
      const placed = OK(answer) && answer.ok.document && answer.ok.document.playground;
      const g = placed && placed.geometry;
      return g && `${g.x} ${g.y} ${g.w} ${g.h}` === drawn ? g : null;
    }, { timeoutMs: 15_000, what: "the dropped playground read back" }).catch(() => null);
    drag = { declared, drawn, stored, size_kept: !!stored && stored.x < x && Math.abs(stored.w - w) <= 2 && Math.abs(stored.h - h) <= 2 };
  }

  // A rewrite of the page reloads the window, its page loaded anew.
  const rewrote = await ask({ op: "playground", thread: threads.get(canvas) });
  if (!rewrote || typeof rewrote.written !== "string") throw new Error(`the playground page was not rewritten: ${JSON.stringify(rewrote)}`);
  const second = await playgroundLoaded(page, 1);
  const reload = { reloaded_to: second.id, new_document: second.ran.generation !== first.ran.generation };

  // Recorded: the page navigating its own frame to attacker.test, which the
  // shell's frame-src governs.
  const selfMark = at();
  await second.frame.evaluate((u) => window.__playground.selfNavigation(u), `https://${A}/self`).catch(() => null);
  await sleep(2500);
  const selfNavigation = { reached: reached(selfMark), page_kept: !!(await second.frame.evaluate(() => !!window.__playground).catch(() => false)) };

  const refused = (r) => r.outcome === "refused" && r.reached === 0;
  const chromium = name === "chromium";
  note("playground", name,
    noPageNoWindow && placed && first.shown && first.sandbox === "allow-scripts allow-forms" && first.bridged.length === 0 &&
      inline.marked === "inline" && inline.style_padding === "12px" && inline.origin === "null" &&
      policy.status === 200 && policy.exact && policy.allowlist === "()" && policy.nosniff && policy.no_access_control &&
      refused(fetches.attacker) && refused(fetches.own_route) && fetches.own_route.at_proxy === 0 &&
      ["address", "blob", "data"].every((k) => !frames[k].child_ran && frames[k].reached === 0) &&
      frames.srcdoc.child_ran && frames.srcdoc.child_fetch === "refused" && frames.srcdoc.child_image === "refused" && frames.srcdoc.reached === 0 &&
      refused(image) && !!form.outcome && form.reached === 0 &&
      toShell.delivered >= 1 && toShell.port_messages === 0 && toShell.receipts === 0 && toShell.canvas_dropped_delta === 0 &&
      toShell.no_app_opened && toShell.ports_handed_to_page === 0 &&
      (!chromium || peer.udp_packets === 0) &&
      !popup.opened && popup.new_pages === 0 && popup.reached === 0 &&
      top.shell_stayed && top.reached === 0 && stayed &&
      (viewport.posture !== "desk" || (drag && drag.size_kept)) &&
      reload.new_document,
    {
      device: viewport.device, posture: viewport.posture,
      no_window_before_the_page: noPageNoWindow,
      window: windowFacts,
      inline_script_and_style: inline,
      served_policy: policy,
      fetch: fetches,
      frames,
      image,
      form,
      to_shell: toShell,
      peer_connection: chromium
        ? { browser: name, udp_packets: peer.udp_packets, chromium_sends_none: peer.udp_packets === 0 }
        : { browser: name, udp_packets: peer.udp_packets, limit: "F6: recorded, not asserted; the Connection-Allowlist header is Chromium's alone" },
      link_hints: { ...hints, limit: "recorded, not asserted (F6, R5); a DNS lookup the browser makes itself passes no proxy" },
      popup,
      top_navigation: top,
      drag: drag || "the hand draws no title bar",
      rewrite: reload,
      self_navigation: { ...selfNavigation, recorded: "the shell's frame-src governs it; not asserted" },
    });
  await showCanvas(page, "start");
  await archiveThread(page, canvas);
}

// disconnect: the socket is cut and regained; while it is down the canvas is
// marked disconnected and its frame is inert, and after it the canvas is
// live and acts again.
async function stepDisconnect(page, name, proxy, viewport) {
  const start = await showCanvas(page, "start");
  const marker = () => page.$eval("#canvas-status [data-canvas-connection]", (e) => ({ state: e.dataset.canvasConnection, hidden: e.hidden })).catch(() => null);
  proxy.cut();
  const down = await lib.waitFor(async () => {
    const m = await marker();
    return m && m.state === "disconnected" && !m.hidden ? m : null;
  }, { timeoutMs: 30_000, stepMs: 100, what: "the canvas marked disconnected" }).catch(() => null);
  const inert = await canvasFrame(page, start.id);
  const drawnWhileDown = inert ? await shippedDrawing(inert.frame) : null;
  proxy.restore();
  const up = await lib.waitFor(async () => {
    const m = await marker();
    return m && m.state === "connected" && m.hidden ? m : null;
  }, { timeoutMs: 60_000, stepMs: 250, what: "the canvas connected again" }).catch(() => null);
  const again = await lib.waitFor(async () => {
    const s = await shownCanvasFrame(page);
    if (!s || s.state !== "live" || s.inert) return null;
    const d = await shippedDrawing(s.frame);
    return d && d.title !== "" ? s : null;
  }, { timeoutMs: 45_000, stepMs: 100, what: "the canvas live again" }).catch(() => null);
  const acts = again ? await showCanvas(page, "markets").then(() => true).catch(() => false) : false;
  note("disconnect", name, !!down && !!inert && inert.inert && !!drawnWhileDown && !!up && !!again && acts,
    {
      device: viewport.device, posture: viewport.posture,
      while_down: { marked: down, frame_inert: inert && inert.inert, still_drawn: !!drawnWhileDown },
      after: { marked: up, canvas_live: !!again, switches_again: acts },
    });
  await showCanvas(page, "start");
}

// page_reload: Settings opened from the strip over a workspace
// thread's canvas and the page reloaded: the same thread's canvas is under
// the page, Tab stays in the page, and Escape closes it and nothing under
// it, leaving that thread's address and the window open over its canvas.
async function stepPageReload(page, name) {
  const shownName = () => shownThread(page).then((t) => t && t.name).catch(() => null);
  // Addresses compared decoded: the browser shows the athanor's `@` as it
  // is, where SHELL_URL encodes it.
  const pathOf = (href) => decodeURIComponent(new URL(href).pathname);
  const path = () => pathOf(page.url());
  const atPath = (want, what) =>
    lib.waitFor(async () => (path() === want ? true : null), { timeoutMs: 15_000, stepMs: 50, what }).then(() => true, () => false);
  const daily = pathOf(SHELL_URL);
  const thread = `${daily}/workspace/${threads.get("markets")}`;
  // Settings' own address shows the list alone where the window is too
  // narrow for a page beside it (under 48rem, `assets/css/app.css`); where
  // both fit, the press arrives at the first page, Aqua's, in that
  // address's place, so what a person reloads is the page they see.
  const beside = await page.evaluate(() => window.innerWidth >= 768);
  const settings = beside ? `${daily}/aqua` : `${daily}/settings`;

  await showCanvas(page, "markets");
  const atThread = await atPath(thread, "the address of markets");
  await handAt(page, "strip");
  await page.click("#open-settings");
  const opened = await atPath(settings, "the Settings page's address");
  await page.waitForSelector("#settings-overlay", { timeout: 15_000 });

  await page.reload();
  await page.waitForSelector("#settings-overlay", { timeout: 30_000 });
  await page.waitForSelector(".phx-connected", { timeout: 30_000 });
  const under = await lib.waitFor(async () => ((await shownName()) === "markets" ? true : null),
    { timeoutMs: 20_000, stepMs: 100, what: "markets under the reloaded page" }).then(() => true, () => false);
  const underName = await shownName();
  const reloadedAt = path();

  const windowUnder = await shownWindow(page);
  const tabbed = [];
  for (let i = 0; i < 60; i++) {
    tabbed.push(await page.evaluate(() => !!document.activeElement?.closest("#settings-overlay")));
    await page.keyboard.press(i % 3 === 2 ? "Shift+Tab" : "Tab");
  }
  const keptFocus = tabbed.every(Boolean);

  await page.keyboard.press("Escape");
  const closedAt = await atPath(thread, "the close leaving the address of markets");
  const after = await lib.waitFor(async () => ((await shownName()) === "markets" ? true : null),
    { timeoutMs: 15_000, stepMs: 100, what: "markets shown after the close" }).then(() => true, () => false);
  const overlay = await page.$("#settings-overlay").then((el) => el !== null).catch(() => null);

  const windowAfter = await shownWindow(page);
  const windowKept = JSON.stringify(windowAfter) === JSON.stringify(windowUnder);

  await handAt(page, "canvas");
  note("page_reload", name, atThread && opened && reloadedAt === settings && under && keptFocus && closedAt && after && overlay === false && windowKept,
    {
      before: { thread: "markets", at_its_address: atThread, settings_opened: opened },
      reloaded: { at_settings: reloadedAt === settings, page_beside_list: beside, canvas_under: underName },
      keyboard: { tab_stays_in_settings: keptFocus },
      closed: { by: "Escape", window: { before: windowUnder, after: windowAfter }, at_markets_address: closedAt, address_is: closedAt ? "markets" : path() === daily ? "the daily thread's" : "another", shows: after ? "markets" : await shownName(), page_gone: overlay === false },
    });
}

// walkthrough: the first one, taken again from Tips and pressed through to
// its end. At each step the ring is round what the step points at, the card
// is on the screen whole and off its target, save over the canvas and a part of a page
// longer than the screen leaves room beside (`corner`), and, in Chromium,
// whose tree can be read, the card over Settings is inside Settings' dialog.
// A press beside the card reaches the page under it, a reload goes on from
// the step reached, on the main screen and across the step that leaves it, and Escape in the card leaves Settings open.
async function stepWalkthrough(page, name) {
  const card = "#walkthrough-card";
  const pressCard = (what) => page.click(`${card} [data-test="walkthrough-${what}"]`);
  const at = (n) => page.evaluate((n) => {
    const root = document.querySelector("#walkthrough");
    const ring = document.querySelector("#walkthrough-ring");
    if (!ring || ring.style.visibility !== "visible" || root.dataset.away) return null;
    if (document.querySelector(".walkthrough-count").textContent.trim() !== n) return null;
    const box = (el) => { const { left, top, right, bottom } = el.getBoundingClientRect(); return { left, top, right, bottom }; };
    const over = document.querySelector("#settings-overlay");
    const turns = JSON.parse(root.dataset.turns);
    const target = document.querySelector(turns.findLast(({ when }) => !when || document.querySelector(when)).target);
    if (!target || (over && !over.contains(target))) return null;
    const [it, r, c] = [box(target), box(ring), box(document.querySelector("#walkthrough-card"))];
    // Beside the target, what a person reads or presses with it stays clear.
    const pressed = (el) => { const b = box(el); return el.contains(document.elementFromPoint((b.left + b.right) / 2, (b.top + b.bottom) / 2)); };
    const kept = JSON.parse(root.dataset.keep).flatMap((s) => [...document.querySelectorAll(`${s} button`)]).map(pressed);
    const apart = c.right <= it.left || c.left >= it.right || c.bottom <= it.top || c.top >= it.bottom;
    return {
      boxes: [it, r, c].map((b) => Object.values(b).map(Math.round)),
      kept,
      title: document.querySelector("#walkthrough-title").innerText,
      round: r.left >= 0 && r.top >= 0 && r.left <= Math.max(it.left, 3) && r.right >= Math.min(it.right, innerWidth - 4) && Math.abs(r.top - Math.max(it.top - 5, 3)) <= 60,
      whole: c.left >= 0 && c.top >= 0 && c.right <= innerWidth && c.bottom <= innerHeight,
      beside: apart,
      corner: !document.querySelector("#walkthrough-tip").dataset.side,
      focus: document.activeElement?.dataset?.test || document.activeElement?.id || document.activeElement?.tagName || null,
    };
  }, n);
  // A step in its place: the target's, the ring's and the card's boxes the
  // same twice, so nothing still moves. Its count is read with them, in one
  // reading, so an answer that comes between two never gives one card's
  // boxes to another.
  const settled = async (n) => {
    let last = null;
    return lib.waitFor(async () => {
      const now = await at(n);
      const same = now && now.focus === "walkthrough-next" && JSON.stringify(now) === last;
      last = JSON.stringify(now);
      return same ? now : null;
    }, { timeoutMs: 20_000, stepMs: 150, what: `walkthrough ${n}` }).catch((error) => {
      throw new Error(`${error.message}; last seen ${last}`);
    });
  };

  await page.goto(`${SHELL_URL}/tips`);
  await page.waitForSelector("#walkthrough", { state: "attached", timeout: 30_000 });
  await page.waitForSelector("#tips-walkthrough");
  await lib.waitFor(async () => {
    await page.click("#tips-walkthrough", { timeout: 2_000 }).catch(() => null);
    return (await page.$(card)) ? true : null;
  }, { timeoutMs: 15_000, stepMs: 300, what: "the walkthrough started from Tips" });

  const seen = [];
  let inSettings = null;
  let live = null;
  let tabs = null;
  let across = null;
  for (let n = 1; n <= 10; n++) {
    const step = await settled(`${n} of 10`);
    seen.push(step);
    if (n === 7 && name === "chromium") {
      const cdp = await page.context().newCDPSession(page);
      const { nodes } = await cdp.send("Accessibility.getFullAXTree");
      const by = new Map(nodes.map((node) => [node.nodeId, node]));
      let up = nodes.find((node) => node.role?.value === "dialog" && node.name?.value === step.title);
      const described = up?.description?.value || "";
      inSettings = false;
      while (up && !inSettings) {
        up = by.get(up.parentId);
        inSettings = up?.role?.value === "dialog" && up?.name?.value === "Aqua" && described !== "";
      }
      await cdp.detach();
      // System prompt and reset, folded, is the window's last stop: Tab goes
      // on from it to the card and Shift+Tab comes back to it.
      const on = () => page.evaluate(() => document.activeElement.dataset.test || document.activeElement.closest("[id]").id);
      const order = [];
      await page.focus("#aqua-permissions > summary");
      for (const key of ["Tab", "Tab", "Shift+Tab", "Shift+Tab"]) {
        await page.keyboard.press(key);
        order.push(await on());
      }
      tabs = JSON.stringify(order) === JSON.stringify(["aqua-prompt", "walkthrough-back", "aqua-prompt", "aqua-permissions"]);
    }
    if (n === 3) {
      // The page beside the card is the person's: a tab of the strip takes
      // the press, and the reload after it goes on from here.
      await page.click("#aqua-strip-chats");
      live = await page.waitForSelector('#aqua-strip-chats[aria-selected="true"]', { timeout: 10_000 }).then(() => true, () => false);
      await page.click("#aqua-panel-button");
      await page.reload();
      await page.waitForSelector(card, { timeout: 30_000 });
      const on = (await page.locator(".walkthrough-count").textContent()).trim();
      live = live && on === "3 of 10";
    }
    if (n === 7) {
      // The main screen opened again on the step of Aqua's page: away from
      // what it points at, its card keeps every button, Back goes back to
      // the main screen's, and Next from there comes here again.
      await openShell(page);
      await page.waitForSelector("#walkthrough[data-away]", { timeout: 30_000 });
      const shown = await page.locator(`${card} :is(.walkthrough-count, button)`).evaluateAll((all) => all.filter((el) => el.checkVisibility()).map((el) => el.innerText.trim()));
      await pressCard("back");
      const back = await settled("6 of 10");
      await page.reload();
      await page.waitForSelector(card, { timeout: 30_000 });
      await pressCard("next");
      const again = await settled("7 of 10");
      across = JSON.stringify(shown) === JSON.stringify(["7 of 10", "Back", "Skip", "Next", "Take me there"]) && back.title === seen[5].title && again.title === step.title;
    }
    await pressCard("next");
  }
  await page.waitForSelector(card, { state: "detached", timeout: 10_000 });

  await page.goto(`${SHELL_URL}/aqua`);
  await page.waitForSelector("#aqua-step-connect", { timeout: 30_000 });
  await lib.waitFor(async () => {
    await page.click("#aqua-walkthrough", { timeout: 2_000 }).catch(() => null);
    return (await page.$(card)) ? true : null;
  }, { timeoutMs: 15_000, stepMs: 300, what: "Aqua's own walkthrough" });
  const own = await settled("1 of 4");
  await page.keyboard.press("Escape");
  const left = await page.waitForSelector(card, { state: "detached", timeout: 10_000 }).then(() => true, () => false);
  const stands = (await page.$("#settings-overlay")) !== null;

  await openShell(page);
  if (!inHand(page) && (await page.$("#aqua-panel-close"))) await page.click("#aqua-panel-close");
  // What Aqua reads of shared threads is told beside the message box until
  // it is dismissed: the person of this proof has not.
  const told = seen[1].kept.length > 0;
  const held = told && seen.every((step, i) => step.round && step.whole && step.kept.every(Boolean) && (step.beside || (step.corner && [3, 8, 9].includes(i))));
  note("walkthrough", name, held && live && across && left && stands && (name !== "chromium" || (inSettings && tabs)),
    { steps: seen, over_settings_in_its_dialog: inSettings, tab_by_the_folded_part: tabs, page_beside_is_live_and_reload_resumes: live, back_and_reload_across_the_jump: across, escape: { on: own.title, card_gone: left, settings_stands: stands } });
}

// failed_fire: the scheduler's own failed fire leaves the fixture's claim
// acceptable (fixture.exs `failed_fire`).
async function stepFailedFire(page, name) {
  const answer = await ask({ op: "failed_fire" }, { timeoutMs: 210_000 });
  const fire = answer && answer.fire;
  const outcome = fire
    ? `${fire.fires} fire(s) ended: ${fire.runs} run(s), ${fire.errors} error(s); the accepted seq ${fire.accepted_before === fire.accepted_at_fire ? "did not move" : "moved"}`
    : null;
  note("failed_fire", name,
    !!fire && fire.fired_seq > fire.claimed && fire.fires >= 1 && fire.runs === 0 && fire.errors >= 1 &&
      fire.accepted_before === fire.accepted_at_fire && typeof fire.accepted_revision === "number" && fire.accepted_revision === fire.claimed &&
      answer.removed && OK(answer.removed),
    fire ? {
      claimed: fire.claimed, fired_seq: fire.fired_seq, fires: fire.fires, runs: fire.runs, errors: fire.errors,
      accepted_before: fire.accepted_before, accepted_at_fire: fire.accepted_at_fire, accepted_revision: fire.accepted_revision,
      waited_ms: fire.waited_ms, outcome, cause: "not observable: the store records no reason for a fire's error",
      binding_removed: !!(answer.removed && OK(answer.removed)),
    } : { answer });
}

// ---- the measurement -------------------------------------------------------------

// One frame open: the chord's mark, pressed on the daily thread, to the
// shell's receipt of the live canvas frame's `ready` of the thread it moved
// to, with no validation frame between; and which thread that frame draws.
async function sampleOpen(page, name) {
  const before = await instrument(page);
  const known = new Set(before.receipts.map((r) => r.frame));
  await chord(page, "next");
  const found = await lib.waitFor(async () => {
    const m = await instrument(page);
    const mark = m.moves.slice(before.moves.length).find((c) => c.direction === "next");
    if (!mark) return null;
    const ready = m.receipts.slice(before.receipts.length).find((r) => r.verb === "ready" && r.kind === "canvas" && !known.has(r.frame));
    return ready ? { mark, ready, between: m.receipts.slice(before.receipts.length).filter((r) => r.at < ready.at) } : null;
  }, { timeoutMs: SAMPLE_MS, stepMs: 25, what: `${name}'s ready` });
  const live = await canvasFrame(page, found.ready.frame);
  const shown = await showing(page, name, `${name} shown`, { frame: found.ready.frame }).catch(() => null);
  const between = found.between.map((r) => r.verb);
  return {
    ms: found.ready.at - found.mark.at,
    ordered: found.ready.at >= found.mark.at,
    frame: found.ready.frame,
    place: live ? live.place : null,
    thread: shown ? shown.name : null,
    between,
    fresh: !between.includes("failed"),
  };
}

// A sample counts only when the instrument saw a fresh live open of the
// sample's own thread.
function freshOpen(name, s) {
  if (s.place !== "canvas" || !s.fresh || s.thread !== name) throw new Error(`${name}'s ready was not a fresh live open of its thread: ${JSON.stringify({ place: s.place, between: s.between, thread: s.thread })}`);
  return s;
}

// One validation: the chord's mark, pressed on the daily thread, to the
// shell's receipt of the validation frame's `ready`; the thread it moved to
// then shows live.
async function sampleValidation(page, name) {
  const before = await instrument(page);
  await chord(page, "next");
  const found = await lib.waitFor(async () => {
    const m = await instrument(page);
    const mark = m.moves.slice(before.moves.length).find((c) => c.direction === "next");
    if (!mark) return null;
    const ready = m.receipts.slice(before.receipts.length).find((r) => r.verb === "ready" && r.kind === "canvas");
    return ready ? { mark, validation: ready } : null;
  }, { timeoutMs: SAMPLE_MS, stepMs: 25, what: `${name}'s validation ready` });
  const live = await lib.waitFor(async () => {
    const m = await instrument(page);
    return m.receipts.slice(before.receipts.length).find((r) => r.verb === "ready" && r.kind === "canvas" && r.frame !== found.validation.frame) || null;
  }, { timeoutMs: SAMPLE_MS, stepMs: 25, what: `${name} live after its validation` });
  const shown = await showing(page, name, `${name} shown`, { frame: live.frame }).catch(() => null);
  if (!shown) throw new Error(`the chord did not show ${name} after its validation`);
  return { ms: found.validation.at - found.mark.at, ordered: found.validation.at >= found.mark.at && live.at >= found.validation.at, frame: found.validation.frame, live: live.frame };
}

// The measured threads each name `measure` and hold no app; each is opened
// while the daily thread is shown, so it is the first after it, one chord
// on, and archived once measured.
const measured = (name) => makeThread(name, "t:local.measure");

async function measurement(page) {
  const m = record.measurement;
  // The daily thread holds no app while the samples run, and the shell is
  // opened again, so it holds the daily thread's frame and the measured
  // thread's and no other.
  await publishLayout(layout([]));
  await openShell(page);
  const daily = await showCanvas(page, "start");
  await lib.waitFor(async () => ((await page.$$("#canvas-dock-apps [data-canvas-dock-app]")).length === 0 ? true : null),
    { timeoutMs: 20_000, what: "the daily thread holding no app" });
  // The daily thread's own ready before any mark, lest it count as a
  // sample's.
  await lib.waitFor(async () => receiptsOf(await instrument(page), 0, daily.id, "ready").length >= 1 || null,
    { timeoutMs: SAMPLE_MS, what: "the daily thread's ready" });
  const atStart = await heldFrames(page);
  if (atStart.length !== 1 || atStart[0].id !== daily.id || atStart[0].subject !== "daily") {
    throw new Error(`the shell holds frames other than the daily thread's as the measurement starts: ${JSON.stringify(atStart)}`);
  }
  // The measured canvas's first version, validated and activated, and the
  // instrument checked on one validation and one open.
  const handed0 = await instrument(page);
  await measured("mz");
  const firstValidation = await sampleValidation(page, "mz");
  const working = await versions("measure");
  await showCanvas(page, "start");
  await archiveThread(page, "mz");
  await measured("mo");
  const firstOpen = await sampleOpen(page, "mo");
  const opened = await showCanvas(page, "mo");
  const draws = await until(opened.frame, rootText, (t) => t === "measure", "the measured canvas drawn");
  const handed1 = await instrument(page);
  const dropped = await page.$$eval('iframe[data-frame-kind="canvas"]', (els) => els.map((e) => Number(e.dataset.dropped || "0")).reduce((a, b) => a + b, 0));
  m.instrument_check = {
    validation: { chord_then_ready_then_live_ready: firstValidation.ordered, ready_frame_is_not_the_live_frame: firstValidation.frame !== firstValidation.live },
    open: {
      chord_then_ready: firstOpen.ordered,
      ready_frame_place: firstOpen.place,
      ready_frame_thread: firstOpen.thread,
      received_between: firstOpen.between,
      fresh_live_frame_with_no_validation_between: firstOpen.place === "canvas" && firstOpen.fresh && firstOpen.thread === "mo",
    },
    bridge_handed_every_message_on: handed1.seen === handed1.handed && handed1.seen > handed0.seen,
    bridge_dropped: dropped,
    tree_reached_prism: working.working === "0.1.0",
    canvas_answers_and_opens: draws === "measure",
  };
  const instrumentOk = firstValidation.ordered && firstValidation.frame !== firstValidation.live && firstOpen.ordered &&
    m.instrument_check.open.fresh_live_frame_with_no_validation_between &&
    m.instrument_check.bridge_handed_every_message_on &&
    dropped === 0 && m.instrument_check.tree_reached_prism && m.instrument_check.canvas_answers_and_opens;
  if (!instrumentOk) throw new Error(`the instrument's own check failed: ${JSON.stringify(m.instrument_check)}`);
  await showCanvas(page, "start");
  await archiveThread(page, "mo");

  const open = [];
  const validation = [];
  const round = (x) => Math.round(x * 10) / 10;
  const pct = (values) => {
    const p = lib.percentiles(values);
    return { p50: p.p50 === null ? null : round(p.p50), p95: p.p95 === null ? null : round(p.p95), clock: CLOCK };
  };
  const tally = () => {
    m.counts = { open: open.length, validation: validation.length };
    m.frame_open_ms = { ...pct(open), from: "the chord on the daily thread", to: "the shell's receipt of the live canvas frame's ready" };
    m.validation_ms = { ...pct(validation), from: "the chord on the daily thread", to: "the shell's receipt of the validation frame's ready" };
    m.samples_ms = { open: open.map(round), validation: validation.map(round) };
  };
  tally();
  for (let i = 1; i <= SAMPLES; i++) {
    await measured(`open${i}`);
    const s = freshOpen(`open${i}`, await sampleOpen(page, `open${i}`));
    if (!s.ordered) throw new Error(`frame open ${i} has its marks out of order`);
    open.push(s.ms);
    tally();
    await showCanvas(page, "start");
    await archiveThread(page, `open${i}`);
  }
  for (let i = 1; i <= SAMPLES; i++) {
    const written = await ask({ op: "write", canvas: "measure", kind: "measure", desktop: {} });
    if (!OK(written)) throw new Error(`canvas.write refused measure: ${JSON.stringify(written)}`);
    await measured(`val${i}`);
    const s = await sampleValidation(page, `val${i}`);
    if (!s.ordered) throw new Error(`validation ${i} has its marks out of order`);
    validation.push(s.ms);
    tally();
    await showCanvas(page, "start");
    await archiveThread(page, `val${i}`);
  }
  await publishLayout(layout());
}

// ---- running one browser --------------------------------------------------------

// After a step that failed: the shell opened again with its fallback, if
// any, tried again, every thread a step made archived, and the layout and
// the starting threads' arrangements as a browser starts on them.
async function recover(page) {
  await openShell(page).catch(() => null);
  if (await notice(page)) {
    await openNotice(page)
      .then(() => page.click('#system-layer-desktop-notice button[phx-value-offer="retry"]'))
      .catch(() => null);
  }
  for (const name of order.filter((n) => n !== "start" && !BASE_THREADS.some((t) => t.name === n))) {
    await archiveThread(page, name).catch(() => null);
  }
  await resetThreads().catch(() => null);
}

async function runBrowser(name, viewport, proxy, receiver, udp, { only, measuring }) {
  let browser;
  try {
    browser = await lib.launchBrowser(name, proxy);
  } catch (error) {
    for (const step of ORDER.filter((s) => browsersOf(s).includes(name))) absent(step, name, error.message);
    return;
  }
  record.browsers[name] = browser.version();
  swipePointer = name === "chromium" && viewport.posture === "hand" ? "touch" : "mouse";
  const steps = ORDER.filter((s) => browsersOf(s).includes(name) && (!only || only.includes(s)));
  const ctx = await context(browser, name, BASE, COOKIE, viewport);
  try {
    const page = await ctx.newPage();
    page.__log = [];
    page.on("console", (m) => {
      if (!m.text().startsWith("cyfr-proof:")) page.__log.push(redact(`${m.type()}: ${m.text()}`).slice(0, 200));
    });
    page.on("pageerror", (e) => page.__log.push(redact(`pageerror: ${e.message}`).slice(0, 200)));
    await resetThreads();
    await openShell(page);
    for (const step of steps) {
      let thrown = false;
      try {
        await STEP_FNS[step](page, name, { proxy, receiver, udp, viewport });
      } catch (error) {
        thrown = true;
        note(step, name, false, { error: redact(error.message).slice(0, 400), ...(error.facts ? { close: error.facts } : {}) });
      }
      // Each result the step noted FAILED, by its own check or by a throw,
      // carries what the shell draws once the step has ended, before the
      // shell is opened again, with the page's moves and switches up to then.
      if (failedSince.length) {
        const shell = redacted(await diagnose(page).catch(() => null));
        for (const one of failedSince.splice(0)) one.shell = shell;
      }
      if (thrown) await recover(page);
    }
    if (measuring) {
      try {
        await measurement(page);
      } catch (error) {
        record.measurement.error = redact(error.message).slice(0, 400);
        record.measurement.shell = redacted(await diagnose(page).catch(() => null));
      }
    }
  } finally {
    await ctx.close().catch(() => null);
    await browser.close().catch(() => null);
  }
}

const STEP_FNS = {
  two_canvases: (page, name, { viewport }) => stepTwoCanvases(page, name, viewport),
  attention_moves: (page, name, { viewport }) => stepAttentionMoves(page, name, viewport),
  finished_fold: (page, name, { viewport }) => stepFinishedFold(page, name, viewport),
  kanban_layout: (page, name, { viewport }) => stepKanbanLayout(page, name, viewport),
  kanban_move: (page, name, { viewport }) => stepKanbanMove(page, name, viewport),
  overview_layout: (page, name, { viewport }) => stepOverviewLayout(page, name, viewport),
  overview_answer: (page, name, { viewport }) => stepOverviewAnswer(page, name, viewport),
  village_layout: (page, name, { viewport }) => stepVillageLayout(page, name, viewport),
  village_act: (page, name, { viewport }) => stepVillageAct(page, name, viewport),
  switch: async () => {},
  written_canvas: (page, name) => stepWrittenCanvas(page, name),
  feed_chart: (page, name) => stepFeedChart(page, name),
  app_over_canvas: (page, name) => stepAppOverCanvas(page, name),
  dock: (page, name, { viewport }) => stepDock(page, name, viewport),
  window_drag: (page, name, { viewport }) => stepWindows(page, name, viewport),
  tile_narrows: async () => {},
  covered_windows: async () => {},
  frame_kept: (page, name, { viewport }) => stepFrameKept(page, name, viewport),
  hidden_canvas: (page, name) => stepHiddenCanvas(page, name),
  aqua_afloat: (page, name, { viewport }) => stepAquaAfloat(page, name, viewport),
  aqua_docked: (page, name, { viewport }) => stepAquaDocked(page, name, viewport),
  controls: (page, name, { viewport }) => stepControls(page, name, viewport),
  thread_menu: (page, name, { viewport }) => stepThreadMenu(page, name, viewport),
  kanban_members: (page, name, { viewport }) => stepKanbanMembers(page, name, viewport),
  state_board: (page, name, { viewport }) => stepStateBoard(page, name, viewport),
  card_link: (page, name, { viewport, receiver }) => stepCardLink(page, name, viewport, receiver),
  request: (page, name) => stepRequest(page, name),
  connection_allowlist: (page, name) => stepConnectionAllowlist(page, name),
  policy: (page, name, { proxy, receiver, udp }) => stepPolicy(page, name, proxy, receiver, udp),
  playground: (page, name, { proxy, receiver, udp, viewport }) => stepPlayground(page, name, proxy, receiver, udp, viewport),
  card_double_click: (page, name) => stepCardDoubleClick(page, name),
  question_double_click: (page, name) => stepQuestionDoubleClick(page, name),
  validation_failures: (page, name) => stepValidationFailures(page, name),
  crash_fallback: (page, name, { viewport }) => stepCrashFallback(page, name, viewport),
  disconnect: (page, name, { proxy, viewport }) => stepDisconnect(page, name, proxy, viewport),
  failed_fire: (page, name) => stepFailedFire(page, name),
  page_reload: (page, name) => stepPageReload(page, name),
  walkthrough: (page, name) => stepWalkthrough(page, name),
};

let BASE = null;
let COOKIE = null;
// The second person's cookie and shell, the other member of the shared
// threads' steps.
let MEMBER_COOKIE = null;
let MEMBER_SHELL_URL = null;
let HOME = null;

// The local UDP listener a worker's peer connection would send to.
function startUdp() {
  return new Promise((resolve) => {
    const socket = createSocket("udp4");
    const udp = { packets: 0, port: null, close: () => socket.close() };
    socket.on("message", () => { udp.packets += 1; });
    socket.bind(0, "127.0.0.1", () => {
      udp.port = socket.address().port;
      resolve(udp);
    });
  });
}

// ---- the record's table ----------------------------------------------------------

function renderMd(rec) {
  const cell = (step, browser) => {
    const on = browsersOf(step);
    if (!on.includes(browser)) return "Chromium only";
    const e = rec.steps[step] && rec.steps[step].browsers[browser];
    return e ? e.result : "not reached";
  };
  const m = rec.measurement;
  const budget = budgetOf(rec.host.class);
  const row = (label, key, count) => `| ${label} | ${count} | ${m[key] ? m[key].p50 : null} | ${m[key] ? m[key].p95 : null} | ${budget ? `${budget.stat} ${budget[key]}` : "none"} | ${m[key] ? m[key].clock : CLOCK} |`;
  return [
    `# The canvas proof: ${rec.viewport} (${rec.device}, posture ${rec.posture})`,
    "",
    `Recorded on ${rec.date} on ${rec.host.name} (${rec.host.cpu}, ${rec.host.cores} cores), host class ${rec.host.class}, on a SQLite cell, in the pinned Playwright image.`,
    `Browsers: ${ALL.map((b) => `${b} ${rec.browsers[b] || "absent"}`).join(", ")}.`,
    `Feed results: fixed results the fixture accepted; no run executed (${rec.executed_runs} executed).`,
    ...(rec.narrowed ? ["", `Narrowed run (${JSON.stringify(rec.narrowed)}): not the proof's record.`] : []),
    "",
    `| step | ${ALL.join(" | ")} |`,
    `|---|${ALL.map(() => "---").join("|")}|`,
    ...STEPS.map(([step]) => `| ${step} | ${ALL.map((b) => cell(step, b)).join(" | ")} |`),
    "",
    `## Measurement (Chromium ${rec.browsers.chromium || "absent"}, ${rec.viewport})`,
    "",
    `| number | samples | p50 (ms) | p95 (ms) | budget (ms) | clock |`,
    `|---|---|---|---|---|---|`,
    row("frame open: the chord to the shell's receipt of ready", "frame_open_ms", m.counts ? m.counts.open : 0),
    row("validation: the chord to the shell's receipt of the validation ready", "validation_ms", m.counts ? m.counts.validation : 0),
    ...(m.error ? ["", `The measurement did not finish: ${m.error}`] : []),
    "",
  ].join("\n");
}

// ---- main ------------------------------------------------------------------------

async function main() {
  const argv = process.argv.slice(2);
  if (argv[0] === "--check-record") {
    const rec = JSON.parse(readFileSync(argv[1], "utf8"));
    const known = argv[2] && existsSync(argv[2]) ? JSON.parse(readFileSync(argv[2], "utf8")) : [];
    const fails = recordChecks(rec, known);
    for (const f of fails) console.error(`record check FAILED: ${f}`);
    if (fails.length) process.exit(1);
    console.log("ok: the record passes its checks");
    return;
  }

  const [segment, cookie, outDir, viewportName, narrowing, hostClass, memberSegment, memberCookie] = argv;
  const viewport = VIEWPORTS[viewportName];
  if (!segment || !cookie || !outDir || !viewport || !budgetOf(hostClass) || !memberSegment || !memberCookie) {
    console.error(`usage: node proof.mjs SEGMENT COOKIE OUT_DIR desktop|720x720 NARROWING ${Object.keys(BUDGET_MS).join("|")} MEMBER_SEGMENT MEMBER_COOKIE`);
    process.exit(64);
  }
  lib = await import("../browser/lib.mjs");
  sleep = lib.sleep;
  OUT = outDir;
  COOKIE = cookie;
  MEMBER_COOKIE = memberCookie;
  secrets.push(cookie, memberCookie);
  mkdirSync(outDir, { recursive: true });

  const narrowed = {};
  for (const pair of (narrowing || "").split(";").filter(Boolean)) {
    const [k, v] = pair.split("=");
    if (k === "browsers" || k === "steps") narrowed[k] = v.split(",");
    if (k === "measure") narrowed.measure = v !== "0";
  }

  const host = { name: hostname(), cpu: (cpus()[0] || {}).model || "unknown", cores: cpus().length, class: hostClass };
  const date = new Date().toISOString().slice(0, 10);
  Object.assign(record, {
    suite: "canvas",
    viewport: viewportName, posture: viewport.posture, device: viewport.device,
    executed_runs: 0, feed_results: "fixed",
    date, host,
  });
  if (Object.keys(narrowed).length) record.narrowed = narrowed;
  Object.assign(record.measurement, { date, host, viewport: viewportName, clock: CLOCK, counts: { open: 0, validation: 0 }, budget_ms: BUDGET_MS[hostClass] });

  const receiver = await lib.startReceiver();
  const udp = await startUdp();
  const homes = lib.readHomes();
  HOME = lib.homeOf(homes.homes);
  BASE = HOME.origin;
  SHELL_URL = `${BASE}/a/${encodeURIComponent(segment)}`;
  MEMBER_SHELL_URL = `${BASE}/a/${encodeURIComponent(memberSegment)}`;
  const proxy = await lib.startProxy({ ...homes, receiver, bodies: false });

  let failure = null;
  try {
    // The starting workspace threads, once for every browser, oldest first.
    for (const t of BASE_THREADS) await makeThread(t.name, t.canvas);
    for (const name of ALL.filter((b) => !narrowed.browsers || narrowed.browsers.includes(b))) {
      const measuring = name === "chromium" && narrowed.measure !== false;
      await runBrowser(name, viewport, proxy, receiver, udp, { only: narrowed.steps || null, measuring });
    }
    record.measurement.chromium = record.browsers.chromium || null;
    // A request still in flight reaches the account before it is read
    // whole; the check's control is a request injected after every step.
    await sleep(2500);
    const late = playgroundFormRequests(receiver.log, proxy.seen);
    const injected = playgroundFormRequests([...receiver.log, { method: "POST", path: PLAYGROUND_FORM }], proxy.seen);
    if (injected.length <= late.length) throw new Error("the whole account's check passed a request injected late");
    if (late.length) throw new Error(`the playground's form reached the other origin: ${late.join(", ")}`);
  } catch (error) {
    failure = redact(error.stack || String(error)).slice(0, 2000);
    console.error(`FAIL: ${failure}`);
  } finally {
    proxy.close();
    receiver.close();
    udp.close();
  }

  const final = redacted(record);
  writeFileSync(join(outDir, "canvas-proof.json"), JSON.stringify(final, null, 2) + "\n");
  const md = renderMd(final);
  writeFileSync(join(outDir, "canvas-proof.md"), md);
  console.log(md);

  const fails = recordChecks(final, secrets);
  for (const f of fails) console.error(`record check FAILED: ${f}`);
  const unheld = STEPS.some(([step, browsers]) => browsers.some((b) => {
    const e = final.steps[step] && final.steps[step].browsers[b];
    return !e || e.result !== "held";
  }));
  if (failure || fails.length || unheld) {
    console.error("FAIL: the canvas proof did not hold");
    process.exit(1);
  }
  console.log("ok: every step held, the measurement has its samples within their budgets and the record passes its checks");
}

main().catch((error) => {
  console.error(`FAIL: ${redact(error.stack || String(error))}`);
  process.exit(1);
});
