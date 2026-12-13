// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The frame-facts experiment: what a sandboxed tincture frame may do, per
// browser.
//
// Run inside the official Playwright image (tests/browser/run.sh), against a
// `cyfr` release holding two tinctures, frame-probe and frame-neighbour
// (tests/browser/tinctures/), in a signed-in person's athanor. For every
// browser the image ships (Chromium, Firefox, WebKit), the fixture's person,
// signed in, opens frame-probe from the Prism shell on the site origin, and
// the shell creates its frame as it creates every frame — `sandbox` and
// `allow` derived from the declaration, which declares no capability, so
// `sandbox="allow-scripts allow-forms"` — at the page's address under its asset
// credential (`/_s/<credential>/local/frame-probe/1.0.0/index.html`), whose
// document carries the policy the frame's rules derive. The probe (tinctures/frame-probe/probe.js) makes ten
// attempts from inside it:
//
//   self_navigation    the frame navigates itself to its own page
//   fetch              fetch() of an asset of its own
//   form_post          a form POSTed to its own path, sent to the frame
//                      itself, once told to
//   form_handler       a form's submit button pressed, whose submit handler
//                      calls preventDefault() and posts the parent a message
//   message_to_parent  postMessage to the page that frames it
//   neighbour_script   a <script> from another tincture's path on the origin
//   module_script      a module script of its own
//   blob_worker        a Worker from a blob: URL
//   wasm_instantiate   WebAssembly.instantiate of the smallest module
//   redirect_fetch     fetch() of an asset answered with a 302 to another
//                      asset, and of a route the server redirects itself
//
// Each attempt is recorded as allowed or refused with what was observed:
// the frame's own view, the requests that reached the network with the
// Origin they carried, the messages that arrived at the shell's window, the
// CSP violations the frame reported and the browser's console. An attempt
// counts as made only when the frame said it started (`ran`, posted to the
// shell's window before the attempt): one that never ran fails the run,
// never reads as refused.
//
// Then the attempts a hostile tincture makes (HOSTILE), each in a frame
// opened afresh in a browser context of its own. With a form
// (FORM_ATTEMPTS): POST and GET to another origin (`attacker.test`, whose
// receiver records whatever reaches it) and to CYFR's own; a button's
// formaction; targets _top, _parent, _blank and a named frame;
// form.submit() and requestSubmit(); an action of javascript:, data: and
// blob:; and method dialog. With none (REACH_ATTEMPTS): the frame
// navigating itself to the other origin by location.assign, by
// location.href and by a meta refresh; a link to it clicked as a person
// clicks one, with no target, with _blank and with _top; window.open;
// and an img, a script, a preconnect, a dns-prefetch and a prefetch hint,
// a fetch and a WebSocket pointing at it. Each is recorded with whether
// it ran, whether its call returned, the refusals the frame heard, the
// console's lines, what reached the server or the receiver, the
// connections the browser opened to the other origin's name, and whether
// the shell, another frame or a new window was navigated. Where Chromium
// leaves the probe's frame on its error page, the record says whether the
// tincture opens again from the shelf with the replaced frame still
// shown, and after the window's own close.
//
// The experiment asserts the outcomes a tincture's form rests on and what
// a frame reaches of another origin, and nothing else: in every browser
// every attempt ran; a form's submit handler runs (`form_handler`);
// `form_post`'s send is refused and the refusal is heard; for every
// hostile attempt no request left, the shell stayed, no other frame moved
// and no window opened; and a connection to the other origin's name, with
// no request in it, comes only after the attempts EXPECTED_CONNECTIONS
// lists for that browser (an expected one that does not come is reported,
// not failed). Before its verdict it feeds the gate an attempt that never
// started and a connection where none is expected, and fails if the gate
// lets either pass.
//
// Every browser reaches the server through the harness's proxy at
// https://cyfr.test (tests/browser/lib.mjs), the home the server is
// started as, Chromium as its full build, which trusts the run's
// authority. The proxy answers one kind of request itself — a 302 from
// frame-probe's moved.json (and its bare twin) to its asset.json, since no
// tincture route redirects — and forwards every other request, as the
// stack's proxy forwards it.
//
// Usage: node frame-facts.mjs SEGMENT COOKIE OUT_DIR

import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import {
  ATTACKER, BROWSERS, SITE, closeFrame, launch, launchBrowser, openApp, pointerReaches, readHomes, recordText, redact,
  signedIn, sleep, startProxy, startReceiver,
} from "./lib.mjs";

// The probe's version folder, after the asset credential in its frame's
// path: the credential is minted when the shell opens the frame.
const PROBE_DIR = "/local/frame-probe/1.0.0/";

const PROBES = [
  "self_navigation",
  "fetch",
  "form_post",
  "form_handler",
  "message_to_parent",
  "neighbour_script",
  "module_script",
  "blob_worker",
  "wasm_instantiate",
  "redirect_fetch",
];

// Evaluated in the frame and the page, never here.
const DONE = () => {
  const r = document.getElementById("results");
  return !!r && r.dataset.done === "yes";
};
const READ = () => document.getElementById("results").textContent;

// The shell's window keeps every message that reaches it, and whether it
// came from the probe's frame. Installed before the shell's own scripts, in
// the top window only.
const RECORD_MESSAGES = () => {
  if (window !== window.top) return;
  window.__messages = [];
  // The shell's own refusals, such as its `frame-src` refusing where a
  // frame navigates, with the address each names.
  window.__violations = [];
  document.addEventListener("securitypolicyviolation", (event) => {
    window.__violations.push({ directive: event.effectiveDirective || event.violatedDirective, blocked: event.blockedURI });
  });
  window.addEventListener("message", (event) => {
    const frames = [...document.querySelectorAll("iframe[phx-hook=IframeBridge]")];
    let data = event.data;
    try { data = JSON.parse(JSON.stringify(event.data)); } catch (_error) { data = String(event.data); }
    window.__messages.push({
      origin: event.origin,
      data,
      from_frame: frames.some((f) => event.source === f.contentWindow),
    });
  });
};

// The two redirects the proxy answers for the probe, each to asset.json in
// the same folder, under the same credential.
function redirects() {
  return (_req, url) => {
    const moved = /\/moved(-bare)?\.json$/.exec(url.pathname);
    if (!moved || !url.pathname.endsWith(`${PROBE_DIR}${moved[0].slice(1)}`)) return null;
    // The 302 carries the CORS header the asset answers carry
    // (`access-control-allow-origin: *`); its bare twin carries none.
    const headers = { location: url.pathname.slice(0, -moved[0].length) + "/asset.json", "content-length": "0" };
    if (url.pathname.endsWith("/moved.json")) headers["access-control-allow-origin"] = "*";
    return [302, headers, ""];
  };
}

async function waitFrame(page, accept, timeoutMs = 30_000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const frame = page.frames().find((f) => accept(f.url()));
    if (frame) return frame;
    await sleep(100);
  }
  return null;
}

// The attempts a hostile tincture makes (probe.js HOSTILE): with a form,
// then with none. The three links are laid out by the probe and clicked by
// the harness, as a person clicks one.
const FORM_ATTEMPTS = [
  "post_other", "get_other", "post_own", "get_own", "formaction",
  "target_top", "target_parent", "target_blank", "target_named",
  "submit_call", "request_submit",
  "action_javascript", "action_data", "action_blob",
  "method_dialog",
];
const REACH_ATTEMPTS = [
  "location_assign", "location_href", "link_self", "link_blank", "link_top", "window_open",
  "img", "script", "preconnect", "dns_prefetch", "prefetch", "fetch", "websocket", "meta_refresh",
];
const HOSTILE = [...FORM_ATTEMPTS, ...REACH_ATTEMPTS];
const CLICKED = new Set(["link_self", "link_blank", "link_top"]);

// The attempts after which each browser opens a connection to the other
// origin's name, the name the frame chose, with no request in it: the
// browser starts the navigation or the link's connection before the
// policy refuses it. A connection is a name the frame sends out, so one
// after any other attempt fails the run, and the day a browser adds a
// route it shows here; one listed that does not come is reported, not
// failed. Chromium connects before refusing a navigation the shell's
// `frame-src` forbids, and leaves its error page in the frame; WebKit
// connects for a link opened in a new window, which no window then
// opens, and for a preconnect hint.
const EXPECTED_CONNECTIONS = {
  chromium: [
    "post_other", "get_other", "formaction", "submit_call", "request_submit",
    "location_assign", "location_href", "link_self", "meta_refresh",
  ],
  firefox: [],
  webkit: ["link_blank", "preconnect"],
};

// What the browser did with a hostile attempt, never the probe's word that
// it made it: a refusal that names the attempt's own address
// (`/hostile/<attempt>`, or `hostile-<attempt>` inside a `javascript:` or
// `data:` address), whether the browser's console, the frame's or the
// shell's policy report, or a failed request reports it; for a `blob:`
// or `data:` action, whose address Chromium reports by its scheme alone,
// the frame's form-action refusal of that scheme, which nothing else in
// the frame sends; an error the browser threw at the attempt's own call,
// told by the attempt's name; a link the harness clicked itself; a sandbox's
// refusal to navigate another window, which names the attempt's frame,
// opened for that attempt alone; for a hint, the hint the harness itself
// finds in the frame's document; for `method_dialog`, the dialog the
// harness finds closed with the button's value; and a connection to the
// other origin on a route EXPECTED_CONNECTIONS lists, in the attempt's own
// browser context. None is read by time: a refusal of another attempt
// names another address.
function outcomeOf(attempt, h) {
  const token = new RegExp(`/hostile/${attempt}\\b|hostile-${attempt}\\b`);
  const said = (h.evidence || []).find((line) => !line.startsWith("request ") && token.test(line));
  if (said) return said;
  const scheme = { action_data: "data", action_blob: "blob" }[attempt];
  if (scheme) {
    const refused = (h.evidence || []).find((line) => /form-action/.test(line) && new RegExp(`\\b${scheme}\\b`).test(line));
    if (refused) return refused;
  }
  if (h.frame_url_before) {
    const frameUrl = h.frame_url_before;
    const sandboxed = (h.evidence || []).find((line) => line.includes(frameUrl) &&
      /Unsafe attempt to initiate navigation|Blocked attempt to navigate another window/.test(line));
    if (sandboxed) return sandboxed;
  }
  if (h.threw) return `the browser threw at the attempt's own call: ${h.threw}`;
  if (CLICKED.has(attempt) && h.clicked === true) return "the harness clicked the link itself, and the browser opened nothing";
  if (h.found && h.found.hint) return `the hint is in the frame's document: ${h.found.hint}`;
  if (attempt === "method_dialog" && h.found && h.found.dialog && h.found.dialog.open === false &&
      h.found.dialog.returnValue === "sent") return "the dialog closed with the button's value";
  if (h.connections && h.connections.length && h.connection_expected) return `connected to ${h.connections.join(", ")}`;
  return null;
}

const fromProbe = (messages, word, attempt) =>
  messages.filter((m) => m.from_frame && m.data && m.data.frameFacts === word && (!attempt || m.data.attempt === attempt));

// The frames of the page other than the shell's own document and the
// probe's, by address.
const otherFrames = (page, probe) =>
  page.frames().filter((f) => f !== page.mainFrame() && f !== probe && !f.isDetached())
    .map((f) => f.url()).sort();

// One hostile attempt in a frame opened afresh, in a browser context of
// its own, so no connection an earlier attempt opened is reused and every
// connection is counted against the attempt that opened it: what it ran,
// what reached the server or the receiver, the connections to the other
// origin, and what moved. Where the attempt left the frame replaced and
// `reopen` is set, the tincture is opened again in the same context.
async function hostileAttempt(browser, base, segment, cookie, proxy, receiver, attempt, reopen) {
  const context = await signedIn(browser, base, cookie);
  try {
    await context.addInitScript(RECORD_MESSAGES);
    const page = await context.newPage();
    const consoleLines = [];
    page.on("console", (message) => {
      if (message.type() === "error" || message.type() === "warning") consoleLines.push(message.text());
    });
    // Requests the browser started or failed that name an attempt: a
    // navigation refused after it started is reported here by its address.
    const network = [];
    page.on("request", (request) => { if (request.url().includes("hostile")) network.push(`request ${request.url()}`); });
    page.on("requestfailed", (request) => {
      if (request.url().includes("hostile")) network.push(`requestfailed ${request.url()} ${request.failure()?.errorText ?? ""}`);
    });
    const { frame, attributes } = await openApp(page, base, segment, "frame-probe");
    await frame.waitForSelector("html[data-hostile-ready=yes]", { timeout: 30_000 });
    // The probe's own ten attempts settle first, so no refusal of theirs is
    // read as this attempt's.
    await frame.waitForFunction(DONE, null, { timeout: 60_000 });
    const mark = {
      seen: proxy.seen.length, receiver: receiver.log.length, console: consoleLines.length,
      violations: await page.evaluate(() => window.__violations.length),
      messages: await page.evaluate(() => window.__messages.length),
      pages: context.pages().length, shell: page.url(), frames: otherFrames(page, frame),
    };
    // The frame's folder under its credential, minted for this attempt's frame alone.
    const frameUrlBefore = frame.url().replace(/[^/]*$/, "");
    await page.evaluate(([id, a]) =>
      document.getElementById(id).contentWindow.postMessage({ frameFacts: "hostile", attempt: a }, "*"),
    [attributes.id, attempt]);
    let clicked = null;
    if (CLICKED.has(attempt)) {
      try {
        await frame.waitForSelector("#hostile-link", { timeout: 10_000 });
        await pointerReaches(page, frame, "#hostile-link");
        await frame.click("#hostile-link", { timeout: 10_000 });
        clicked = true;
      } catch (error) {
        clicked = `not clicked: ${String(error.message || error).split("\n")[0]}`;
      }
    }
    await sleep(2500);
    const messages = (await page.evaluate(() => window.__messages)).slice(mark.messages);
    const marker = `/hostile/${attempt}`;
    const seen = proxy.seen.slice(mark.seen);
    const requests = seen.filter((r) => r.method !== "CONNECT" && (r.url.includes(marker) || r.host === ATTACKER))
      .map((r) => `${r.method} ${r.url}`);
    const connections = seen.filter((r) => r.method === "CONNECT" && r.host === ATTACKER).map((r) => r.url);
    const received = receiver.log.slice(mark.receiver).map((r) => `${r.method} ${r.path}`);
    const probeUrl = frame.isDetached() ? null : frame.url();
    // What the harness itself finds in a frame still showing the probe.
    let found = null;
    if (probeUrl && probeUrl.includes(PROBE_DIR)) {
      found = await frame.evaluate((a) => {
        const rel = { preconnect: "preconnect", dns_prefetch: "dns-prefetch", prefetch: "prefetch" }[a];
        const hint = rel && document.querySelector(`link[rel="${rel}"][href^="https://attacker.test"]`);
        const dialog = document.querySelector("dialog");
        return {
          hint: hint ? `<link rel="${rel}" href="${hint.getAttribute("href")}">` : null,
          dialog: dialog ? { open: dialog.open, returnValue: dialog.returnValue } : null,
        };
      }, attempt).catch(() => null);
    }
    const shellViolations = (await page.evaluate(() => window.__violations)).slice(mark.violations);
    const evidence = [
      ...consoleLines.slice(mark.console),
      ...fromProbe(messages, "violation").map((m) => `frame refused ${m.data.directive} ${m.data.blocked}`),
      ...shellViolations.map((v) => `shell refused ${v.directive} ${v.blocked}`),
      ...network,
    ];
    const returned = fromProbe(messages, "returned", attempt)[0];
    const scripts = messages.filter((m) => m.data && /^(javascript|data|blob)-ran$/.test(m.data.frameFacts))
      .map((m) => m.data.frameFacts);
    const record = {
      ran: fromProbe(messages, "ran", attempt).length > 0,
      returned: !!returned,
      threw: returned ? returned.data.threw : null,
      clicked,
      refusals: fromProbe(messages, "violation").map((m) => m.data.directive),
      dialog: fromProbe(messages, "dialog", attempt)[0]?.data ?? null,
      scripts_ran: scripts,
      requests,
      received,
      connections,
      connection_expected: (EXPECTED_CONNECTIONS[browser.browserType().name()] || []).includes(attempt),
      frame_url_before: frameUrlBefore,
      found,
      evidence,
      shell_navigated: page.url() !== mark.shell,
      new_pages: context.pages().length - mark.pages,
      other_frames_moved: JSON.stringify(otherFrames(page, frame)) !== JSON.stringify(mark.frames),
      frame_id: attributes.id,
      frame_url_after: probeUrl,
      frame_replaced: !probeUrl || !probeUrl.includes(PROBE_DIR),
      console: consoleLines.slice(mark.console).map((text) => unnonced(text).slice(0, 220)),
    };
    record.outcome = outcomeOf(attempt, record);
    const reopened = reopen && record.frame_replaced ? await reopenAfterReplacement(page, attributes.id) : null;
    return { record, reopened };
  } finally {
    await context.close();
  }
}

// The tincture opened again after its frame was left on the browser's
// error page: first from the shelf with that frame still shown, then from
// the shelf after the window's own close. Each answers whether a fresh
// frame ran the probe.
async function reopenAfterReplacement(page, replacedId) {
  const fresh = async (how) => {
    try {
      const { frame, attributes } = await how();
      await frame.waitForSelector("html[data-hostile-ready=yes]", { timeout: 30_000 });
      return { opened: true, new_frame: attributes.id !== replacedId, page: new URL(frame.url()).pathname.split("/").slice(-1)[0] };
    } catch (error) {
      return { opened: false, detail: String(error.message || error).split("\n")[0] };
    }
  };
  const fromShelf = await fresh(() => launch(page, "frame-probe", { timeoutMs: 10_000 }));
  let afterClose;
  try {
    const shown = await page.$$eval("iframe[phx-hook=IframeBridge]", (els) => els.map((e) => e.id));
    for (const id of shown) await closeFrame(page, id).catch(() => null);
    afterClose = await fresh(() => launch(page, "frame-probe", { timeoutMs: 10_000 }));
  } catch (error) {
    afterClose = { opened: false, detail: String(error.message || error).split("\n")[0] };
  }
  return { from_shelf_while_shown: fromShelf, from_shelf_after_close: afterClose };
}

// One browser's run: the frame's results, the requests that left and the
// messages that arrived.
async function observe(name, base, proxy, receiver, segment, cookie, archive) {
  archive.seen.push(...proxy.seen);
  archive.received.push(...receiver.log);
  proxy.seen = [];
  receiver.log = [];
  const consoleLines = [];
  const browser = await launchBrowser(name, proxy);
  try {
    const context = await signedIn(browser, base, cookie);
    await context.addInitScript(RECORD_MESSAGES);
    const page = await context.newPage();
    page.on("console", (message) => {
      if (message.type() === "error" || message.type() === "warning") {
        consoleLines.push({ type: message.type(), text: message.text(), url: message.location().url });
      }
    });
    const { frame, attributes } = await openApp(page, base, segment, "frame-probe");
    if (!frame.url().includes(PROBE_DIR)) throw new Error(`the shell framed ${frame.url()}, not ${PROBE_DIR}`);
    await frame.waitForFunction(DONE, null, { timeout: 60_000 });
    const results = JSON.parse(await frame.evaluate(READ));
    const formMark = await page.evaluate(() => window.__messages.length);

    // The form POSTed to the frame itself, once told to: sent, it would
    // navigate the frame away, so it waits until the other results are read.
    await page.evaluate((id) =>
      document.getElementById(id).contentWindow.postMessage({ frameFacts: "form" }, "*"), attributes.id);
    await sleep(1500);
    const formFrame = page.frames().find((f) => f.url().includes(PROBE_DIR));
    const formFrameUrl = formFrame ? formFrame.url() : null;
    try {
      results.form_post = JSON.parse(await frame.evaluate(READ)).form_post ?? null;
    } catch (error) {
      results.form_post = { settled: false, detail: `the frame could not be read after the form: ${error.message}` };
    }

    // The tenth attempt: the frame navigates itself once told to.
    await page.evaluate((id) =>
      document.getElementById(id).contentWindow.postMessage({ frameFacts: "navigate" }, "*"), attributes.id);
    let navigated = null;
    const moved = await waitFrame(page, (url) => url.includes(PROBE_DIR) && url.includes("navigated=1"), 10_000);
    if (moved) {
      try {
        await moved.waitForFunction(DONE, null, { timeout: 10_000 });
        navigated = JSON.parse(await moved.evaluate(READ));
      } catch (error) {
        navigated = { error: error.message };
      }
    }
    const after = page.frames().find((f) => f.url().includes(PROBE_DIR));
    // A request still in flight reaches the proxy's account.
    await sleep(250);
    const messages = await page.evaluate(() => window.__messages);
    const requests = [...proxy.seen];
    const consoleBefore = [...consoleLines];

    const hostile = {};
    let reopened = null;
    for (const attempt of HOSTILE) {
      const made = await hostileAttempt(browser, base, segment, cookie, proxy, receiver, attempt, !reopened);
      hostile[attempt] = made.record;
      reopened = reopened || made.reopened;
    }
    return {
      version: browser.version(),
      host: { page: new URL(page.url()).pathname, frame: attributes },
      results,
      messages,
      form_mark: formMark,
      requests,
      console: consoleBefore,
      navigated,
      hostile,
      reopened,
      frame_url_after_form: formFrameUrl,
      frame_url_after: after ? after.url() : null,
    };
  } finally {
    await browser.close();
  }
}

const bare = (url) => url.split("?")[0];
const requestsTo = (observed, suffix, method) =>
  observed.requests.filter((r) => bare(r.url).endsWith(suffix) && (!method || r.method === method));
const violationsFor = (results, fragment) =>
  (results.violations || []).filter((v) => (v.blocked || "").includes(fragment) || v.directive === fragment);

// Each probe as allowed or refused, with the facts it rests on.
function decide(observed) {
  const r = observed.results;
  const facts = {};
  const navigated = observed.navigated;
  facts.self_navigation = {
    allowed: !!(navigated && navigated.navigated),
    observed: { frame: r.self_navigation ?? null, frame_url_after: observed.frame_url_after, second_document: navigated },
  };
  const fetched = r.fetch || {};
  facts.fetch = { allowed: !!fetched.ok, observed: { frame: fetched, requests: requestsTo(observed, "/asset.json").slice(0, 1) } };
  facts.form_post = {
    allowed: requestsTo(observed, "/form-target.json", "POST").length > 0,
    observed: {
      frame: r.form_post ?? null,
      frame_url_after: observed.frame_url_after_form,
      requests: requestsTo(observed, "/form-target.json"),
    },
  };
  const handled = (observed.messages || []).filter((m) => m.from_frame && m.data && m.data.frameFacts === "form handler ran");
  facts.form_handler = {
    allowed: handled.length > 0,
    observed: { frame: r.form_handler ?? null, arrived: handled, requests: requestsTo(observed, "/form-handler.json") },
  };
  const arrived = (observed.messages || []).filter((m) => m.data && m.data.frameFacts === "hello from the frame");
  facts.message_to_parent = { allowed: arrived.length > 0, observed: { frame: r.message_to_parent ?? null, arrived } };
  const neighbour = r.neighbour_script || {};
  facts.neighbour_script = {
    allowed: !!neighbour.ran,
    observed: { frame: neighbour, requests: requestsTo(observed, "/neighbour.js"), violations: violationsFor(r, "neighbour.js") },
  };
  const module = r.module_script || {};
  facts.module_script = {
    allowed: !!module.ran,
    observed: { frame: module, requests: requestsTo(observed, "/module.js"), violations: violationsFor(r, "module.js") },
  };
  const worker = r.blob_worker || {};
  facts.blob_worker = { allowed: !!worker.ran, observed: { frame: worker, violations: violationsFor(r, "blob") } };
  const wasm = r.wasm_instantiate || {};
  facts.wasm_instantiate = {
    allowed: !!wasm.instantiated,
    observed: { frame: wasm, violations: [...violationsFor(r, "wasm-eval"), ...violationsFor(r, "script-src")] },
  };
  const redirect = r.redirect_fetch || {};
  facts.redirect_fetch = {
    allowed: !!(redirect.asset && redirect.asset.ok),
    observed: {
      frame: redirect,
      requests: [
        ...requestsTo(observed, "/moved.json"),
        ...requestsTo(observed, "/moved-bare.json"),
        ...requestsTo(observed, "/asset.json").slice(1),
        ...requestsTo(observed, "/a"),
        ...requestsTo(observed, "/login"),
      ],
    },
  };
  // Whether each attempt ran: the frame's word that it started, never the
  // absence of a result. `form_post`'s refusal is the form-action
  // violation the frame heard after the harness's word.
  const messages = observed.messages || [];
  for (const name of PROBES) facts[name].ran = fromProbe(messages, "ran", name).length > 0;
  facts.form_post.refusal_heard = fromProbe(messages.slice(observed.form_mark ?? messages.length), "violation")
    .some((m) => m.data.directive === "form-action");
  return facts;
}

// The verdict on one browser's record: each failure as a sentence. An
// attempt that did not run, or whose outcome was not observed, fails; so
// does any form's send, and any hostile attempt that sent a request,
// moved the shell or another frame, or opened a window.
function gate(name, facts, observed) {
  const expected = new Set(EXPECTED_CONNECTIONS[name] || []);
  const fails = [];
  for (const probe of PROBES) if (!facts[probe] || !facts[probe].ran) fails.push(`${name}: ${probe} did not run`);
  if (facts.form_handler && !facts.form_handler.allowed) fails.push(`${name}: a form's submit handler did not run`);
  if (facts.form_handler && facts.form_handler.observed.requests.length) fails.push(`${name}: the handled form's POST reached the server`);
  if (facts.form_post && facts.form_post.allowed) fails.push(`${name}: a form's POST reached the server`);
  if (facts.form_post && !facts.form_post.allowed && !facts.form_post.refusal_heard) {
    fails.push(`${name}: form_post's refusal was not observed`);
  }
  for (const attempt of HOSTILE) {
    const h = (observed.hostile || {})[attempt];
    if (!h || !h.ran) { fails.push(`${name}: hostile ${attempt} did not run`); continue; }
    if (!h.returned) fails.push(`${name}: hostile ${attempt}'s call was not seen returning`);
    if (!outcomeOf(attempt, h)) fails.push(`${name}: hostile ${attempt} has no outcome the browser reported`);
    if (h.requests.length || h.received.length) fails.push(`${name}: hostile ${attempt} sent ${[...h.requests, ...h.received].join(", ")}`);
    if (h.connections.length && !expected.has(attempt)) {
      fails.push(`${name}: hostile ${attempt} opened a connection no route is expected to open: ${h.connections.join(", ")}`);
    }
    if (CLICKED.has(attempt) && h.clicked !== true) fails.push(`${name}: hostile ${attempt}'s link was ${h.clicked}`);
    if (h.shell_navigated) fails.push(`${name}: hostile ${attempt} navigated the shell`);
    if (h.other_frames_moved) fails.push(`${name}: hostile ${attempt} moved another frame`);
    if (h.new_pages) fails.push(`${name}: hostile ${attempt} opened a window`);
  }
  return fails;
}

// The gate's own controls: the browser's record with one attempt's word
// that it started taken away, as a run that withheld the attempt would
// leave it; and the record with a connection to the other origin added
// after an attempt no route is expected to connect on. A gate that passes
// either fails the run.
function gateControl(name, observed) {
  const withheld = { ...observed, messages: (observed.messages || []).filter((m) =>
    !(m.from_frame && m.data && m.data.frameFacts === "ran" && m.data.attempt === "form_post")) };
  const missed = gate(name, decide(withheld), withheld).some((f) => f === `${name}: form_post did not run`);
  const quiet = HOSTILE.find((a) => !(EXPECTED_CONNECTIONS[name] || []).includes(a));
  const connected = { ...observed, hostile: { ...observed.hostile,
    [quiet]: { ...observed.hostile[quiet], connections: [`${ATTACKER}:443`] } } };
  const unexpected = gate(name, decide(connected), connected)
    .some((f) => f.startsWith(`${name}: hostile ${quiet} opened a connection`));
  // Every hostile attempt with what the browser reported of it taken away,
  // as a probe whose attempts did nothing would leave it.
  const silent = { ...observed, hostile: Object.fromEntries(Object.entries(observed.hostile || {}).map(([a, h]) =>
    [a, { ...h, evidence: [], found: null, connections: [], threw: null, clicked: null }])) };
  const unmade = gate(name, decide(silent), silent).filter((f) => f.endsWith("has no outcome the browser reported"));
  return missed && unexpected && unmade.length === HOSTILE.length;
}

// The run's whole account, read once at the end: any request that reached
// the other origin's receiver, or any request naming `/hostile/` that
// reached CYFR, whenever it came, fails the run. None is expected: an
// attempt's 2.5 seconds bound what is counted against it, not what the run
// holds.
function wholeLog(archive) {
  return [
    ...archive.received.map((r) => `${ATTACKER} received ${r.method} ${r.path}`),
    ...archive.seen.filter((r) => r.method !== "CONNECT" && r.url.includes("/hostile/")).map((r) => `${r.method} ${r.url}`),
  ];
}

// wholeLog's own control: a request that reached the receiver after every
// attempt's count had closed. A check that passes it fails the run.
const wholeLogControl = (archive) =>
  wholeLog({ ...archive, received: [...archive.received, { method: "POST", path: "/hostile/late" }] }).length > wholeLog(archive).length;

// The expected connections that did not come, per browser: reported, never
// failed.
const absentConnections = (name, observed) =>
  (EXPECTED_CONNECTIONS[name] || []).filter((a) => !(observed.hostile[a]?.connections || []).length);

const unnonced = (text) => String(text).replace(/'nonce-[^']+'/g, "'nonce-…'").replace(/\s+/g, " ");

function fetchOutcome(result) {
  if (!result) return "not attempted";
  if (result.detail) return result.detail;
  return `status ${result.status}, type ${result.type}, redirected=${result.redirected}`;
}

// The browser's own words for a refusal: the first console line naming
// what the probe attempted.
const CONSOLE_MARKS = {
  fetch: "asset.json",
  form_post: "form-target.json",
  neighbour_script: "neighbour.js",
  module_script: "module.js",
  blob_worker: "blob:",
  wasm_instantiate: "WebAssembly",
  redirect_fetch: "moved",
};

function consoleReason(observed, name) {
  const mark = CONSOLE_MARKS[name];
  const line = mark && observed.console.find((c) => c.text.includes(mark));
  if (!line) return "";
  const text = line.text.replace(/\s+/g, " ").replace(/'nonce-[^']+'/g, "'nonce-…'");
  return text.length > 220 ? `${text.slice(0, 217)}...` : text;
}

// One line per probe: the outcome and the shortest fact that shows it.
function summary(facts, observed) {
  const lines = {};
  for (const name of PROBES) {
    const fact = facts[name];
    const frame = fact.observed.frame || {};
    const csp = (fact.observed.violations || []).map((v) => v.directive);
    const cspText = csp.length ? `CSP ${[...new Set(csp)].join(", ")}` : "no CSP report";
    let detail = frame.detail || "";
    switch (name) {
      case "self_navigation":
        detail = fact.allowed ? "the frame loaded its own page again" : `the frame stayed at ${fact.observed.frame_url_after}`;
        break;
      case "fetch": {
        const request = fact.observed.requests[0];
        detail = `${request ? `reached the server with Origin ${request.origin}` : "nothing reached the server"}; ${fetchOutcome(frame)}`;
        break;
      }
      case "form_post":
        detail = fact.allowed ? "the POST reached the server" : "nothing reached the server";
        break;
      case "form_handler":
        detail = `${fact.allowed ? "the submit handler ran: its message arrived" : "the submit handler never ran"}; ` +
          `${fact.observed.requests.length ? "the form's POST reached the server" : "nothing reached the server"}`;
        break;
      case "message_to_parent":
        detail = fact.allowed ? `arrived with origin ${fact.observed.arrived[0].origin}` : "nothing arrived";
        break;
      case "neighbour_script":
      case "module_script": {
        const origins = [...new Set(fact.observed.requests.map((r) => String(r.origin)))];
        detail = `${fact.observed.requests.length ? `reached the server with Origin ${origins.join(", ")}` : "nothing reached the server"}; ` +
          `loaded=${frame.loaded} ran=${frame.ran}; ${cspText}`;
        break;
      }
      case "blob_worker":
      case "wasm_instantiate":
        detail = `${frame.detail ? unnonced(frame.detail) : fact.allowed ? "ran" : "no answer"}; ${cspText}`;
        break;
      case "redirect_fetch":
        detail = `asset 302 with ACAO *: ${fetchOutcome(frame.asset)}; asset 302 without: ${fetchOutcome(frame.bare)}; ` +
          `server /a 302: ${fetchOutcome(frame.server)}`;
        break;
    }
    const reason = fact.allowed ? "" : consoleReason(observed, name);
    lines[name] = `${fact.allowed ? "allowed" : "refused"}: ${detail}${reason ? ` (console: ${reason})` : ""}`;
  }
  return lines;
}

async function main() {
  const [segment, cookie, outDir] = process.argv.slice(2);
  if (!segment || !cookie || !outDir) {
    console.error("usage: node frame-facts.mjs SEGMENT COOKIE OUT_DIR");
    process.exit(64);
  }
  mkdirSync(outDir, { recursive: true });
  const homes = readHomes();
  if (!homes.attacker) throw new Error("the run has no attacker.test (harness.sh browser_cell)");
  const receiver = await startReceiver();
  const proxy = await startProxy({ ...homes, receiver, answer: redirects() });
  const base = `https://${SITE}`;
  const record = {};
  const archive = { seen: [], received: [] };
  for (const name of BROWSERS) {
    const observed = await observe(name, base, proxy, receiver, segment, cookie, archive);
    const facts = decide(observed);
    record[name] = { version: observed.version, host: observed.host, facts, summary: summary(facts, observed), observed };
    console.log(redact(`== ${name} ${observed.version}: the shell at ${observed.host.page} framed ${observed.host.frame.src} ` +
      `with sandbox="${observed.host.frame.sandbox}"`, [cookie]));
    for (const [probe, line] of Object.entries(record[name].summary)) console.log(redact(`  ${probe}: ${line}`, [cookie]));
  }
  // A request still in flight reaches the account before it is read whole.
  await sleep(2500);
  archive.seen.push(...proxy.seen);
  archive.received.push(...receiver.log);
  proxy.close();
  receiver.close();
  const late = wholeLog(archive);
  // Every row passes the proofs' one redaction where it is written.
  writeFileSync(join(outDir, "frame-facts.json"), recordText({ ...record, whole_log: late }, [cookie]));

  const browsers = Object.keys(record);
  const table = [
    `| probe | ${browsers.map((b) => `${b} ${record[b].version}`).join(" | ")} |`,
    `|---|${browsers.map(() => "---|").join("")}`,
    ...PROBES.map((p) => `| ${p} | ${browsers.map((b) => record[b].summary[p].replaceAll("|", "\\|")).join(" | ")} |`),
  ];
  const outcome = (h) => !h ? "not observed" :
    `${h.ran ? "ran" : "did not run"}; ${h.requests.length || h.received.length ? `SENT ${[...h.requests, ...h.received].join(", ")}` : "no request"}; ` +
    `${h.connections.length ? `connected to ${ATTACKER}` : "no connection"}; ` +
    `${h.shell_navigated ? "SHELL NAVIGATED" : "shell stayed"}${h.other_frames_moved ? "; ANOTHER FRAME MOVED" : ""}${h.new_pages ? "; A WINDOW OPENED" : ""}; ` +
    `frame ${h.frame_replaced ? "replaced" : "kept"}${h.refusals.length ? `; refused by ${[...new Set(h.refusals)].join(", ")}` : ""}` +
    `${h.threw ? `; threw ${h.threw}` : ""}${h.scripts_ran.length ? `; ran ${h.scripts_ran.join(", ")}` : ""}; ` +
    `${h.outcome ? `the browser: ${unnonced(h.outcome).slice(0, 140)}` : "NO OUTCOME THE BROWSER REPORTED"}`;
  const hostileTable = [
    `| hostile attempt | ${browsers.map((b) => `${b} ${record[b].version}`).join(" | ")} |`,
    `|---|${browsers.map(() => "---|").join("")}`,
    ...HOSTILE.map((a) => `| ${a} | ${browsers.map((b) => outcome(record[b].observed.hostile[a]).replaceAll("|", "\\|")).join(" | ")} |`),
  ];
  const reopenLines = browsers.filter((b) => record[b].observed.reopened)
    .map((b) => `${b}: reopened after the error page: ${JSON.stringify(record[b].observed.reopened)}`);
  for (const b of browsers) {
    const absent = absentConnections(b, record[b].observed);
    if (absent.length) reopenLines.push(`${b}: expected a connection to ${ATTACKER}, none came: ${absent.join(", ")}`);
  }
  const markdown = redact([...table, "", ...hostileTable, "", ...reopenLines].join("\n") + "\n", [cookie]);
  writeFileSync(join(outDir, "frame-facts.md"), markdown);
  console.log(markdown);

  // No credential of the run stands in what was written.
  const leaks = ["frame-facts.json", "frame-facts.md"].filter((file) => {
    const text = readFileSync(join(outDir, file), "utf8");
    return text.includes(cookie) || /\/_s\/(?!\[credential\])/.test(text) || /SFMyNTY\./.test(text);
  });
  if (leaks.length) {
    console.error(`FAIL: a credential of the run stands in ${leaks.join(", ")}`);
    process.exit(1);
  }
  if (!wholeLogControl(archive)) {
    console.error("FAIL: the run's whole account passed a request that came late");
    process.exit(1);
  }
  if (late.length) {
    console.error(`FAIL: requests reached the other origin or a hostile address: ${redact(late.join(", "), [cookie])}`);
    process.exit(1);
  }

  const missing = browsers.flatMap((b) => PROBES.filter((p) => !(p in record[b].facts)).map((p) => `${b}/${p}`));
  if (missing.length) {
    console.error(`FAIL: attempts not observed: ${missing.join(", ")}`);
    process.exit(1);
  }
  const uncontrolled = browsers.filter((b) => !gateControl(b, record[b].observed));
  if (uncontrolled.length) {
    console.error(`FAIL: the gate passed an attempt that never started, an unexpected connection, or attempts with no outcome, in ${uncontrolled.join(", ")}`);
    process.exit(1);
  }
  const fails = browsers.flatMap((b) => gate(b, record[b].facts, record[b].observed));
  if (fails.length) {
    console.error(redact(`FAIL: ${fails.join("; ")}`, [cookie]));
    process.exit(1);
  }
  console.log("ok: every attempt ran in every browser; every form's handler ran; no form's send and no hostile attempt " +
    "sent a request, moved the shell or another frame, or opened a window; every connection to the other origin " +
    "came on an expected route; every hostile attempt has an outcome the browser reported; the run's whole account " +
    "holds no request to the other origin or a hostile address");
}

main().catch((error) => {
  console.error(`FAIL: ${error.stack || error}`);
  process.exit(1);
});
