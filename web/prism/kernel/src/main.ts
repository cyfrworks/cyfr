// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The kernel document: the one page at a home's own address. It holds the
// session's socket, the System Layer and the kernel's forms, and hosts the
// application and each open tincture in sandboxed frames that reach the
// home only by asking it.

import { Bridge, mount } from "./app.ts";
import { SystemLayer } from "./cards.ts";
import { Confirmations, type Handoff } from "./confirm.ts";
import { el } from "./dom.ts";
import { Forms } from "./forms.ts";
import { Frames } from "./frames.ts";
import style from "./kernel.css";
import { type Ready, Sync } from "./sync.ts";
import type { ToApp } from "./wire/port.ts";

const sheet = new CSSStyleSheet();
sheet.replaceSync(style);
document.adoptedStyleSheets = [sheet];

// Where this home's accounts live: the page says it before any script runs.
const directory = document.documentElement.getAttribute("data-account-directory") ?? "";
const pages = URL.canParse(directory) ? new URL(directory).origin : "";

const status = el("p", { role: "status" });
const signIn = el("button", { type: "button", hidden: "" }, "Sign in");
const stage = el("main");

let shown: { hash: string; bridge: Bridge; frame: HTMLIFrameElement; tell(message: ToApp): void } | undefined;
let wanted: string | undefined;
let cards: number | undefined;
let handoff: Handoff | undefined;
let signed = "";

const sync = new Sync(
  (heard) => {
    const socket = new WebSocket(`${location.protocol === "https:" ? "wss" : "ws"}://${location.host}/sync`);
    socket.onopen = heard.open;
    socket.onmessage = (event) => heard.message(event.data);
    socket.onclose = heard.close;
    return socket;
  },
  {
    ready,
    revoke() {
      unload();
      layer.clear();
      status.textContent = pages ? "Sign in to open your CYFR." : "This CYFR names no accounts to sign in with.";
      signIn.hidden = pages === "";
      signIn.focus();
    },
    connected(is) {
      status.textContent = is ? "" : "Reconnecting…";
    },
    frame: (frameId, msg) => frames.deliver(frameId, msg),
  },
  { after: (ms, run) => setTimeout(run, ms), cancel: (timer) => clearTimeout(timer as number) },
);
const confirmations = new Confirmations(sync, sessionStorage, pages, (url) => location.assign(url));
const forms = new Forms(confirmations, sessionStorage);
const frames = new Frames(stage, {
  send: (frameId, msg) => sync.frame(frameId, msg),
  tell: (message) => shown?.tell(message),
});
const layer = new SystemLayer({
  settle: (card, verdict) => confirmations.settle(card, verdict),
  sign: (card) => confirmations.leave({ kind: "confirm", card: card.card, revision: card.revision }, card.signing ?? ""),
  state(open, waiting) {
    shown?.tell({ t: "sys_state", open, waiting });
    if (!open) load();
  },
  now: () => performance.now(),
});

function ready({ app }: Ready): void {
  signIn.hidden = true;
  watch();
  if (/^[A-Za-z0-9_-]{1,64}$/.test(app)) wanted = app;
  load();
  if (handoff?.kind === "confirm") {
    const { card, revision } = handoff;
    handoff = undefined;
    void confirmations.signed(card, revision, signed).then(({ asked, outcome }) => {
      forms.done(asked, outcome);
      layer.raise();
    });
  }
}

/** Reads the cards that wait, on the lane that needs no credit. */
function watch(): void {
  cards ??= sync.sub("system.cards", {}, {
    ev: (_seq, card) => layer.take(card),
    end(reason) {
      cards = undefined;
      layer.clear();
      // Past what the home replays: read what waits now, from the start.
      if (reason === "gap") watch();
    },
  });
}

/** Loads the application the home names, unless a card is open over the one shown. */
function load(): void {
  if (!wanted || wanted === shown?.hash || layer.open) return;
  unload();
  const bridge = new Bridge(sync, frames, forms, (message) => shown?.tell(message));
  shown = { hash: wanted, bridge, ...mount(stage, wanted, (data) => bridge.heard(data)) };
}

function unload(): void {
  frames.closeAll();
  shown?.bridge.end();
  shown?.frame.remove();
  shown = undefined;
}

/** Asks the home's sign-in door: for what to sign, or with what was signed. */
async function door(body: object): Promise<Record<string, unknown> | undefined> {
  try {
    const answer = await fetch("/auth/sign-in", {
      method: "POST",
      credentials: "same-origin",
      headers: { "content-type": "application/json" },
      body: JSON.stringify(body),
    });
    return answer.ok ? await answer.json() : undefined;
  } catch {
    return undefined;
  }
}

signIn.addEventListener("click", async () => {
  const challenge = await door({});
  if (typeof challenge?.request === "string") confirmations.leave({ kind: "sign_in" }, challenge.request);
  else status.textContent = "Your CYFR could not be reached.";
});

async function boot(): Promise<void> {
  document.body.append(el("header", {}, el("strong", {}, "CYFR"), status, signIn), stage, forms.dialog, layer.dialog);
  // Back from the account's pages: what they signed is in the fragment, and
  // only this page reads it.
  handoff = confirmations.returned();
  if (handoff && location.hash.length > 1) {
    signed = location.hash.slice(1);
    history.replaceState(null, "", location.pathname);
    if (handoff.kind === "sign_in") await door({ signed });
  } else {
    handoff = undefined;
  }
  sync.start();
}

void boot();
