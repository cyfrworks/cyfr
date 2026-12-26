// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The kernel document's parts, put together: the session's socket, the
// System Layer and the kernel's forms, and the application and each open
// tincture in sandboxed frames that reach the home only by asking it.

import { Bridge, mount } from "./app.ts";
import { fromBase64Url } from "./bytes.ts";
import { SystemLayer } from "./cards.ts";
import { Confirmations, type Handoff, type Store, elsewhere } from "./confirm.ts";
import { el } from "./dom.ts";
import { Forms } from "./forms.ts";
import { Frames } from "./frames.ts";
import { type Clock, type Dial, type Ready, Sync } from "./sync.ts";
import { type ToApp, isObject } from "./wire/port.ts";

/** What the kernel document has of its browser. */
export interface Browser {
  dial: Dial;
  clock: Clock;
  store: Store;
  /** The address of the account's pages, or "" when the home names none. */
  pages: string;
  leave(url: string): void;
  /** What was put in this page's fragment, by the account's pages or a device's shell, read once and cleared. */
  fragment(): string;
  /** Posts `body`, of the media type `type`, to one of the home's own doors, which set the session's cookie. Nothing when it was not reached. */
  post(path: string, type: string, body: string): Promise<{ ok: boolean; json(): Promise<unknown> } | undefined>;
  /** Whether this page is where a device's shell sends its browser to be unlocked (`/auth/device/complete`). */
  unlocking: boolean;
  /** The session is this page's: its address becomes the home's own, `/`. */
  arrived(): void;
  now(): number;
}

/** Fills the document's body, opens the socket, and resolves to the System Layer. */
export async function boot(browser: Browser): Promise<SystemLayer> {
  const status = el("p", { role: "status" });
  const signIn = el("button", { type: "button", hidden: "" }, "Sign in");
  const stage = el("main");

  let shown: { hash: string; bridge: Bridge; tell(message: ToApp): void; unmount(): void } | undefined;
  let wanted: string | undefined;
  let cards: number | undefined;
  let activation: string | undefined;
  /** Which session this is, from 1. What a session began is not finished in the next, nor after it. */
  let session = 0;
  let live = false;
  let signed = "";

  const sync = new Sync(
    browser.dial,
    {
      ready,
      revoke() {
        // The session is over first: nothing it began may load a frame or open a form from here on.
        live = false;
        session++;
        wanted = undefined;
        unload();
        forms.clear();
        confirmations.clear();
        layer.clear();
        status.textContent = browser.pages ? "Sign in to open your CYFR." : "This CYFR names no accounts to sign in with.";
        signIn.hidden = browser.pages === "";
        signIn.focus();
      },
      connected(is) {
        status.textContent = is ? "" : "Reconnecting…";
        if (!is) frames.lost();
      },
      frame: (frameId, msg) => frames.deliver(frameId, msg),
    },
    browser.clock,
  );
  const confirmations = new Confirmations(sync, browser.store, browser.pages, browser.leave);
  const forms = new Forms(confirmations, browser.store);
  const frames = new Frames(stage, {
    send: (frameId, msg) => sync.frame(frameId, msg),
    tell: (message) => shown?.tell(message),
  });
  const layer = new SystemLayer({
    settle: (card, verdict) => confirmations.settle(card, verdict),
    sign(card) {
      // A card an app's request raised is signed wherever it is seen: its call is the home's to make.
      const framed = card.app !== undefined;
      if (!framed && !confirmations.holds(card.card)) return elsewhere().message;
      confirmations.leave({ kind: "confirm", card: card.card, revision: card.revision, framed }, card.signing ?? "");
      return undefined;
    },
    state(open, waiting) {
      shown?.tell({ t: "sys_state", open, waiting });
      if (!open) load();
    },
    now: browser.now,
  });

  function ready(told: Ready): void {
    live = true;
    signIn.hidden = true;
    browser.arrived();
    // Another activation is another run of the home: the frames of the last one have no row in it.
    if (activation !== undefined && activation !== told.activation) frames.closeAll(true);
    activation = told.activation;
    watch();
    if (/^[A-Za-z0-9_-]{1,64}$/.test(told.app)) wanted = told.app;
    load();
    if (handoff?.kind === "confirm") {
      const { card, revision, framed } = handoff;
      const began = session;
      handoff = undefined;
      void confirmations.signed(card, revision, signed, framed).then(({ asked, outcome }) => {
        if (began !== session) return;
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
    if (!live || !wanted || wanted === shown?.hash || layer.open) return;
    unload();
    const bridge = new Bridge(sync, confirmations, frames, forms, (message) => shown?.tell(message), () => layer.open);
    shown = { hash: wanted, bridge, ...mount(stage, wanted, (data) => bridge.heard(data)) };
  }

  function unload(): void {
    frames.closeAll();
    shown?.bridge.end();
    shown?.unmount();
    shown = undefined;
  }

  /** Asks the home's sign-in door: for what to sign, or with what was signed. */
  const door = async (body: object): Promise<unknown> => {
    const answer = await browser.post("/auth/sign-in", "application/json", JSON.stringify(body));
    return answer?.ok ? answer.json().catch(() => undefined) : undefined;
  };
  signIn.addEventListener("click", async () => {
    const challenge = await door({});
    if (isObject(challenge) && typeof challenge.request === "string") confirmations.leave({ kind: "sign_in" }, challenge.request);
    else status.textContent = "Your CYFR could not be reached.";
  });

  document.body.append(el("header", {}, el("strong", {}, "CYFR"), status, signIn), stage, forms.dialog, layer.dialog);
  // Back from the account's pages: what they signed is in the fragment, and
  // only this page reads it, and only when it left for them.
  let handoff: Handoff | undefined = confirmations.returned();
  if (browser.unlocking) {
    // A device's shell sent its browser here with a ticket: 32 bytes, used once and never kept. Whatever this tab
    // had left for is dropped, so the ticket goes to no other door, and one that is refused opens no older session.
    // Nor is what it kept of whoever was here before kept for whoever the ticket lets in.
    handoff = undefined;
    forms.clear();
    confirmations.clear();
    const ticket = browser.fragment();
    const form = `${new URLSearchParams({ ticket })}`;
    const unlocked = fromBase64Url(ticket)?.length === 32 && ticket.length === 43 && (await browser.post("/auth/device/complete", "application/x-www-form-urlencoded", form))?.ok;
    if (!unlocked) {
      status.textContent = "Not unlocked";
      signIn.hidden = browser.pages === "";
      return layer;
    }
  }
  signed = handoff ? browser.fragment() : "";
  if (signed === "") handoff = undefined;
  if (handoff?.kind === "sign_in") await door({ signed });
  sync.start();
  return layer;
}
