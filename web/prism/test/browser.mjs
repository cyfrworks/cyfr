// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A real browser for Prism's proof and its measurements: this machine's
// Chrome, headless, driven over the DevTools protocol with nothing but
// Node. Windows that take the focus from each other are real ones: those a
// proof asks for by `windows`, on a display of their own where there is
// Xvfb. A page's frames are sandboxed and may live in processes of their
// own, so every frame is reached by the page it shows, never by its place.

import { spawn } from "node:child_process";
import { randomBytes } from "node:crypto";
import { readFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { CallArgumentsError } from "./call-arguments.ts";
import { beginsAtNoon, clock } from "./noon.mjs";
import { UntoldError, untold } from "./untold.mjs";

const CHROME = process.env.CHROME ?? "google-chrome";
/** What starts each browser, and ends it once whoever asked for it lets go of it or is gone. */
const KEEPER = fileURLToPath(new URL("./keeper.mjs", import.meta.url));
/** How long what has to come is waited for before it is said that it never did. It ends what hangs, and measures nobody: the slowest machine is far from it. */
const WAIT_MS = 60_000;
/** The same for a whole proof. */
const PROOF_MS = 600_000;
/** The most a browser takes to open, whatever of that it takes it for: the first on a cold machine reads all of its program from the disk. */
export const OPEN_MS = 60_000;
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

/**
 * Runs a proof: `run(keep)` to its end, to what it throws, to `PROOF_MS` or to
 * a signal, whichever comes first. Then everything it gave to `keep` is
 * closed, last first, and the process exits saying how it went. A browser that
 * is still open then is gone with the process. It is noon as it begins.
 */
export async function proof(run) {
  beginsAtNoon();
  const kept = [];
  let ending;
  const end = (status) =>
    (ending ??= (async () => {
      for (const held of kept.reverse()) {
        await within(held.close(), "its end", 10_000).catch((why) => {
          if (why instanceof CallArgumentsError || why instanceof UntoldError) {
            console.error(why);
            status ||= 1;
          }
        });
      }
      process.exit(status);
    })());
  for (const signal of ["SIGINT", "SIGTERM", "SIGHUP"]) process.once(signal, () => void end(130));
  const late = setTimeout(() => {
    console.error(`\nFAILED: not done after ${PROOF_MS} ms`);
    void end(1);
  }, PROOF_MS);
  const failed = await run((held) => (kept.push(held), held)).then(
    () => false,
    (why) => (console.error(why), true),
  );
  clearTimeout(late);
  await end(failed ? 1 : 0);
}

/**
 * Opens a browser with one page, started with `flags` beside its own. One
 * that does not open leaves nothing behind, and is told of by whether it still
 * ran and by what it wrote last, which no page had a part in yet. With
 * `windows` its windows are real ones, of which one has the focus at a time: a
 * headless browser's never take it from each other. All that it writes is in
 * its `folder`, which is gone with it: a proof's own files may be there too.
 */
export async function browser({ flags = [], windows = false } = {}) {
  // Its name is short: Chrome has a socket two folders further in, whose whole path is held to some hundred letters.
  const folder = join(tmpdir(), `prism-${randomBytes(4).toString("base64url")}`);
  const profile = join(folder, "profile");
  const args = [...(windows ? [] : ["--headless=new"]), "--remote-debugging-port=0", `--user-data-dir=${profile}`, "--no-first-run", "--disable-gpu", "--window-size=1280,900", ...flags, "about:blank"];
  const keeper = spawn(process.execPath, [KEEPER, folder, windows ? "windows" : "headless", CHROME, ...args], { stdio: ["pipe", "ignore", "pipe"], detached: true });
  let wrote = "";
  keeper.stderr.setEncoding("utf8").on("data", (piece) => (wrote = (wrote + piece).slice(-WRITTEN)));
  const exited = new Promise((resolve) => keeper.once("close", resolve));
  let over = false;
  let late;
  const fails = new Promise((_, reject) => {
    late = setTimeout(() => reject(new Error(`the browser runs, and didn’t open in ${OPEN_MS} ms`)), OPEN_MS);
    void exited.then(() => reject(new Error("the browser ended as it started")));
  }).finally(() => (over = true));
  /** Lets go of the browser, and resolves once it and its folder are gone. */
  async function ends() {
    keeper.stdin.destroy();
    await exited;
  }
  try {
    const page = await Promise.race([opened(profile, () => over).then((address) => driven(address, true, anew, ends)), fails]);
    return Object.assign(page, { folder });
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

/** The page at an address matching `where` that somebody else has opened, or opens yet, in the browser whose DevTools are at `address`. Closed, it is let go of and stays. It may be none of Prism's, as the account's pages are, so nobody looks for what it leaves untold. */
export const theirs = (address, where) =>
  driven(address, false, (send) => until(`a page at ${where}`, async () => (await send("Target.getTargets")).targetInfos.find(({ type, url }) => type === "page" && where.test(url))?.targetId), async () => {});

/** The page that `finds` answers in the browser whose DevTools are at `address`, driven until it is closed, which `ends` ends. What one of Prism's own (`isOurs`) leaves untold is looked for. */
async function driven(address, isOurs, finds, ends) {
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
  /** Each address that the page itself had its browser go to, in order, one that no page is at too. */
  const went = [];
  /** What each origin that no server has answers with. */
  const served = new Map();
  /** Asks the browser. What it never answers is told of by its name. */
  const send = (method, params = {}, sessionId) =>
    within(new Promise((resolve, reject) => {
      if (lost) throw lost;
      const id = next++;
      asked.set(id, { resolve, reject, method, sessionId });
      socket.send(JSON.stringify({ id, method, params, ...(sessionId ? { sessionId } : {}) }));
    }), `the browser's answer to ${method}`);
  /**
   * A key or a press that was on its way to a page that is gone went with it, and Chrome answers it never. One that the page that stays has is
   * answered before that page answers what it is asked after it: whatever is not by then is let go.
   */
  const letsGo = async () => {
    const going = [...asked].filter(([, { method }]) => method.startsWith("Input."));
    if (going.length === 0) return;
    await send("Runtime.evaluate", { expression: "0" }, page).catch(() => {});
    for (const [id, { resolve }] of going) if (asked.delete(id)) resolve();
  };

  /** What each page was asked as it was attached to, by its session. It is asked once: it tells of a context it has once, and never again. A frame's page waits for that before any script of its own runs. */
  const heard = new Map();
  function attached(sessionId) {
    if (!heard.has(sessionId)) {
      contexts.set(sessionId, new Map());
      const asks = [
        send("Runtime.enable", {}, sessionId),
        send("Log.enable", {}, sessionId),
        send("Network.enable", {}, sessionId),
        send("Target.setAutoAttach", { autoAttach: true, waitForDebuggerOnStart: true, flatten: true }, sessionId),
        ...(clock ? [send("Page.enable", {}, sessionId), send("Page.addScriptToEvaluateOnNewDocument", { source: clock }, sessionId)] : []),
        send("Runtime.runIfWaitingForDebugger", {}, sessionId),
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
      void letsGo();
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
    else if (method === "Page.frameRequestedNavigation") went.push(params.url);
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

  /** What was on a page as a proof called into it and is not told to a screen reader on Linux: the words, by where they stand. */
  const unsaid = new Map();
  /** Looks at the page that was just called into. One that is gone by then had nothing more to show. */
  async function looks(sessionId, contextId) {
    for (const [where, words] of await run(sessionId, contextId, untold).catch(() => [])) unsaid.set(where, words);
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
    went,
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
      const result = await run(sessionId, contextId, fn, args);
      if (isOurs) await looks(sessionId, contextId);
      return result;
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
    /** A turn of the wheel by `by` pixels, down or up, over a place of the page's window. */
    async turns(x, y, by) {
      await send("Input.dispatchMouseEvent", { type: "mouseWheel", x, y, deltaX: 0, deltaY: by }, page);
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
    /** Presses the key `name`, as the browser calls it, with Control or Shift held where that is said before it. */
    async key(name) {
      const [, held, key] = /^(Control\+|Shift\+)?(.+)$/.exec(name);
      const code = { Enter: 13, Escape: 27, Tab: 9, Backspace: 8, ArrowUp: 38, ArrowDown: 40, ArrowLeft: 37, ArrowRight: 39 }[key] ?? key.toUpperCase().charCodeAt(0);
      const pressed = { key, code: key.length === 1 ? `Key${key.toUpperCase()}` : key, windowsVirtualKeyCode: code, modifiers: { "Control+": 2, "Shift+": 8 }[held] ?? 0 };
      // Enter is a letter too: by that it presses a button.
      await send("Input.dispatchKeyEvent", { ...(key === "Enter" ? { type: "keyDown", text: "\r" } : { type: "rawKeyDown" }), ...pressed }, page);
      await send("Input.dispatchKeyEvent", { type: "keyUp", ...pressed }, page);
      await sleep(40);
    },
    /** The page as it is drawn now, as PNG bytes. */
    async screenshot() {
      const { data } = await send("Page.captureScreenshot", { format: "png" }, page);
      return Buffer.from(data, "base64");
    },
    /** Closes it. Words that a screen reader on Linux is not told fail the proof that showed them, and are said once. */
    async close() {
      socket.close();
      await ends();
      const said = [...unsaid].map(([where, words]) => `  ${where}: ${words}`);
      unsaid.clear();
      if (said.length > 0) throw new UntoldError(`a screen reader on Linux isn’t told these (test/untold.mjs):\n${said.join("\n")}`);
    },
  };
}

/**
 * In a page: clicks the first `selector` whose text is `text`, as soon as there is one. What a page shows comes after what led
 * there, a thread's messages after its heading, and a click on nothing would be missed only by what never comes of it. Where
 * none comes, that is what fails, by its name.
 */
export function click(selector, text) {
  const clicks = () => {
    const found = [...document.querySelectorAll(selector)].find((made) => made.textContent.trim() === text);
    found?.click();
    return Boolean(found);
  };
  if (clicks()) return true;
  const since = performance.now();
  return new Promise((clicked, fails) => {
    const again = () => {
      if (clicks()) clicked(true);
      else if (performance.now() - since > 50_000) fails(new Error(`never: "${text}" to click, at ${selector}`));
      else setTimeout(again, 20);
    };
    again();
  });
}

/** In a page: whether an element matching `selector` has exactly the text `text`. */
export function says(selector, text) {
  return document.querySelector(selector)?.textContent === text;
}
