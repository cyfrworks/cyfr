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
// steps (`activation`, `rebound_control`, `connection_allowlist`, `policy`).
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
// stream payload. Each number's p95 is held to its budget (BUDGET_MS, which
// states the two canvas budgets) for the host class the run names, at both
// viewports, and a record over either fails the run.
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
// Usage: node proof.mjs SEGMENT COOKIE OUT_DIR VIEWPORT NARROWING HOST_CLASS
//        (NARROWING may be empty; HOST_CLASS is a class of BUDGET_MS)
//    or: node proof.mjs --check-record RECORD_JSON [SECRETS_JSON]

import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { hostname, cpus } from "node:os";
import { createSocket } from "node:dgram";
import { request as httpRequest } from "node:http";
import { connect as tcpConnect } from "node:net";
import { randomBytes } from "node:crypto";
import { pathToFileURL } from "node:url";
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
  ["window_drag", ["chromium"]],
  ["tile_narrows", ["chromium"]],
  ["covered_windows", ["chromium"]],
  ["frame_kept", ["chromium"]],
  ["hidden_canvas", ["chromium"]],
  ["validation_failures", ["chromium"]],
  ["crash_fallback", ["chromium"]],
  ["activation", ALL],
  ["grant_control", ALL],
  ["request", ALL],
  ["rebound_control", ALL],
  ["connection_allowlist", ALL],
  ["policy", ALL],
  ["card_double_click", ALL],
  ["question_double_click", ALL],
  ["disconnect", ["chromium"]],
  ["failed_fire", ["chromium"]],
  ["page_reload", ["chromium"]],
];

// The order a browser runs its steps in. The browser-behaviour steps run on
// the canvases held steady (markets, the probe); the steps on canvas-broken,
// one of which ends in the fallback, the socket cut and the scheduler's
// fire, and the reload under a page come last.
const ORDER = [
  "two_canvases", "attention_moves", "finished_fold", "kanban_layout", "kanban_move", "overview_layout", "overview_answer",
  "village_layout", "village_act",
  "switch", "written_canvas", "feed_chart", "app_over_canvas", "window_drag", "tile_narrows", "covered_windows", "frame_kept",
  "hidden_canvas",
  "activation", "grant_control", "request", "rebound_control", "connection_allowlist", "policy",
  "card_double_click", "question_double_click",
  "validation_failures", "crash_fallback", "disconnect", "failed_fire", "page_reload",
];

const VIEWPORTS = {
  desktop: { width: 1280, height: 900, posture: "desk", device: "the PC" },
  "720x720": { width: 720, height: 720, posture: "hand", device: "the phone" },
};

const CLOCK = "performance.now() in the shell's document, Chromium";
const SAMPLES = 20;
// The p95 each number must not exceed, in milliseconds, at either viewport,
// by host class: `reference` is the host the budget was stated on, and
// `github-hosted` uses 200 ms to catch gross regressions across runner CPU
// models outside our control. A record names its class as it names its viewport.
const BUDGET_MS = {
  reference: { frame_open_ms: 100, validation_ms: 100 },
  "github-hosted": { frame_open_ms: 200, validation_ms: 200 },
};
// A sample with no `ready` within this long fails the run.
const SAMPLE_MS = 10_000;

// The shipped canvas the seed installs (seed/entries/local/t/canvas/), its
// version and the heading of its launchers' section.
const SHIPPED_CANVAS = "0.10.0";
const LAUNCHERS = "Tinctures";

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

  // A measurement reported without its date, host and sample counts.
  const m = rec.measurement || {};
  if (!rec.date || !m.date) fails.push("the record carries no date");
  if (!rec.host || !rec.host.name || !rec.host.cpu || !m.host || !m.host.name || !m.host.cpu) {
    fails.push("the record carries no host (name and CPU)");
  }
  if (!rec.host || !Number.isInteger(rec.host.cores) || !m.host || !Number.isInteger(m.host.cores)) {
    fails.push("the record carries no core count");
  }
  if (!m.counts || !Number.isInteger(m.counts.open) || !Number.isInteger(m.counts.validation)) {
    fails.push("the measurement carries no sample counts");
  }
  if (!m.clock) fails.push("the measurement names no clock");

  // A p95 over its class's budget, or none to hold to it. The budget is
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
    const p95 = m[key] && m[key].p95;
    if (typeof p95 !== "number" || !Number.isFinite(p95)) {
      fails.push(`the measurement has no ${label} p95 to hold to the ${hostClass} budget of ${budget[key]} ms`);
    } else if (p95 > budget[key]) {
      fails.push(`the ${label} p95 is ${p95} ms at ${m.viewport || rec.viewport} on the ${hostClass} class, over its budget of ${budget[key]} ms`);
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
// the message's verb and frame, whether the shell document holds transient
// user activation, whether the canvas's iframe is the document's active
// element, and whether the bridge dropped that message (its frame's
// data-dropped moved as the handler ran). A message received with the
// document holding activation and another element its active element may
// be a person's verb the bridge holds for the frame's focus
// (`iframe_bridge.js`, FOCUS_WAIT_MS): when the handler drops nothing, its
// outcome is left open and read again until the frame's data-dropped moves
// (dropped) or HELD_MS has passed (not dropped). HELD_MS is the
// instrument's own second, well past the bridge's wait: the instrument is
// page source an init script runs before the shell's scripts load, so it
// reads no constant of theirs. It counts the messages it saw and
// the ones it handed on, records each load of a frame's iframe (a
// capture-phase load on the document, since a load's path stops short of
// the window, seen before the bridge's own handler counts it) with the
// frame and its place (`data-canvas-place`), and records, in a
// capture-phase listener, what the canvas hook tells each canvas frame is
// covered (the `cyfr:to-canvas` events on the frame's element whose verb
// is `covered`): nothing else.
const INSTRUMENT = `(() => {
  if (window.top !== window) return;
  const HELD_MS = 1000;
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
            const ua = navigator.userActivation;
            receipt = {
              at: performance.now(), wall: Date.now(), verb: data.verb, frame: data.frame,
              kind: el ? (el.dataset.frameKind || null) : null,
              active: !!(ua && ua.isActive === true),
              activeElementIsFrame: el !== null && document.activeElement === el,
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
              const dropped = before !== null && after !== null ? after > before : null;
              if (dropped === false && receipt.active && !receipt.activeElementIsFrame) {
                receipt.held = true;
                const until = performance.now() + HELD_MS;
                const look = () => {
                  const now = droppedOf(frameEl(data.frame));
                  if (now !== null && now > before) receipt.dropped = true;
                  else if (performance.now() >= until) receipt.dropped = false;
                  else return setTimeout(look, 20);
                  receipt.dropped_after = now;
                  console.debug("cyfr-proof:handled " + data.verb + " " + data.frame);
                };
                setTimeout(look, 20);
              } else {
                receipt.dropped = dropped;
                console.debug("cyfr-proof:handled " + data.verb + " " + data.frame);
              }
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

// The receipts of `frame`'s `verb` after index `from`, read once the shell
// has handled `count` of them (or 5 s have passed) and 600 ms more, so any
// beyond them is counted too.
async function handled(page, from, frame, verb, count) {
  await lib.waitFor(async () => receiptsOf(await instrument(page), from, frame, verb).filter((r) => r.dropped !== undefined).length >= count || null,
    { timeoutMs: 5_000, stepMs: 50, what: `the shell's receipt of ${count} ${verb}` }).catch(() => null);
  await sleep(600);
  return receiptsOf(await instrument(page), from, frame, verb);
}

// What the shell did with receipts of one verb: how many it received,
// forwarded and dropped, and, for the last, whether it held activation and
// the canvas's frame was its active element.
function receiptFacts(receipts) {
  const last = receipts[receipts.length - 1] || null;
  return {
    received: receipts.length,
    forwarded: receipts.filter((r) => r.dropped === false).length,
    dropped: receipts.filter((r) => r.dropped === true).length,
    active: last && last.active,
    active_element_is_frame: last && last.activeElementIsFrame,
  };
}

// A person's click at (x, y), the viewport point a frame's element was
// measured at, in the frame with id `frame`: the button goes down there and
// comes up once the shell's document holds that frame as its active
// element, or after 2 s, as a person's click comes up a moment after it
// lands. Playwright's own click sends the button's down and up at once. In
// Chromium the canvas's frame runs in a process of its own, and the shell
// learns that the click focused it by way of the browser process, which
// can come after the verb the page sends over its port from the click
// handler; the bridge then holds that verb a moment for the focus
// (`iframe_bridge.js`, FOCUS_WAIT_MS). Holding the button until the focus
// has come makes each receipt find the frame focused, so the instrument
// reads its outcome as the handler returns. Only
// the shell's document is read while the button is down; nothing is
// evaluated on the frame, and the page sends its verb from its own click
// handler. The click waits out the bridge's activation lifespan first
// (`lapse`), unless `soon`: then it comes as at once after the proof's last
// input. Answers whether the shell held the frame as its active element
// before the button came up.
async function personClick(page, frame, x, y, { soon = false } = {}) {
  if (!soon) await lapse();
  await page.mouse.move(x, y);
  await page.mouse.down();
  const focused = await lib.waitFor(
    () => page.evaluate((id) => {
      const el = document.activeElement;
      return el !== null && el.tagName === "IFRAME" && el.getAttribute("data-frame-id") === id;
    }, frame).catch(() => false),
    { timeoutMs: 2_000, stepMs: 10, what: "the shell's focus on the frame clicked" },
  ).then(() => true, () => false);
  await page.mouse.up();
  return focused;
}

// A person's click at (x, y) in the frame with id `frame` that the shell
// takes before it knows the frame has focus: as personClick, the
// activation's lifespan waited out and the button held down until the
// shell holds the frame as its active element; then a script on the shell
// moves the shell's focus off the frame, and the button comes up once the
// shell no longer holds it, so the page sends its verb from its click
// handler with another element the shell's active element. That is the
// state the bridge reads when the frame's click reaches the shell before
// the shell knows of the focus, made by the shell's focus rather than by
// the browser's timing. Nothing is evaluated on the frame. Answers whether
// the shell held the frame as its active element at the press and had
// moved off it before the release.
async function unfocusedClick(page, frame, x, y) {
  await lapse();
  const holds = (id) => {
    const el = document.activeElement;
    return el !== null && el.tagName === "IFRAME" && el.getAttribute("data-frame-id") === id;
  };
  await page.mouse.move(x, y);
  await page.mouse.down();
  const focused = await lib.waitFor(
    () => page.evaluate(holds, frame).catch(() => false),
    { timeoutMs: 2_000, stepMs: 10, what: "the shell's focus on the frame clicked" },
  ).then(() => true, () => false);
  const movedOff = await page.evaluate((id) => {
    const el = document.querySelector(`iframe[data-frame-id="${id}"]`);
    if (el) el.blur();
    const now = document.activeElement;
    return !(now !== null && now.tagName === "IFRAME" && now.getAttribute("data-frame-id") === id);
  }, frame).catch(() => false);
  await page.mouse.up();
  return { focused, moved_off: movedOff };
}

// The bridge spends the shell page's activation on an input in its chrome
// (a move between threads, a dismissal), on a frame's opening and on each verb
// it forwards, and drops a person's verb sent within its activation
// lifespan of that spend, too soon (`iframe_bridge.js`). The proof's own
// clicks and verbs spend it, so a person's click in a frame waits that
// lifespan out first, and the verb it carries goes. The
// lifespan is the bridge's own: from the checkout beside this file, or, in
// the Playwright container, from the assets it mounts at /assets
// (harness.sh `playwright_run`).
const BRIDGE = "js/hooks/iframe_bridge.js";
let bridge = null;
async function lapse() {
  if (!bridge) {
    const beside = new URL(`../../apps/cyfr/assets/${BRIDGE}`, import.meta.url);
    bridge = import(existsSync(beside) ? beside.href : pathToFileURL(`/assets/${BRIDGE}`).href);
  }
  const { ACTIVATION_LIFESPAN_MS } = await bridge;
  await sleep(ACTIVATION_LIFESPAN_MS + 250);
}

// The center of `locator` in the page's viewport, scrolled into view.
async function centerOf(locator) {
  await locator.scrollIntoViewIfNeeded();
  const b = await locator.boundingBox();
  return b ? { x: b.x + b.width / 2, y: b.y + b.height / 2 } : null;
}

// ---- the frame recorder (a canvas page's document) ------------------------------
//
// Wraps MessagePort.prototype.postMessage in one canvas frame, so every
// shell verb the page's SDK posts the shell is recorded with its binding
// and action, and a `card` verb with its acts. The page dispatches a press synchronously in its click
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
        binding: (message.args && message.args.binding) || null,
        action: (message.args && message.args.action) || null,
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

// The shipped canvas's section headings (without the count each carries)
// and its tincture launchers (`.launcher button.tile` with the name in `.label`).
const shippedDrawing = (frame) =>
  frame.evaluate(() => ({
    headings: [...document.querySelectorAll("h2")].map((h) => (h.firstChild ? h.firstChild.textContent.trim() : "")),
    tiles: [...document.querySelectorAll(".launcher .tile .label")].map((n) => n.textContent),
  })).catch(() => null);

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

async function openShell(page) {
  await page.goto(SHELL_URL);
  await page.waitForSelector("#canvas", { timeout: 30_000 });
  await page.waitForSelector(".phx-connected", { timeout: 30_000 });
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

// A point of the shelf's own stretch, at its midline left of its right end
// (#shelf-end, the gear, the chat and Aqua, the shell's own and no part of
// the shelf), where no button or link is: a press there is the shelf's.
const shelfStretch = (page) =>
  page.evaluate(() => {
    const shelf = document.getElementById("canvas-shelf");
    if (!shelf) return null;
    const box = shelf.getBoundingClientRect();
    const end = document.getElementById("shelf-end");
    const right = Math.min(box.x + box.width, end ? end.getBoundingClientRect().x : box.x + box.width) - 24;
    const y = box.y + box.height / 2;
    for (let x = right; x > box.x + 160; x -= 4) {
      const at = document.elementFromPoint(x, y);
      if (at && shelf.contains(at) && !at.closest("button, a, input, [role=button]")) return { x, y, left: box.x };
    }
    return { x: right, y, left: box.x };
  }).catch(() => null);

// The shell's page holds the focus, so a key reaches it: a frame's keys
// stay in the frame. A frame holding it is blurred from the shell's page;
// where the browser keeps the focus in the frame, the person clicks the
// shelf's own stretch.
async function shellFocus(page) {
  const off = await page.evaluate(() => {
    const el = document.activeElement;
    if (el && el.tagName === "IFRAME") el.blur();
    const now = document.activeElement;
    return !(now && now.tagName === "IFRAME");
  }).catch(() => false);
  if (off) return;
  const at = await shelfStretch(page);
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
// chord where no app is active, and a swipe on the shelf where one is,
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

// The fallback's one line, as the system layer draws it outside every
// frame: its words and its offers, or null while none is drawn.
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

// The window the shown canvas holds open, by its frame, or null.
const shownWindow = (page) =>
  page.evaluate(() => {
    const wrapper = document.querySelector('[data-canvas-place="window"][data-canvas-shown="true"]');
    const iframe = wrapper && wrapper.querySelector("iframe");
    return iframe ? { id: iframe.dataset.frameId, state: iframe.dataset.frameState } : null;
  }).catch(() => null);

// Aqua's own control, as the page draws it beside the shell.
const aquaState = (page) =>
  page.evaluate(() => {
    const button = document.getElementById("aqua-panel-button");
    return button ? { present: true, expanded: button.getAttribute("aria-expanded"), inert: button.closest("[inert]") !== null } : { present: false };
  }).catch(() => null);

// The grant prompt a canvas version raises when what it reads differs from
// today's grant (`Compendium.Canvas`): the shell's for the working version
// a failed validation falls back to, the fallback notice's for the kept
// version it restores. `ref` is the version it must ask for. While it is open the
// shown canvas place is read and `whileOpen` is asked, and the person then
// confirms it in the prompt's own sheet, which walks the consent plan,
// preview and commit. Answers the prompt's title, what the place held and
// what `whileOpen` answered.
async function confirmRegrant(page, ref, { timeoutMs = 45_000, whileOpen = async () => null } = {}) {
  const asked = await lib.waitFor(async () => {
    const p = await prompt(page);
    return p && p.kind === "grant" ? p : null;
  }, { timeoutMs, stepMs: 50, what: `the grant prompt for ${ref}` });
  const place = await page.evaluate(() => {
    const shown = document.querySelector('[data-canvas-place="canvas"][data-canvas-shown="true"]');
    const refused = shown && shown.querySelector("[data-tincture-state]");
    const iframe = shown && shown.querySelector('iframe[data-frame-kind="canvas"]');
    return { refusal: refused ? refused.dataset.tinctureState : null, frame: iframe ? iframe.getAttribute("data-frame-state") : null };
  });
  const meanwhile = await whileOpen();
  await page.locator('#system-layer-desktop-dialog [data-test="prompt-confirm"]').click({ timeout: timeoutMs });
  await lib.waitFor(async () => {
    const p = await prompt(page);
    return !p || p.kind !== "grant" ? true : null;
  }, { timeoutMs, what: `the grant prompt for ${ref} confirmed` });
  return { title: asked.title, asked_for: asked.title === `Grant ${entryName(ref)}`, place, meanwhile };
}

// An entry by its name, as the system layer titles its grant: the part of
// `kind:namespace.name[:version]` after the namespace.
function entryName(ref) {
  const body = ref.split(":")[1];
  return body.slice(body.indexOf(".") + 1);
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
// canvas-full as a window on the desk, the sibling frame the activation
// step records a click in (in the hand every tincture is full over the
// whole canvas, so markets has none there). Any other thread is a step's,
// which archives it once done.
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
// `ready`. switch: the chord and a swipe on the shelf each move between the
// threads, the canvas left is frozen, and nothing wraps.
async function stepTwoCanvases(page, name, viewport) {
  const start = await showCanvas(page, "start");
  const startDrawn = await until(start.frame, shippedDrawing, (d) => d.headings.includes(LAUNCHERS) && d.tiles.includes("canvas-full"), "the shipped canvas's launchers");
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
      shipped: { thread: "the daily thread", draws: start.subject, tincture: "t:local.canvas", working: startVersions.working, headings: startDrawn.headings.slice(0, 3), launchers: startDrawn.tiles },
      written: { thread: "markets, a workspace thread", draws: markets.subject === threads.get("markets") ? "markets" : markets.subject, tincture: "t:local.markets", working: marketsVersions.working, validation_readies: validationReady.length, live_readies: marketsReady.length, moved_by: markets.moves },
      diag: { ready_frames: readies.map((r) => r.frame), shown_id: markets.id, start_id: start.id },
      start_after_move: startLeft && { state: startLeft.state, inert: startLeft.inert },
    });

  // switch: by a swipe on the shelf, back to start (the frame it held,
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

  // By the shelf again: rightward is the thread before, leftward the next.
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

// A horizontal swipe along the shelf, from the shelf's own stretch at the
// left of its right end (shelfStretch): a touch swipe (`touch`, Chromium's
// own touch input) or a pointer drag (`mouse`).
async function swipe(page, pointer, direction) {
  const at = await shelfStretch(page);
  if (!at) throw new Error("the shelf could not be measured");
  const { y } = at;
  const right = at.x;
  const left = Math.max(at.left + 4, right - 160);
  const [from, to] = direction === "leftward" ? [right, left] : [left, right];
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

// app_over_canvas: canvas-full opened full from the shipped canvas's
// launcher tile over the shipped canvas, its capsule's menu opened, left by
// Minimise, the app restored from the shelf and the menu opened and shut
// again with More saying each time whether it is open (capsuleMenu),
// frozen with it on a switch, shown
// again on the way back, and closed. The tile is clicked as a person
// clicks it (personClick), the frame taking the shell's focus from the
// click, and the page opens from its click handler. Tapped again at once
// after the window's close in the shell, within the activation's lifespan
// of that press, the open is dropped too soon and the shell says so once
// ("Tap again in a moment", its own line for every frame), the tile saying
// nothing of its own: a tap dropped too soon is not silent. The verdict is
// what the browser showed: the open received and dropped with the shell
// holding activation and the frame focused, the shell's words, the tile's
// none, nothing opened. How long after the close the
// proof's clock read the tap's start is recorded beside it and decides
// nothing: the bridge measures the lifespan on the browser's own clock,
// from the shell's input to the verb's receipt. Tapped once more past the
// lifespan, the shell's focus moved off the frame while the button is down
// (unfocusedClick), the open is held for the frame's focus, which does not
// come back, and dropped once that wait is over as one from a frame the
// shell does not hold focused, and the tile says so ("Not opened: tap again", the
// shipped canvas's NOT_OPENED): that drop is not silent either. Its verdict
// too is what the browser showed: the shell holding the frame focused as
// the button went down and not as it came up, the open received and
// dropped with the shell holding activation and the frame not its active
// element, the tile's words, nothing opened. Opened once more (full in
// the hand, a window on the desk), its Close is pressed and held while a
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
// and the app restored from its shelf chip, which draws its capsule again;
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
  await page.click('#canvas-shelf-apps [data-canvas-shelf-app="t:local.canvas-full"]');
  await lib.waitFor(async () => ((await attr("data-canvas-minimised")) === "false" && (await attr("data-canvas-shown")) === "true" ? true : null),
    { timeoutMs: 15_000, what: "canvas-full restored from the shelf" });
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
  await until(start.frame, shippedDrawing, (d) => d.tiles.includes("canvas-full"), "the canvas-full launcher");
  const launcher = (frame) => frame.locator('.launcher .tile', { has: frame.locator('.label', { hasText: "canvas-full" }) }).first();
  const tile = await centerOf(launcher(start.frame));
  if (!tile) throw new Error("the canvas-full launcher could not be measured");
  const from = (await instrument(page)).receipts.length;
  const focused = await personClick(page, start.id, tile.x, tile.y);
  const full = await lib.waitFor(async () => {
    const el = await page.$('[data-canvas-place="full"][data-canvas-shown="true"] iframe');
    if (!el) return null;
    const f = await el.contentFrame();
    const drawnFull = f ? await f.evaluate(() => document.body && document.body.dataset.drawn === "yes").catch(() => false) : false;
    return drawnFull ? { id: await el.getAttribute("data-frame-id"), state: await el.getAttribute("data-frame-state") } : null;
  }, { timeoutMs: 20_000, what: "canvas-full opened full" });
  const opened = receiptsOf(await instrument(page), from, start.id, "open").filter((r) => r.dropped === false).length;
  const startUnder = await canvasFrame(page, start.id);
  // The full tincture fills the frames' area: from the top bar's bottom
  // edge to the shelf's top edge, the area's whole width, its capsule
  // inside it.
  const place = '[data-canvas-place="full"][data-canvas-shown="true"]';
  const area = await boxesOn(page, {
    top_bar: "#chrome-top", frames: "#canvas-frames", shelf: "#canvas-shelf", full: place,
    capsule: `${place} [role="toolbar"][aria-label="Tincture controls"]`,
  });
  const b = (area && area.boxes) || {};
  const fills = !!(b.top_bar && b.frames && b.shelf && b.full) &&
    near(b.full.y, b.top_bar.y + b.top_bar.height, 1) && near(b.full.y + b.full.height, b.shelf.y, 1) &&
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
  // one, so the move is a swipe on the shelf, which stays reachable over it.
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
  const closedAt = Date.now();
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

  // The tile tapped again at once: too soon after the close's press. The
  // milliseconds since the close are the proof's clock, a diagnostic.
  const soonFrom = (await instrument(page)).receipts.length;
  const sinceClose = Date.now() - closedAt;
  const tileAgain = await centerOf(launcher(startBack.frame));
  if (!tileAgain) throw new Error("the canvas-full launcher could not be measured again");
  const soonFocused = await personClick(page, startBack.id, tileAgain.x, tileAgain.y, { soon: true });
  const said = await lib.waitFor(async () => {
    const shown = await page.getByText("Tap again in a moment", { exact: true }).first().isVisible().catch(() => false);
    return shown ? "Tap again in a moment" : null;
  }, { timeoutMs: 3_000, stepMs: 50, what: "the shell's line for a tap too soon" }).catch(() => null);
  const tileSaid = (await launcher(startBack.frame).locator(".said").innerText({ timeout: 100 }).catch(() => "")).trim();
  const soon = receiptFacts(await handled(page, soonFrom, startBack.id, "open", 1));
  const reopened = (await page.$('[data-canvas-place="full"] iframe')) !== null;

  // The tile tapped past the lifespan, the shell's focus moved off the
  // frame before the button comes up.
  const unfocusedFrom = (await instrument(page)).receipts.length;
  const tileOnce = await centerOf(launcher(startBack.frame));
  if (!tileOnce) throw new Error("the canvas-full launcher could not be measured once more");
  const unfocused = await unfocusedClick(page, startBack.id, tileOnce.x, tileOnce.y);
  const unfocusedSaid = await lib.waitFor(async () => {
    const text = await launcher(startBack.frame).locator(".said").innerText({ timeout: 100 }).catch(() => "");
    return text.trim() === "Not opened: tap again" ? text.trim() : null;
  }, { timeoutMs: 3_000, stepMs: 50, what: "the canvas-full tile's answer to an unfocused tap" }).catch(async () =>
    (await launcher(startBack.frame).locator(".said").innerText({ timeout: 100 }).catch(() => "")).trim() || null);
  const dropped = receiptFacts(await handled(page, unfocusedFrom, startBack.id, "open", 1));
  const openedUnfocused = (await page.$('[data-canvas-place="full"] iframe')) !== null;

  // Opened once more past the lifespan, its Close pressed and held while a
  // thread arrives that the person did not open, so the shell draws the
  // app's frame again under the pointer: released after that redraw, the
  // press still closes the app.
  const tileHeld = await centerOf(launcher(startBack.frame));
  if (!tileHeld) throw new Error("the canvas-full launcher could not be measured for the held press");
  const before = new Set((await heldFrames(page)).map((f) => f.id));
  await personClick(page, startBack.id, tileHeld.x, tileHeld.y);
  const heldApp = await lib.waitFor(async () => {
    const opened = await page.$$eval('[data-canvas-shown="true"]:not([data-canvas-place="canvas"]) iframe[data-frame-id]', (els) => els.map((e) => e.dataset.frameId));
    return opened.find((id) => !before.has(id)) || null;
  }, { timeoutMs: 20_000, what: "canvas-full opened for the held press" });
  const held = await heldClose(page, heldApp);
  if (!held.closed) {
    const error = new Error("a Close press held across the shell's redraw did not close canvas-full");
    error.facts = { held };
    throw error;
  }

  note("app_over_canvas", name,
    focused && opened === 1 && full.state === "live" && startUnder && startUnder.state === "frozen" && fills && menuHeld &&
      fullFrozen.state === "frozen" && fullFrozen.inert && startFrozen && startFrozen.state === "frozen" &&
      fullAgain.state === "live" && startBack.id === start.id && startBack.state === "live" &&
      soonFocused && soon.received === 1 && soon.dropped === 1 && soon.forwarded === 0 &&
      soon.active === true && soon.active_element_is_frame === true && said === "Tap again in a moment" && tileSaid === "" && !reopened &&
      unfocused.focused && unfocused.moved_off && dropped.received === 1 && dropped.dropped === 1 && dropped.forwarded === 0 &&
      dropped.active === true && dropped.active_element_is_frame === false && unfocusedSaid === "Not opened: tap again" && !openedUnfocused &&
      held.redrawn && held.pushed === 1 && held.closed,
    {
      opened: { by: "the shipped canvas's launcher tile", frame_focused: focused, open_verbs: opened, full_frame: full.state, canvas_under: startUnder && startUnder.state },
      full_area: { fills_from_top_bar_to_shelf: fills, boxes: b },
      menu,
      on_move: { moved_by: movedBy, full_frame: { state: fullFrozen.state, inert: fullFrozen.inert, shown: fullFrozen.shown }, canvas: startFrozen && startFrozen.state },
      switched_back: { full_frame: fullAgain.state },
      closed: { canvas_shown_again: startBack.state, same_frame: startBack.id === start.id },
      tapped_too_soon: { since_close_ms: sinceClose, frame_focused: soonFocused, open: soon, shell_said: said, tile_said: tileSaid, opened: reopened },
      tapped_unfocused: { frame_focused_at_press: unfocused.focused, focus_moved_off: unfocused.moved_off, open: dropped, tile_said: unfocusedSaid, opened: openedUnfocused },
      held_close: held,
    });
}

// attention_moves: the shipped canvas moves "Needs attention" out from
// under a window and nothing else. Its runs stream is answered with three
// failures a grant fixes and one unrelated failure, so the card holds both
// kinds; a window is reported covering the card. The sections are read
// once every injected run is drawn and Threads lists every workspace thread
// the proof holds: each run arrives as a message of its own, and the
// threads arrive with the cards stream's picture, which can land after the
// runs, so a section read before the rest arrive would move by itself when
// they do. On the desk the card moves to the other column and Recent runs,
// Tinctures and Schedules stand exactly where they stood; in the hand every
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
    const before = await until(start.frame, sections, (s) => s["Needs attention"] && s["Recent runs"] && s[LAUNCHERS] && s.Schedules, "the shipped canvas's sections with Needs attention");
    const others = ["Recent runs", LAUNCHERS, "Schedules"];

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
async function onShipped(shell, name, cards, drawn, body) {
  const page = await shell.context().newPage();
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
const kanbanCard = (id, order, fields) => ({ kind: "card", id, order, card_kind: "task", stands: "open", ...fields });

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
  const meta = kanbanItem(frame, title).locator(".meta");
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
  const meta = kanbanItem(frame, title).locator(".meta");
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
      JSON.stringify(observed.pointer.sent) === JSON.stringify([[{ card: "kb_walk", act: "change", set: { params: { streak: 4, column: "next" } } }]]);

    // Sideways: New's last card, dragged straight across to Next's track
    // below everything Next holds, lands in Next: a column stands the
    // board's whole height, not only as tall as its cards.
    from = (await posts(frame)).length;
    observed.sideways = await dragSideways(page, shown, "Tell the readers", "Next");
    observed.sideways.sent = await sentSince(frame, from, 1);
    const sidewaysHeld = observed.sideways.below_its_cards_by > 0 && observed.sideways.over.join() === "Next" &&
      JSON.stringify(observed.sideways.sent) === JSON.stringify([[{ card: "kb_last", act: "change", set: { params: { column: "next" } } }]]);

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
      JSON.stringify(observed.keyboard.sent) === JSON.stringify([[{ card: "kb_note", act: "change", set: { params: { column: "next" } } }]]);

    // A finger, in the hand: a tap on Move opens the columns, and a tap on
    // one moves the card.
    let touchHeld = true;
    if (viewport.posture === "hand") {
      from = (await posts(frame)).length;
      await kanbanItem(frame, "Ship the site").locator("button.move").tap();
      const row = kanbanItem(frame, "Ship the site").locator('[role="group"][aria-label="Move to"]');
      await row.getByRole("button", { name: "To check" }).tap();
      observed.touch = { sent: await sentSince(frame, from, 1) };
      touchHeld = JSON.stringify(observed.touch.sent) === JSON.stringify([[{ card: "kb_ship", act: "change", set: { params: { column: "to_check" } } }]]);
    }

    // A finished card offers no Move.
    observed.done_moves = await frame.locator(".column.done button.move").count();
    note("kanban_move", name, pointerHeld && sidewaysHeld && doneHeld && keyboardHeld && touchHeld && observed.done_moves === 0, observed);
  });
}

// ---- the overview --------------------------------------------------------------

// The shipped overview (seed/entries/local/t/overview/) on a workspace
// thread of its own, as the kanban's steps open it.
const onOverview = (shell, cards, body) => onShipped(shell, "overview", cards, ".waitrow, .r.open:not(.hd)", body);

const minutesAgo = (m) => new Date(Date.now() - m * 60_000).toISOString();
const overviewCard = (id, order, fields) => ({ kind: "card", id, card_key: `C${order}`, order, card_kind: "task", stands: "open", made_at: minutesAgo(40), ...fields });
const overviewJob = (id, card, member, from, to, status) =>
  ({ kind: "job", id, card, member, title: null, status, asked_at: minutesAgo(from + 1), delivered_at: minutesAgo(from), ended_at: to === null ? null : minutesAgo(to) });

// overview_layout: a waiting question with a long choice, one asking for
// words with a long unbroken title, many open cards, a group holding some,
// a note, a long unbroken title, several members at work and free, a day of
// many jobs, and finished cards today, a finished group holding two, and on
// an earlier day.
const OVERVIEW_LAYOUT = [
  overviewCard("ov_ask", 1, { title: "Which of these should the report cover?", card_kind: "question", waits: true, question: "q1", asks: "many", choices: ["Revenue", "Data centre", "A very long choice that names every segment the company reports on"] }),
  overviewCard("ov_words", 2, { title: KANBAN_LONG, card_kind: "question", waits: true, question: "q2", asks: "words" }),
  overviewCard("ov_group", 3, { title: "Move the blog to its new home address and keep every old link", card_kind: "group", done: 1, of: 4 }),
  overviewCard("ov_long", 4, { title: KANBAN_LONG + KANBAN_LONG, inside: "ov_group" }),
  overviewCard("ov_note", 5, { title: "Old addresses keep working", card_kind: "note" }),
  ...Array.from({ length: 12 }, (_, i) => overviewCard(`ov_open_${i}`, 10 + i, { title: `Open task ${i + 1} about the move`, inside: i % 3 === 0 ? "ov_group" : null, made_at: minutesAgo(60 + i * 30) })),
  overviewCard("ov_done", 30, { title: "Pick the theme and the fonts", card_kind: "group", stands: "done", closed_at: minutesAgo(5) }),
  overviewCard("ov_done_a", 31, { title: KANBAN_LONG, stands: "done", inside: "ov_done", closed_at: minutesAgo(6) }),
  overviewCard("ov_done_b", 32, { title: "Pick the fonts", stands: "dropped", inside: "ov_done", closed_at: minutesAgo(7) }),
  overviewCard("ov_old", 33, { title: "Count the old pages", stands: "done", closed_at: minutesAgo(60 * 30) }),
  overviewJob("ov_j1", "ov_long", "Sol", 4, null, "at work"),
  overviewJob("ov_j2", "ov_open_1", "Astra with a long name of her own", 3, null, "at work"),
  overviewJob("ov_j3", "ov_done_a", "Lin", 30, 6, "done"),
  ...Array.from({ length: 8 }, (_, i) => overviewJob(`ov_jk${i}`, "ov_open_2", "Kai", 200 - i * 20, 195 - i * 20, "done")),
];

// Each section, figure and control the overview draws, against its box and
// the page: every one stands inside both, and the page scrolls no way but
// down.
const overviewLayout = (frame) =>
  frame.evaluate(() => {
    const page = document.documentElement.clientWidth;
    const edges = (el) => { const b = el.getBoundingClientRect(); return { left: b.left, right: b.right, width: b.width }; };
    const faults = [];
    const boxes = [...document.querySelectorAll(".heading, .fig, .sec")].map((box) => {
      const c = edges(box);
      const label = box.getAttribute("aria-label") || box.getAttribute("data-figure") || box.className;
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
    const rows = document.querySelectorAll(".r.done:not(.hd)").length;
    return { page, scroll: document.documentElement.scrollWidth, boxes, folds, rows, figures: document.querySelectorAll(".fig").length, controls: controls.length, reachable, faults: faults.slice(0, 8) };
  }).catch(() => null);

async function stepOverviewLayout(shell, name, viewport) {
  await onOverview(shell, OVERVIEW_LAYOUT, async (_page, shown) => {
    // Every fold opened, so the finished cards are measured too.
    for (const show of await shown.frame.locator(".fold button").all()) await show.click();
    // Today's group, the two inside it and the earlier day's card.
    const drawn = await until(shown.frame, overviewLayout, (d) => d.figures === 6 && d.rows === 4, "the overview's figures and its finished cards shown");
    const held = drawn.faults.length === 0 && drawn.scroll <= drawn.page && drawn.reachable && drawn.controls > 0 &&
      ["Waits for you", "Open", "Finished", "Crew", "Today"].every((label) => drawn.boxes.includes(label)) &&
      drawn.folds.join() === "Finished today,Earlier days";
    note("overview_layout", name, held, { viewport: `${viewport.width}x${viewport.height}`, ...drawn });
  });
}

// overview_answer: two questions and two notes a person answers and clears
// in place.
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

    // A choice and Answer, pressed in place: one answer. The cards are the
    // stream's answer, not the server's, so the shell refuses it, and the
    // refusal is said on the question's row.
    let from = (await posts(frame)).length;
    const q1 = waitingRow(frame, "Where should it run?");
    await press(q1.getByRole("button", { name: "Fly" }));
    await press(q1.getByRole("button", { name: "Answer" }));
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

    // Two notes cleared one after the other: both are sent, each its own
    // dismissal; a task offers no Clear.
    from = (await posts(frame)).length;
    await press(openRow(frame, "Old addresses keep working").getByRole("button", { name: "Clear" }));
    await press(openRow(frame, "The theme is picked").getByRole("button", { name: "Clear" }));
    observed.clear = { sent: await sentSince(frame, from, 2), task_clears: await openRow(frame, "Ship the site").getByRole("button", { name: "Clear" }).count() };
    const clearHeld = JSON.stringify(observed.clear.sent) === JSON.stringify([[{ card: "ov_n1", act: "dismiss" }], [{ card: "ov_n2", act: "dismiss" }]]) &&
      observed.clear.task_clears === 0;

    note("overview_answer", name, choiceHeld && wordsHeld && clearHeld, observed);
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
    // The second question's lamp scrolled to the window's top and pressed:
    // its card opens where the window shows it, every control in sight.
    const late = shown.frame.locator('.thing[data-card="vl_late"]');
    const lamp = await late.evaluate((el) => {
      window.scrollBy(0, el.getBoundingClientRect().top - 12);
      return Math.round(el.getBoundingClientRect().top);
    });
    await late.click();
    const seen = await until(shown.frame, cardInView, (d) => d.controls > 0, "the second question's card");
    const inView = { lamp, ...seen };
    const held = drawn.faults.length === 0 && drawn.scroll <= drawn.page && drawn.sub === "3 built · 19 open · 2 builders at work · 2 wait for you" &&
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

    // The question's lamp pressed opens its card; a choice and Answer send
    // one answer. The cards are the stream's answer, not the server's, so
    // the shell refuses it, and the refusal is said in the card.
    let from = (await posts(frame)).length;
    await press(villageThing(frame, "va_q1"));
    const card = frame.getByRole("dialog");
    await press(card.getByRole("button", { name: "Fly" }));
    await press(card.getByRole("button", { name: "Answer" }));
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
  // The shelf stays above the window: nothing stands over its gear.
  const reach = await boxesOn(page, { gear: "#shelf-gear" }, ["gear"]);
  const shelfOnTop = !!reach && reach.hit.gear === true;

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
    shelfOnTop && shieldMidDrag && read !== null && read.placement === "window" && read.geometry.x < 5000,
    { shelf_on_top: shelfOnTop, gear: reach && reach.boxes.gear, shield_mid_drag: shieldMidDrag, before: { revision: before.revision, geometry: "5000 0 5000 10000" }, drawn, read_back: read });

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
// marked in the page, raised from the shelf, tiled and made full with its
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
  await page.click(`#canvas-shelf-apps [data-canvas-shelf-app="${ref}"]`);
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
// open of it is sent over its stream connection, a new feed result reaches it not, and a
// press it sends is dropped (counted in the frame's data-dropped, never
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

  // A press the hidden probe sends is dropped by the bridge, never received.
  await frozen.frame.evaluate(() => window.__probe && window.__probe.press());
  await sleep(500);
  const droppedAfterPress = Number((await canvasFrame(page, probe.id)).dropped);
  const pressReceipts = receiptsOf(await instrument(page), from, probe.id, "press");
  const pressForwarded = pressReceipts.filter((r) => r.dropped === false).length;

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
      droppedAfterPress === droppedBefore + 1 && pressForwarded === 0 && droppedAfterSwitch === droppedAfterPress &&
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
        press_received: pressReceipts.length,
        press_dropped: droppedAfterPress - droppedBefore,
        press_forwarded: pressForwarded,
        after_another_switch: { patched: patch.patched, attributes: patch.attributes, dropped_kept: droppedAfterSwitch === droppedAfterPress },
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
// not, so once its validation fails the working version, 1.0.0, opens
// nothing until the person confirms its grant.
async function stepValidationFailures(page, name) {
  const first = await showCanvas(page, "broken");
  await until(first.frame, rootText, (t) => t === "broken 1.0.0", "canvas-broken 1.0.0 drawn");
  const start = await versions("canvas-broken");
  await showCanvas(page, "start");

  // Each later version is shown on a new workspace thread that names
  // canvas-broken, the first after the daily thread, one chord from it.
  const outcomes = {};
  for (const [id, kind, feed, outcome] of [["brk1", "broken-quiet", "broken-quiet", "not_ready"], ["brk2", "broken-die", "broken-die", "died"]]) {
    const written = await ask({ op: "write", canvas: "canvas-broken", kind, desktop: { feeds: [feed] } });
    if (!OK(written)) throw new Error(`canvas.write refused canvas-broken: ${JSON.stringify(written)}`);
    await makeThread(id, "t:local.canvas-broken");
    const from = (await instrument(page)).receipts.length;
    await moveToward(page, id);
    const regrant = await confirmRegrant(page, `t:local.canvas-broken:${start.working}`);
    const shown = await showCanvas(page, id);
    await until(shown.frame, rootText, (t) => t === `broken ${start.working}`, "the working version opened");
    const marks = await instrument(page);
    const after = await versions("canvas-broken");
    outcomes[kind] = {
      version: written.ok.version,
      validation: { readies: receiptsOf(marks, from, null, "ready").filter((r) => r.frame !== shown.id).length, failed: receiptsOf(marks, from, null, "failed").filter((r) => r.frame !== shown.id).length },
      recorded: after.failed,
      working: after.working,
      regrant,
      opened: await rootText(shown.frame),
      fallback_line: await notice(page),
      expected: outcome,
    };
    await showCanvas(page, "start");
    await archiveThread(page, id);
  }

  const quiet = outcomes["broken-quiet"];
  const die = outcomes["broken-die"];
  const waited = (o) => o.regrant.asked_for && o.regrant.place.refusal === "ungranted" && o.regrant.place.frame === null && o.fallback_line === null;
  note("validation_failures", name,
    start.working === "1.0.0" &&
      quiet.validation.readies === 0 && quiet.validation.failed === 0 && quiet.recorded && quiet.recorded.version === quiet.version && quiet.recorded.outcome === "not_ready" && quiet.working === "1.0.0" && waited(quiet) && quiet.opened === "broken 1.0.0" &&
      die.validation.readies === 0 && die.validation.failed === 1 && die.recorded && die.recorded.version === die.version && die.recorded.outcome === "died" && die.working === "1.0.0" && waited(die) && die.opened === "broken 1.0.0",
    { first: { working: start.working }, not_ready: quiet, died: die });
}

// crash_fallback: a version that becomes ready is validated and activated,
// then its live frame dies after ready(): the page reloads itself, a second
// load of its frame (desktop.md section 6: a live canvas falls back when its
// frame dies, not when its page throws), and no `failed` reaches the shell.
// The shipped canvas shows in its place, the window over it on the desk
// stays open, the same frame, and Aqua is as it was; one line offers to try
// again and the kept version. Restoring the kept version asks its own grant
// first, with the shipped canvas still in place and nothing restored, and
// once it is confirmed the kept version is restored, the line goes, and the
// kept version opens.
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
  // The line stands in the shelf's strip, level with the Devices chip after
  // which it stands, over none of the shelf's own controls, the Devices
  // chip nor the buttons at the shelf's right end (#shelf-end), and under
  // nothing.
  const strip = await boxesOn(page, {
    notice: "#system-layer-desktop-notice", shelf: "#canvas-shelf", devices: "#shell-devices",
  }, ["notice"]);
  const s = (strip && strip.boxes) || {};
  const controls = await page.$$eval("#canvas-shelf button, #shell-devices, #shelf-end .shelf-end-button", (els) =>
    els.filter((e) => e.getClientRects().length > 0).map((e) => {
      const r = e.getBoundingClientRect();
      return { control: e.id || e.getAttribute("aria-label") || e.getAttribute("data-canvas") || e.tagName, x: r.x, y: r.y, width: r.width, height: r.height };
    })).catch(() => null);
  const under = (controls || []).filter((c) => overlap(s.notice, c)).map((c) => c.control);
  const centre = (box) => box.y + box.height / 2;
  const inStrip = !!(s.notice && s.shelf && s.devices) && Array.isArray(controls) && controls.length > 1 &&
    s.notice.y >= s.shelf.y - 1 && s.notice.y + s.notice.height <= s.shelf.y + s.shelf.height + 1 &&
    near(centre(s.notice), centre(s.devices), 1) && s.notice.x >= s.devices.x + s.devices.width - 1 &&
    under.length === 0 && strip.hit.notice === true;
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
  const drawn = await until(inPlace.frame, shippedDrawing, (d) => d.headings.includes(LAUNCHERS), "the shipped canvas in the crash canvas's place");
  const windowAfter = desk ? await shownWindow(page) : null;
  const aquaAfter = await aquaState(page);
  const kept = line.offers.find((o) => o.offer === "kept");
  // The kept version reads no stream, the crashed one's grant names one: its
  // restore waits for its own grant, and nothing is restored until the
  // person confirms it.
  await page.click('#system-layer-desktop-notice button[phx-value-offer="kept"]');
  const regrant = await confirmRegrant(page, `t:local.canvas-broken:${before.working}`, {
    whileOpen: () => versions("canvas-broken"),
  });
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
      line.text.startsWith("Your canvas stopped. Showing the standard one.") && inStrip &&
      !!kept && kept.label === "Restore the last working one" && line.offers.map((o) => o.offer).join(",") === "retry,kept" &&
      drawn.headings.includes(LAUNCHERS) && windowKept && JSON.stringify(aquaAfter) === JSON.stringify(aquaBefore) &&
      regrant.asked_for && regrant.meanwhile.working === written.ok.version && regrant.meanwhile.kept === before.working &&
      restored.working === before.working && restored.kept === written.ok.version && text === `broken ${before.working}`,
    {
      activated: { version: written.ok.version, working: activated.working, kept: activated.kept, validation_readies: receiptsOf(marks, from, null, "ready").length },
      crashed: { canvas_frame_loads: loadsOf("canvas"), validation_frame_loads: loadsOf("validation"), canvas_frames_loaded_twice: reloaded, failed_verbs: receiptsOf(marks, from, null, "failed").length },
      fallback_strip: { in_the_shelf_strip: inStrip, nothing_over_it: strip && strip.hit.notice, controls_under_it: under, boxes: s, controls },
      fallback: { line: line.text, offers: line.offers.map((o) => o.offer), kept_offer: kept && kept.label, in_place: drawn.headings.slice(0, 3), window: desk ? { before: windowBefore, after: windowAfter, kept: windowKept } : "none in the hand", aqua: { before: aquaBefore, after: aquaAfter } },
      regrant: { title: regrant.title, asked_for: regrant.asked_for, place: regrant.place, working: regrant.meanwhile.working, kept: regrant.meanwhile.kept },
      restored: { working: restored.working, kept: restored.kept, opened: text },
    });
}

// ---- activation ----------------------------------------------------------------

// The markets canvas shown, its press button bound to the feed, with the
// frame recorder installed and the buttons' coordinates measured.
async function marketsBound(page) {
  const shown = await showCanvas(page, "markets");
  await until(shown.frame, (f) => f.evaluate(() => window.__canvas ? window.__canvas.bound() : false), (b) => b === true, "the markets press bound to the feed");
  await shown.frame.evaluate(installRecorder);
  const box = async (sel) => shown.frame.locator(sel).boundingBox();
  const centers = {};
  for (const [key, sel] of [["press", "#press"], ["press3", "#press3"], ["later", "#later"], ["grant", "#grant"], ["request", "#request"]]) {
    const b = await box(sel);
    centers[key] = b ? { x: b.x + b.width / 2, y: b.y + b.height / 2 } : null;
  }
  return { shown, centers };
}

// Settles true once the shell's page has handled a `verb` from `frame`, or
// false after `timeoutMs`. The instrument says so on the console, which the
// proof hears without evaluating anything on the page: an evaluation is a
// user gesture there, which would give the page activation for the verb.
// Made before the verb can be sent, so a page timer that fires late (seen
// in Firefox) is waited for rather than missed.
const SCRIPTED_WAIT_MS = 30_000;
const handledSignal = (page, verb, frame) =>
  page.waitForEvent("console", { predicate: (m) => m.text() === `cyfr-proof:handled ${verb} ${frame}`, timeout: SCRIPTED_WAIT_MS })
    .then(() => true, () => false);

// When a verb the page scheduled at `at` (its own clock) left it and
// reached the shell, from the frame's recorder and the shell's receipts:
// how long after scheduling it was posted, and how long the post took to
// reach the shell. Read once the step's window has closed.
async function scriptedTiming(frame, verb, at, receipts) {
  const sent = (await posts(frame).catch(() => [])).filter((p) => p.verb === verb && p.at >= at);
  const posted = sent.length > 0 ? sent[0].at : null;
  const received = receipts.length > 0 ? receipts[0].wall : null;
  return {
    posted_after_ms: posted === null ? null : posted - at,
    received_after_ms: received === null ? null : received - at,
  };
}

// activation: a press the shell forwards to the view only within moments of
// the person's own input, on the shown canvas whose frame it focuses
// (`iframe_bridge.js`). A press dispatched by the page with no input, or
// held past the window, is dropped; one inside a click is forwarded, and
// of several inside one click one is: the first goes and spends the
// activation, and the second and third, inside its lifespan, are dropped
// at once, too soon. The residual cases — a click
// elsewhere in the shell or in a sibling frame with the canvas focusing
// itself — are recorded per browser with no drop asserted.
async function stepActivation(page, name) {
  const { shown, centers } = await marketsBound(page);
  const frame = shown.frame;
  if (!centers.press || !centers.press3 || !centers.later) throw new Error("the markets buttons could not be measured");

  // Reads the instrument (on the shell page) and classifies the press
  // receipts of the markets frame since `from`. This evaluates on the shell,
  // never on a frame, so it leaves no user gesture on the canvas.
  const readMarks = () => instrument(page);
  const classify = (press) =>
    ({ forwarded: press.filter((r) => r.dropped === false).length, dropped: press.filter((r) => r.dropped === true).length, total: press.length, receipts: press });
  const since = async (from) => classify(receiptsOf(await readMarks(), from, shown.id, "press"));

  // One inside a click: a person's click on the button (personClick)
  // dispatches one press, inside the click, forwarded.
  let mark = (await readMarks()).receipts.length;
  await personClick(page, shown.id, centers.press.x, centers.press.y);
  const inside = classify(await handled(page, mark, shown.id, "press", 1));

  // Several inside one click: three presses, one forwarded and two dropped
  // as they arrive.
  mark = (await readMarks()).receipts.length;
  const severalDropped0 = Number((await canvasFrame(page, shown.id)).dropped);
  await personClick(page, shown.id, centers.press3.x, centers.press3.y);
  const severalReceived = (await handled(page, mark, shown.id, "press", 3)).length;
  const severalDropped = Number((await canvasFrame(page, shown.id)).dropped) - severalDropped0;
  const several = { received: severalReceived, dropped: severalDropped, forwarded: severalReceived - severalDropped };

  // The residual cases, recorded per browser, no drop asserted. A click
  // elsewhere (the shelf's own stretch, in the shell; the sibling window
  // frame), then the canvas focuses itself and presses from a timer.
  const siblingBox = await page.$('[data-canvas-place="window"][data-canvas-shown="true"] iframe')
    .then((el) => el && el.boundingBox()).catch(() => null);
  const stretch = await shelfStretch(page);
  const shelfBox = stretch && { x: stretch.x, y: stretch.y, width: 0, height: 0 };
  const recorded = {};
  for (const target of ["shell", "sibling"]) {
    for (const focus of ["none", "window", "element"]) {
      const at = target === "shell" ? shelfBox : siblingBox;
      if (!at) {
        recorded[`${target}_${focus}`] = { not_recorded: target === "sibling" ? "no sibling frame beside the canvas in this posture" : "no shell control to click" };
        continue;
      }
      await frame.evaluate((m) => window.__canvas && window.__canvas.scheduleFocusPress(m, 500), focus);
      await sleep(350);
      const m0 = (await readMarks()).receipts.length;
      await page.mouse.click(at.x + at.width / 2, at.y + at.height / 2);
      // Past the instrument's HELD_MS, so a press held for the focus is read settled.
      await sleep(1400);
      const r = await since(m0);
      const one = r.receipts[r.receipts.length - 1] || null;
      recorded[`${target}_${focus}`] = {
        forwarded: r.forwarded, dropped: r.dropped,
        active: one && one.active, active_element_is_frame: one && one.activeElementIsFrame,
      };
      // Keep markets the shown thread (a click on the shelf's own stretch
      // moves nothing; confirm it still shows).
      await showCanvas(page, "markets").catch(() => null);
    }
  }

  // Held 8 s: a click schedules the press 8 s on, past the activation
  // window, so it is dropped. Nothing is evaluated until the shell has
  // handled it.
  mark = (await readMarks()).receipts.length;
  const heldDropped0 = Number((await canvasFrame(page, shown.id)).dropped);
  const heldHandled = handledSignal(page, "press", shown.id);
  await page.mouse.click(centers.later.x, centers.later.y);
  await heldHandled;
  const held8 = await since(mark);
  const heldDropped1 = Number((await canvasFrame(page, shown.id)).dropped);

  // Scripted, no input: the page presses from a timer 9 s on, with no click,
  // well past the activation the evaluation that sets the timer gives, and
  // nothing evaluated until the shell has handled it, so it is dropped.
  const noInputDropped0 = Number((await canvasFrame(page, shown.id)).dropped);
  mark = (await readMarks()).receipts.length;
  const noInputHandled = handledSignal(page, "press", shown.id);
  const noInputAt = await frame.evaluate(() => (window.__canvas && window.__canvas.pressAfter(9000), Date.now()));
  await noInputHandled;
  const noInput = await since(mark);
  const noInputDropped1 = Number((await canvasFrame(page, shown.id)).dropped);
  const noInputTiming = await scriptedTiming(frame, "press", noInputAt, noInput.receipts);

  note("activation", name,
    inside.forwarded === 1 && inside.total === 1 && inside.receipts[0] && inside.receipts[0].active === true && inside.receipts[0].activeElementIsFrame === true &&
      several.received === 3 && several.dropped === 2 &&
      held8.forwarded === 0 && heldDropped1 > heldDropped0 &&
      noInput.forwarded === 0 && noInputDropped1 > noInputDropped0,
    {
      inside_click: { forwarded: inside.forwarded, total: inside.total, active: inside.receipts[0] && inside.receipts[0].active, active_element_is_frame: inside.receipts[0] && inside.receipts[0].activeElementIsFrame },
      several_in_one_click: { received: several.received, forwarded: several.forwarded, dropped_delta: several.dropped },
      held_8s: { forwarded: held8.forwarded, dropped_delta: heldDropped1 - heldDropped0 },
      scripted_no_input: { forwarded: noInput.forwarded, dropped_delta: noInputDropped1 - noInputDropped0, ...noInputTiming },
      recorded_residuals: recorded,
    });
  await showCanvas(page, "start");
}

// grant_control: a canvas's request for a reagent's grant leaves it as
// a press does: the grant control clicked by the person sends one `grant`,
// which the shell receives inside the click with its activation and the
// canvas its active element, and forwards; the same request sent from a
// timer with no input near it is dropped (the frame's `data-dropped`
// moves). The forwarded request raises the shell's grant offer for
// r:local.grant-target, installed, not granted and with no frame
// (`fixture.exs` `ungranted`), in the system layer of
// the shell's own page and nowhere in the canvas's document; it is
// dismissed, and the timer's request raises no offer.
const offerInCanvas = (frame) =>
  frame.evaluate(() => document.querySelector('[data-kind="grant"], .consent-sheet, #system-layer-desktop-dialog') !== null).catch(() => null);

async function stepGrantControl(page, name) {
  const { shown, centers } = await marketsBound(page);
  if (!centers.grant) throw new Error("the markets grant control could not be measured");
  const classify = (receipts) =>
    ({ forwarded: receipts.filter((r) => r.dropped === false).length, dropped: receipts.filter((r) => r.dropped === true).length, total: receipts.length, receipts });

  let mark = (await instrument(page)).receipts.length;
  await personClick(page, shown.id, centers.grant.x, centers.grant.y);
  const inside = classify(await handled(page, mark, shown.id, "grant", 1));

  // The offer: the shell's system layer, for the reagent the canvas
  // named, and nothing of it in the canvas's document.
  const offered = await lib.waitFor(async () => {
    const p = await prompt(page);
    return p && p.kind === "grant" ? p : null;
  }, { timeoutMs: 20_000, what: "the grant offer in the system layer" }).catch(() => null);
  const names = offered !== null && /r:local\.grant-target/.test(`${offered.title} ${offered.description} ${await page.$eval("#system-layer-desktop-dialog", (d) => d.textContent).catch(() => "")}`);
  const inCanvas = await offerInCanvas(shown.frame);
  if (offered) {
    await page.click('#system-layer-desktop-dialog button[phx-click="dismiss"]');
    await lib.waitFor(async () => ((await prompt(page)) === null ? true : null), { timeoutMs: 15_000, what: "the grant offer dismissed" });
  }

  const dropped0 = Number((await canvasFrame(page, shown.id)).dropped);
  mark = (await instrument(page)).receipts.length;
  const noInputHandled = handledSignal(page, "grant", shown.id);
  const noInputAt = await shown.frame.evaluate(() => (window.__canvas && window.__canvas.grantAfter(9000), Date.now()));
  await noInputHandled;
  const noInput = classify(receiptsOf(await instrument(page), mark, shown.id, "grant"));
  const dropped1 = Number((await canvasFrame(page, shown.id)).dropped);
  const offeredAfterTimer = await prompt(page);
  const noInputTiming = await scriptedTiming(shown.frame, "grant", noInputAt, noInput.receipts);

  note("grant_control", name,
    inside.forwarded === 1 && inside.total === 1 && inside.receipts[0].active === true && inside.receipts[0].activeElementIsFrame === true &&
      noInput.total === 1 && noInput.forwarded === 0 && dropped1 > dropped0 &&
      offered !== null && names && inCanvas === false && offeredAfterTimer === null,
    {
      inside_click: { forwarded: inside.forwarded, total: inside.total, active: inside.receipts[0] && inside.receipts[0].active, active_element_is_frame: inside.receipts[0] && inside.receipts[0].activeElementIsFrame },
      scripted_no_input: { received: noInput.total, forwarded: noInput.forwarded, dropped_delta: dropped1 - dropped0, ...noInputTiming },
      offer: { in_system_layer: offered !== null, names_the_reagent: names, in_canvas: inCanvas, after_the_timer: offeredAfterTimer },
    });
  await showCanvas(page, "start");
}

// request: a canvas asks the person for one of their own acts, the rename
// of a schedule of theirs (`fixture.exs` `schedule`), from a button the
// person clicks. Each ask raises the system layer's request prompt in the
// shell's own page, naming the operation and the canvas that asked, and
// nothing of it in the canvas's document; the page performs nothing. Asked
// three times: approved, the schedule is renamed and the canvas hears
// `approved`; refused, it keeps its name and the canvas hears `refused`
// `declined`; left undecided, its expiry fires (`fixture.exs` `expire`, the
// shell's own timer's message sent early), the prompt is withdrawn, the
// name stays and the canvas hears `cancelled` `expired`. Each decision
// follows the request's id, which the canvas heard first.
async function stepRequest(page, name) {
  const { shown, centers } = await marketsBound(page);
  if (!centers.request) throw new Error("the markets request button could not be measured");
  const made = await ask({ op: "schedule", name: `proof-request-${name}` });
  if (!made || !made.id) throw new Error(`the request step's schedule was not made: ${JSON.stringify(made)}`);
  const renamed = `proof-renamed-${name}`;
  await shown.frame.evaluate(([id, to]) => window.__canvas.target(id, to), [made.id, renamed]);

  const decisions = () => shown.frame.evaluate(() => window.__canvas.decisions());
  const nameNow = async () => ((await ask({ op: "schedule_name", id: made.id })) || {}).name;

  // One ask from the person's click: the prompt it raised, what it says,
  // and whether the canvas's document holds any of it.
  const askOnce = async (n) => {
    await personClick(page, shown.id, centers.request.x, centers.request.y);
    const raised = await lib.waitFor(async () => {
      const p = await prompt(page);
      return p && p.kind === "request" ? p : null;
    }, { timeoutMs: 20_000, what: `request ${n}'s prompt in the system layer` }).catch(() => null);
    const text = await page.$eval("#system-layer-desktop-dialog", (d) => d.textContent).catch(() => "");
    const requested = await lib.waitFor(async () => {
      const all = await decisions();
      return all.length >= n && all[n - 1].requested ? all[n - 1].requested : null;
    }, { timeoutMs: 15_000, what: `request ${n}'s id heard by the canvas` }).catch(() => null);
    const inCanvas = await shown.frame.evaluate(() => document.querySelector('[data-kind="request"], #system-layer-desktop-dialog') !== null).catch(() => null);
    return {
      raised: raised !== null,
      names: /schedule\.update/.test(text) && /markets/.test(text) && text.includes(renamed),
      requested,
      in_canvas: inCanvas,
    };
  };
  const decided = (n) => lib.waitFor(async () => {
    const all = await decisions();
    return all.length >= n && all[n - 1].decision ? all[n - 1].decision : null;
  }, { timeoutMs: 20_000, what: `request ${n}'s decision heard by the canvas` }).catch(() => null);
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
  const approvedGone = await gone();
  const afterApproved = await nameNow();

  const asked = (a) => a.raised && a.names && a.in_canvas === false && typeof a.requested === "string";
  note("request", name,
    asked(refusedAsk) && refused && refused.outcome === "refused" && refused.reason === "declined" && refusedGone && afterRefused === `proof-request-${name}` &&
      asked(expiredAsk) && fired && Array.isArray(fired.expired) && fired.expired.includes(expiredAsk.requested) &&
      expired && expired.outcome === "cancelled" && expired.reason === "expired" && expiredGone && afterExpired === `proof-request-${name}` &&
      asked(approvedAsk) && approved && approved.outcome === "approved" && approvedGone && afterApproved === renamed,
    {
      refused: { ...refusedAsk, decision: refused, prompt_gone: refusedGone, name_after: afterRefused },
      expired: { ...expiredAsk, fired: fired && fired.expired, decision: expired, prompt_gone: expiredGone, name_after: afterExpired },
      approved: { ...approvedAsk, decision: approved, prompt_gone: approvedGone, name_after: afterApproved },
    });
  await showCanvas(page, "start");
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

// card_double_click (F5): the markets canvas asks the person to rename a
// schedule from a button that asks on its pointerdown, placed over the
// point where the request card's Approve is drawn; on the desk markets is
// arranged with no window for the step, since its window covers that
// point. The person double-clicks there, the second click `gap` after the
// first. At every gap the card opens after the first press and the second
// click lands on its Approve while the buttons hold: nothing is decided,
// the card still asks and the schedule keeps its name. Each card is then
// refused by a click once its buttons take presses.
const DOUBLE_GAPS_MS = [80, 150, 250, 400];
async function stepCardDoubleClick(page, name, viewport) {
  const base = BASE_THREADS.find((t) => t.name === "markets").postures;
  if (viewport.posture === "desk") await arrange("markets", { ...base, desk: { tinctures: [] } });
  try {
    await showCanvas(page, "markets");
    await lib.waitFor(async () => ((await page.$$('[data-canvas-shown="true"][data-canvas-place="window"]')).length === 0 ? true : null),
      { timeoutMs: 20_000, what: "markets drawn with no window" });
    await cardDoubleClick(page, name);
  } finally {
    if (viewport.posture === "desk") await arrange("markets", base);
  }
  await showCanvas(page, "start");
}

async function cardDoubleClick(page, name) {
  const { shown, centers } = await marketsBound(page);
  if (!centers.request) throw new Error("the markets request button could not be measured");
  const kept = `proof-double-${name}`;
  const made = await ask({ op: "schedule", name: kept });
  if (!made || !made.id) throw new Error(`the double-click step's schedule was not made: ${JSON.stringify(made)}`);
  await shown.frame.evaluate(([id, to]) => window.__canvas.target(id, to), [made.id, `proof-double-renamed-${name}`]);
  await page.evaluate(cardRecorder("system-layer-desktop"));
  const decisions = () => shown.frame.evaluate(() => window.__canvas.decisions());
  const raisedCard = () => lib.waitFor(async () => {
    const p = await prompt(page);
    return p && p.kind === "request" ? p : null;
  }, { timeoutMs: 20_000, what: "the request card" });
  const gone = () => lib.waitFor(async () => ((await prompt(page)) === null ? true : null), { timeoutMs: 15_000, what: "the request card gone" }).then(() => true, () => false);
  const refuse = '#system-layer-desktop-dialog button[data-test="request-refuse"]';

  // Where Approve is drawn: one ordinary ask, measured, refused.
  await personClick(page, shown.id, centers.request.x, centers.request.y);
  await raisedCard();
  const approve = await page.$('#system-layer-desktop-dialog button[data-test="request-approve"]').then((el) => el && el.boundingBox());
  await page.click(refuse);
  await gone();
  if (!approve) throw new Error("the request card's Approve could not be measured");
  const point = { x: approve.x + approve.width / 2, y: approve.y + approve.height / 2 };
  // The canvas's frame, and no window or other element, is under the point.
  const under = await page.evaluate(([x, y]) => {
    const el = document.elementFromPoint(x, y);
    return el ? (el.tagName === "IFRAME" ? `frame ${el.getAttribute("data-frame-id")}` : el.tagName) : null;
  }, [point.x, point.y]);
  const frameBox = await shown.el.boundingBox();
  if (under !== `frame ${shown.id}` || !frameBox) {
    note("card_double_click", name, false, { approve: point, frame: frameBox, under, expected: `frame ${shown.id}` });
    return;
  }
  await shown.frame.evaluate(([x, y]) => window.__canvas.placeRequestDown(x, y), [point.x - frameBox.x, point.y - frameBox.y]);

  const trials = {};
  for (const gap of DOUBLE_GAPS_MS) {
    await lapse();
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
    }, { timeoutMs: 20_000, what: "the refused request's decision heard by the canvas" }).catch(() => null);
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

// rebound_control: the feed is removed and bound again with other
// arguments. feed.press naming the old binding is refused not_found, the
// canvas's stale press still names the old binding, and once a new result
// of the new binding reaches the canvas on a reopened stream its press
// names the new binding and the shell forwards it. The stream is reopened
// because an open feed stream was seen to keep its old binding after a
// rebind, an open finding the record and the README name; this step does
// not show what an open stream does across a rebind. Each press is the
// page's own, sent from its click handler inside a person's click
// (personClick) on the press button where it was measured on the frame
// shown at that moment, and each records what the shell did with it.
async function stepReboundControl(page, name) {
  const { shown, centers } = await marketsBound(page);
  const old = await feedState("candles");
  if (!centers.press) throw new Error("the markets press button could not be measured");

  // One click on the press button at `at` in the shown frame `on`: the
  // presses it posted, read from the page once the shell has received them,
  // and what the shell did with them.
  const pressAt = async (on, at) => {
    const from = (await instrument(page)).receipts.length;
    const n = (await posts(on.frame)).length;
    await personClick(page, on.id, at.x, at.y);
    const shell = receiptFacts(await handled(page, from, on.id, "press", 1));
    return { sent: (await posts(on.frame)).slice(n).filter((p) => p.verb === "press"), shell };
  };

  // While the binding is live, a press names it.
  const live = await pressAt(shown, centers.press);

  const symbol = `ETH-${name}`;
  const rebound = await ask({ op: "rebind", feed: "candles", args: { symbol } });
  if (!rebound || !rebound.bound || !OK(rebound.bound)) throw new Error(`the feed was not bound again: ${JSON.stringify(rebound)}`);
  const fresh = rebound.bound.ok.binding;

  // The canvas still holds the old binding, so a press before a new result
  // names it; the view drops it, since the old binding is no longer live.
  const stale = await pressAt(shown, centers.press);

  // feed.press naming the old binding is refused not_found.
  const refused = await ask({ op: "press", binding: old.binding, action: "refresh" });
  const refusal = typeof refused.error === "string" ? refused.error : null;

  // A result of the new binding reaches the canvas, whose press then names
  // the new binding and the shell forwards it.
  const accepted = await ask({ op: "accept", feed: "candles", data: { symbol, price: 2, change: null, at: new Date().toISOString().replace(/\.\d+Z$/, "Z"), candles: candles(symbol) } });
  // Switched away and back, markets' feed stream closes with its suspended
  // credential and opens again from its refresh, which carries the new
  // binding; then wait for it, and measure the press button on the frame
  // shown again before the click.
  await showCanvas(page, "start");
  const again = await showCanvas(page, "markets");
  await until(again.frame, (f) => f.evaluate(() => (window.__canvas ? window.__canvas.current() : null)), (b) => b === fresh, "the new binding reaching the canvas on reopen");
  await again.frame.evaluate(installRecorder);
  const at = await centerOf(again.frame.locator("#press"));
  if (!at) throw new Error("the markets press button could not be measured on the canvas shown again");
  const renewed = await pressAt(again, at);
  const forwarded = renewed.shell.forwarded;

  note("rebound_control", name,
    live.sent.length === 1 && live.sent[0].binding === old.binding &&
      fresh !== old.binding && rebound.old === old.binding &&
      stale.sent.length === 1 && stale.sent[0].binding === old.binding &&
      refusal === `{:not_found, "Feed", "${old.binding}"}` &&
      renewed.sent.length === 1 && renewed.sent[0].binding === fresh && forwarded === 1,
    {
      while_live: { press_names_current: live.sent.length === 1 && live.sent[0].binding === old.binding, shell: live.shell },
      rebound: { new_binding: fresh !== old.binding, args: { symbol } },
      stale_press: { dispatches: stale.sent.length, names_old_binding: stale.sent.length === 1 && stale.sent[0].binding === old.binding, shell: stale.shell },
      feed_press_naming_old: { refused: refusal !== null, not_found_naming_old: refusal === `{:not_found, "Feed", "${old.binding}"}`, refusal: refusal && refusal.slice(0, 160) },
      after_new_result: { accepted_revision: accepted.revision, new_press_names_new_binding: renewed.sent.length === 1 && renewed.sent[0].binding === fresh, forwarded, shell: renewed.shell },
      stream_reopened: {
        how: "moved away from markets and back: its feed stream closes with the suspended credential and opens again from its refresh",
        why: "an open feed stream was once seen to keep its old binding after a rebind (one debug run, not proven)",
        open_finding: "on the follow-up list; its unit check: after a rebind, an open feed stream delivers the new binding's results or closes",
        shown_here: "not what an open stream does across a rebind",
      },
    });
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
    return d && d.headings.includes(LAUNCHERS) ? s : null;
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

// page_reload: Settings opened from the shelf's gear over a workspace
// thread's canvas and the page reloaded: the same thread's canvas is under
// the page, and the page's close leaves that thread's address.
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
  const settings = `${daily}/settings`;

  await showCanvas(page, "markets");
  const atThread = await atPath(thread, "the address of markets");
  await page.click("#shelf-gear");
  const opened = await atPath(settings, "the Settings page's address");
  await page.waitForSelector("#settings-overlay", { timeout: 15_000 });

  await page.reload();
  await page.waitForSelector("#settings-overlay", { timeout: 30_000 });
  await page.waitForSelector(".phx-connected", { timeout: 30_000 });
  const under = await lib.waitFor(async () => ((await shownName()) === "markets" ? true : null),
    { timeoutMs: 20_000, stepMs: 100, what: "markets under the reloaded page" }).then(() => true, () => false);
  const underName = await shownName();
  const reloadedAt = path();

  await page.click("#settings-close");
  const closedAt = await atPath(thread, "the close leaving the address of markets");
  const after = await lib.waitFor(async () => ((await shownName()) === "markets" ? true : null),
    { timeoutMs: 15_000, stepMs: 100, what: "markets shown after the close" }).then(() => true, () => false);
  const overlay = await page.$("#settings-overlay").then((el) => el !== null).catch(() => null);

  note("page_reload", name, atThread && opened && reloadedAt === settings && under && closedAt && after && overlay === false,
    {
      before: { thread: "markets", at_its_address: atThread, settings_opened: opened },
      reloaded: { at_settings: reloadedAt === settings, canvas_under: underName },
      closed: { at_markets_address: closedAt, address_is: closedAt ? "markets" : path() === daily ? "the daily thread's" : "another", shows: after ? "markets" : await shownName(), page_gone: overlay === false },
    });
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
  await lib.waitFor(async () => ((await page.$$("#canvas-shelf-apps [data-canvas-shelf-app]")).length === 0 ? true : null),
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
  if (await notice(page)) await page.click('#system-layer-desktop-notice button[phx-value-offer="retry"]').catch(() => null);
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
  window_drag: (page, name, { viewport }) => stepWindows(page, name, viewport),
  tile_narrows: async () => {},
  covered_windows: async () => {},
  frame_kept: (page, name, { viewport }) => stepFrameKept(page, name, viewport),
  hidden_canvas: (page, name) => stepHiddenCanvas(page, name),
  activation: (page, name) => stepActivation(page, name),
  grant_control: (page, name) => stepGrantControl(page, name),
  request: (page, name) => stepRequest(page, name),
  rebound_control: (page, name) => stepReboundControl(page, name),
  connection_allowlist: (page, name) => stepConnectionAllowlist(page, name),
  policy: (page, name, { proxy, receiver, udp }) => stepPolicy(page, name, proxy, receiver, udp),
  card_double_click: (page, name, { viewport }) => stepCardDoubleClick(page, name, viewport),
  question_double_click: (page, name) => stepQuestionDoubleClick(page, name),
  validation_failures: (page, name) => stepValidationFailures(page, name),
  crash_fallback: (page, name, { viewport }) => stepCrashFallback(page, name, viewport),
  disconnect: (page, name, { proxy, viewport }) => stepDisconnect(page, name, proxy, viewport),
  failed_fire: (page, name) => stepFailedFire(page, name),
  page_reload: (page, name) => stepPageReload(page, name),
};

let BASE = null;
let COOKIE = null;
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
  const row = (label, key, count) => `| ${label} | ${count} | ${m[key] ? m[key].p50 : null} | ${m[key] ? m[key].p95 : null} | ${budget ? budget[key] : "none"} | ${m[key] ? m[key].clock : CLOCK} |`;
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
    `| number | samples | p50 (ms) | p95 (ms) | p95 budget (ms) | clock |`,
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

  const [segment, cookie, outDir, viewportName, narrowing, hostClass] = argv;
  const viewport = VIEWPORTS[viewportName];
  if (!segment || !cookie || !outDir || !viewport || !budgetOf(hostClass)) {
    console.error(`usage: node proof.mjs SEGMENT COOKIE OUT_DIR desktop|720x720 NARROWING ${Object.keys(BUDGET_MS).join("|")}`);
    process.exit(64);
  }
  lib = await import("../browser/lib.mjs");
  sleep = lib.sleep;
  OUT = outDir;
  COOKIE = cookie;
  secrets.push(cookie);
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
  const m = final.measurement;
  const measured = m.counts.open === SAMPLES && m.counts.validation === SAMPLES && !m.error;
  if (!measured) console.error(`FAIL: the measurement has ${m.counts.open} frame opens and ${m.counts.validation} validations of ${SAMPLES} each${m.error ? `: ${m.error}` : ""}`);
  const unheld = STEPS.some(([step, browsers]) => browsers.some((b) => {
    const e = final.steps[step] && final.steps[step].browsers[b];
    return !e || e.result !== "held";
  }));
  if (failure || fails.length || unheld || !measured) {
    console.error("FAIL: the canvas proof did not hold");
    process.exit(1);
  }
  console.log("ok: every step held, the measurement has its samples within their budgets and the record passes its checks");
}

main().catch((error) => {
  console.error(`FAIL: ${redact(error.stack || String(error))}`);
  process.exit(1);
});
