// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A real browser for Prism's proof and its measurements: this machine's
// Chrome, headless, driven over the DevTools protocol with nothing but
// Node. Windows that take the focus from each other are real ones: those a
// proof asks for by `windows`, on a display of their own where there is
// Xvfb. A page's frames are sandboxed and may live in processes of their
// own, so every frame is reached by the page it shows, never by its place.

import { spawn } from "node:child_process";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { CallArgumentsError } from "./call-arguments.ts";

const CHROME = process.env.CHROME ?? "google-chrome";
const WAIT_MS = 15_000;
/** The most a browser takes to open, whatever of that it takes it for: the first on a cold machine reads all of its program from the disk. */
const OPEN_MS = 60_000;
/** The most that is kept of what a browser writes: its last letters. */
const WRITTEN = 2_000;
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/** Polls `check` until it resolves to something truthy, and resolves to that. */
export async function until(what, check, most = WAIT_MS) {
  const started = performance.now();
  for (;;) {
    const found = await check();
    if (found) return found;
    if (performance.now() - started > most) throw new Error(`never: ${what}`);
    await sleep(20);
  }
}

/** Resolves to what `waited` does, unless that takes more than `most` ms: then it rejects, naming `what` never came. */
export function within(waited, what, most = WAIT_MS) {
  let late;
  const never = new Promise((_, reject) => (late = setTimeout(() => reject(new Error(`never: ${what}`)), most)));
  return Promise.race([waited, never]).finally(() => clearTimeout(late));
}

/** What ends each browser that is open, so that a proof cut short leaves none. */
const open = new Set();

/**
 * Runs a proof: `run(keep)` to its end, to what it throws, to `deadline` ms or
 * to a signal, whichever comes first. Then everything it gave to `keep` is
 * closed, last first, and every browser ended, and the process exits saying
 * how it went. Nothing a proof started outlasts it.
 */
export async function proof(run, deadline = 180_000) {
  const kept = [];
  let ending;
  const end = (status) =>
    (ending ??= (async () => {
      for (const held of kept.reverse()) {
        await within(held.close(), "its end", 10_000).catch((why) => {
          if (why instanceof CallArgumentsError) {
            console.error(why);
            status ||= 1;
          }
        });
      }
      await Promise.all([...open].map((ends) => ends().catch(() => {})));
      process.exit(status);
    })());
  for (const signal of ["SIGINT", "SIGTERM", "SIGHUP"]) process.once(signal, () => void end(130));
  const late = setTimeout(() => {
    console.error(`\nFAILED: not done after ${deadline} ms`);
    void end(1);
  }, deadline);
  const failed = await run((held) => (kept.push(held), held)).then(
    () => false,
    (why) => (console.error(why), true),
  );
  clearTimeout(late);
  await end(failed ? 1 : 0);
}

/** A display of its own for a browser's windows, where this machine has Xvfb: its name, and what ends it. Nothing where it has none, and the windows open on the display there is. */
async function display() {
  const server = spawn("Xvfb", ["-displayfd", "3", "-screen", "0", "1600x1200x24", "-nolisten", "tcp"], { stdio: ["ignore", "ignore", "ignore", "pipe"] });
  const number = await new Promise((resolve) => {
    server.once("error", () => resolve(undefined));
    server.once("exit", () => resolve(undefined));
    server.stdio[3].once("data", (said) => resolve(String(said).trim()));
  });
  return number === undefined ? undefined : { name: `:${number}`, end: () => void server.kill() };
}

/**
 * Opens a browser with one page, started with `flags` beside its own. One
 * that does not open leaves nothing behind, and is told of by whether it still
 * ran and by what it wrote last, which no page had a part in yet. With
 * `windows` its windows are real ones, of which one has the focus at a time: a
 * headless browser's never take it from each other.
 */
export async function browser({ flags = [], windows = false } = {}) {
  const profile = await mkdtemp(join(tmpdir(), "prism-proof-"));
  const shown = windows ? await display() : undefined;
  const chrome = spawn(CHROME, [...(windows ? [] : ["--headless=new"]), "--remote-debugging-port=0", `--user-data-dir=${profile}`, "--no-first-run", "--disable-gpu", "--window-size=1280,900", ...flags, "about:blank"], {
    stdio: ["ignore", "ignore", "pipe"],
    env: { ...process.env, ...(shown ? { DISPLAY: shown.name } : {}) },
  });
  let wrote = "";
  chrome.stderr.setEncoding("utf8").on("data", (piece) => (wrote = (wrote + piece).slice(-WRITTEN)));
  const exited = new Promise((resolve) => chrome.once("exit", (code, signal) => resolve(signal ?? `exit ${code}`)).once("error", ({ message }) => resolve(message))).finally(() => shown?.end());
  let over = false;
  let late;
  const fails = new Promise((_, reject) => {
    late = setTimeout(() => reject(new Error(`the browser runs, and did not open in ${OPEN_MS} ms`)), OPEN_MS);
    void exited.then((how) => reject(new Error(`the browser ended as it started: ${how}`)));
  }).finally(() => (over = true));
  /** Ends the browser, whether or not it ends when it is asked to, and drops its profile. */
  async function ends() {
    open.delete(ends);
    chrome.kill();
    const stays = setTimeout(() => chrome.kill("SIGKILL"), 5_000);
    await exited;
    clearTimeout(stays);
    await rm(profile, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
  }
  open.add(ends);
  try {
    return await Promise.race([opened(profile, () => over).then((address) => driven(address, anew, ends)), fails]);
  } catch (why) {
    await ends();
    throw new Error(`${why.message}; it wrote last:\n${wrote.trim() || "nothing"}`, { cause: why });
  } finally {
    clearTimeout(late);
  }
}

/** Where the DevTools of the browser whose profile is `profile` are, once they are. */
async function opened(profile, isOver) {
  const port = await until("the browser's DevTools port", async () => {
    if (isOver()) throw new Error("there is no browser any more");
    const text = await readFile(join(profile, "DevToolsActivePort"), "utf8").catch(() => "");
    return text.split("\n")[0];
  }, OPEN_MS);
  return `127.0.0.1:${port}`;
}

/** A page of its own in the browser that `send` asks. */
const anew = async (send) => (await send("Target.createTarget", { url: "about:blank" })).targetId;

/** The page at an address matching `where` that somebody else has opened, or opens yet, in the browser whose DevTools are at `address`. Closed, it is let go of and stays. */
export const theirs = (address, where) =>
  driven(address, (send) => until(`a page at ${where}`, async () => (await send("Target.getTargets")).targetInfos.find(({ type, url }) => type === "page" && where.test(url))?.targetId), async () => {});

/** The page that `finds` answers in the browser whose DevTools are at `address`, driven until it is closed, which `ends` ends. */
async function driven(address, finds, ends) {
  const { webSocketDebuggerUrl } = await (await fetch(`http://${address}/json/version`)).json();
  const socket = new WebSocket(webSocketDebuggerUrl);
  await new Promise((resolve, reject) => {
    socket.onopen = resolve;
    socket.onerror = reject;
  });

  let next = 1;
  const asked = new Map();
  /** Set once the connection is gone: nothing that was asked over it is answered, and nothing more is asked. */
  let lost;
  socket.onclose = () => {
    lost = new Error("the browser's connection is gone");
    for (const { reject } of asked.values()) reject(lost);
    asked.clear();
  };
  // Its close comes right behind.
  socket.onerror = () => {};
  /** Every script context alive, by its session: where a frame's page runs. */
  const contexts = new Map();
  const troubles = [];
  /** What the page's own sockets carried, in order: which way, and the text. */
  const carried = [];
  /** The requests that are under way, by their ids: the page's session and the address each asks. A page that is gone, or shows another, waits for none of its own any more, and the browser does not say so of each. */
  const under = new Map();
  const drops = (session) => {
    for (const [id, { by }] of under) if (by === session) under.delete(id);
  };
  /** What each origin that no server has answers with. */
  const served = new Map();
  const send = (method, params = {}, sessionId) =>
    new Promise((resolve, reject) => {
      if (lost) throw lost;
      const id = next++;
      asked.set(id, { resolve, reject, method, sessionId });
      socket.send(JSON.stringify({ id, method, params, ...(sessionId ? { sessionId } : {}) }));
    });

  /** What each page was asked as it was attached to, by its session. It is asked once: it tells of a context it has once, and never again. */
  const heard = new Map();
  function attached(sessionId) {
    if (!heard.has(sessionId)) {
      contexts.set(sessionId, new Map());
      const asks = [
        send("Runtime.enable", {}, sessionId),
        send("Log.enable", {}, sessionId),
        send("Network.enable", {}, sessionId),
        send("Target.setAutoAttach", { autoAttach: true, waitForDebuggerOnStart: false, flatten: true }, sessionId),
      ];
      heard.set(sessionId, Promise.all(asks).catch(() => {}));
    }
    return heard.get(sessionId);
  }

  socket.onmessage = ({ data }) => {
    const message = JSON.parse(data);
    if (message.id) {
      const { resolve, reject, method } = asked.get(message.id) ?? {};
      if (!asked.delete(message.id)) return;
      return message.error ? reject(new Error(`${method}: ${message.error.message}`)) : resolve(message.result);
    }
    const { method, params, sessionId } = message;
    const held = contexts.get(sessionId);
    if (method === "Target.attachedToTarget") void attached(params.sessionId);
    else if (method === "Target.detachedFromTarget") {
      contexts.delete(params.sessionId);
      heard.delete(params.sessionId);
      drops(params.sessionId);
      // A page that is gone answers nothing it was asked.
      for (const [id, { reject, sessionId }] of asked) if (sessionId === params.sessionId) asked.delete(id), reject(new Error("the page is gone"));
    }
    else if (method === "Runtime.executionContextCreated" && params.context.auxData?.isDefault) held?.set(params.context.id, params.context);
    else if (method === "Runtime.executionContextDestroyed") held?.delete(params.executionContextId);
    else if (method === "Runtime.executionContextsCleared") held?.clear(), drops(sessionId);
    else if (method === "Runtime.exceptionThrown") troubles.push(params.exceptionDetails.exception?.description ?? params.exceptionDetails.text);
    else if (method === "Fetch.requestPaused") {
      const body = Buffer.from(served.get(new URL(params.request.url).origin) ?? "").toString("base64");
      const responseHeaders = [{ name: "content-type", value: "text/html; charset=utf-8" }];
      send("Fetch.fulfillRequest", { requestId: params.requestId, responseCode: 200, responseHeaders, body }, sessionId).catch(() => {});
    }
    else if (method === "Network.requestWillBeSent") under.set(params.requestId, { by: sessionId, url: params.request.url });
    else if (method === "Network.loadingFinished" || method === "Network.loadingFailed") under.delete(params.requestId);
    else if (method === "Network.webSocketFrameSent") carried.push({ sent: true, text: params.response.payloadData });
    else if (method === "Network.webSocketFrameReceived") carried.push({ sent: false, text: params.response.payloadData });
    else if (method === "Log.entryAdded" && params.entry.level === "error") troubles.push(`${params.entry.text} ${params.entry.url ?? ""}`);
  };

  const targetId = await finds(send);
  const { sessionId: page } = await send("Target.attachToTarget", { targetId, flatten: true });
  await attached(page);
  await send("Page.enable", {}, page);

  /** Calls `fn` with `args` in a page's own script context. Its source is sent as it is written, and its arguments as values. */
  async function run(sessionId, executionContextId, fn, args = []) {
    const called = send(
      "Runtime.callFunctionOn",
      { functionDeclaration: fn.toString(), executionContextId, arguments: args.map((value) => ({ value })), awaitPromise: true, returnByValue: true },
      sessionId,
    );
    // What is called in a page may wait for what never comes there.
    const { result, exceptionDetails } = await within(called, "the answer of what was called in a page");
    if (exceptionDetails) throw new Error(exceptionDetails.exception?.description ?? exceptionDetails.text);
    return result.value;
  }

  /** The frame whose page's address matches `where`, or nothing yet. */
  async function frame(where) {
    for (const [sessionId, held] of contexts) {
      for (const contextId of held.keys()) {
        const href = await run(sessionId, contextId, () => location.href).catch(() => undefined);
        if (href && where.test(href)) return { sessionId, contextId };
      }
    }
    return undefined;
  }

  return {
    /** Where the browser's DevTools are, for another of its pages. */
    address,
    troubles,
    carried,
    /** How many requests to `path` are under way. */
    asking: (path) => [...under.values()].filter(({ url }) => new URL(url).pathname === path).length,
    /** Asks the browser itself something of the page. */
    devtools: (method, params) => send(method, params, page),
    /** Answers every request of the page's to `origin`, an https one that no server has, with the page `html`. */
    serve(origin, html) {
      served.set(origin, html);
      return send("Fetch.enable", { patterns: [...served.keys()].map((at) => ({ urlPattern: `${at}/*` })) }, page);
    },
    goto(url) {
      // What the page that is left still asked for is answered to nobody, and not always said to be over.
      under.clear();
      return send("Page.navigate", { url }, page);
    },
    /** Makes the page's window `width` by `height`. */
    resize: (width, height) => send("Emulation.setDeviceMetricsOverride", { width, height, deviceScaleFactor: 1, mobile: false }, page),
    /** Calls `fn(...args)` in the page at an address matching `where`, once there is one. */
    async call(where, fn, ...args) {
      const { sessionId, contextId } = await until(`a page at ${where}`, () => frame(where));
      return run(sessionId, contextId, fn, args);
    },
    /** Waits until `fn(...args)` is truthy in the page at an address matching `where`. */
    waitFor(where, what, fn, ...args) {
      return until(`${what} at ${where}`, async () => {
        const found = await frame(where);
        return found ? run(found.sessionId, found.contextId, fn, args).catch(() => false) : false;
      });
    },
    /** One press of the mouse at a place of the page's window. */
    async press(x, y) {
      for (const type of ["mousePressed", "mouseReleased"]) await send("Input.dispatchMouseEvent", { type, x, y, button: "left", clickCount: 1 }, page);
    },
    /** Types `text` as its person would, a letter at a time, to whatever has the keyboard. */
    async type(text) {
      for (const letter of text) {
        // A new line is Enter. A letter and a digit have their own code as their key's: that of any other sign is another key's, as a point's is Delete's.
        const code = /[a-z0-9]/i.test(letter) ? letter.toUpperCase().charCodeAt(0) : 0;
        const key = letter === "\n" ? { key: "Enter", code: "Enter", windowsVirtualKeyCode: 13 } : { key: letter, windowsVirtualKeyCode: code };
        await send("Input.dispatchKeyEvent", { type: "keyDown", ...key, text: letter === "\n" ? "\r" : letter }, page);
        await send("Input.dispatchKeyEvent", { type: "keyUp", ...key }, page);
        await sleep(40);
      }
    },
    /** The page as it is drawn now, as PNG bytes. */
    async screenshot() {
      const { data } = await send("Page.captureScreenshot", { format: "png" }, page);
      return Buffer.from(data, "base64");
    },
    async close() {
      socket.close();
      await ends();
    },
  };
}

/** In a page: clicks the first `selector` whose text is `text`, and says whether it found one. */
export function click(selector, text) {
  const found = [...document.querySelectorAll(selector)].find((made) => made.textContent.trim() === text);
  found?.click();
  return Boolean(found);
}

/** In a page: whether an element matching `selector` has exactly the text `text`. */
export function says(selector, text) {
  return document.querySelector(selector)?.textContent === text;
}
