// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The application's frame and its one port. The application asks and the
// kernel decides what is carried: an operation or a stream the catalog
// keeps to the kernel is refused here, before the home hears of it.

import { mayCall, mayRead } from "./allow.ts";
import type { Confirmations } from "./confirm.ts";
import { el } from "./dom.ts";
import type { Filled, Forms } from "./forms.ts";
import type { Frames } from "./frames.ts";
import { type Outcome, type Sync, refused } from "./sync.ts";
import { type FrameBinding, type ToApp, type ToKernel, count, isObject, readToKernel } from "./wire/port.ts";

const kept = () => refused("forbidden", "kernel_only", "Only your CYFR's own screen may do that.");

/** What the application asked, decided: carried to the home, or refused here. */
export class Bridge {
  /** The application's numbers for its streams, and the socket's. */
  readonly #streams = new Map<number, number>();
  readonly #sync: Sync;
  readonly #calls: Confirmations;
  readonly #frames: Frames;
  readonly #forms: Forms;
  readonly #tell: (message: ToApp) => void;
  readonly #asked: () => boolean;
  #ended = false;

  /**
   * `calls` makes the application's calls as it makes the kernel's own: one the home answers once is sent once, and one
   * answered with a card is kept until the card is settled. `asked` says whether a card waits for its person: no form is opened over one.
   */
  constructor(sync: Sync, calls: Confirmations, frames: Frames, forms: Forms, tell: (message: ToApp) => void, asked: () => boolean) {
    [this.#sync, this.#calls, this.#frames, this.#forms, this.#asked] = [sync, calls, frames, forms, asked];
    // What an application asked is answered to it alone, and never to the one loaded after it.
    this.#tell = (message) => void (this.#ended || tell(message));
  }

  /** One message of the application's. One that is none is dropped, and where it names a call or a stream, that is refused or ended. */
  heard(data: unknown): void {
    const message = readToKernel(data);
    if (!message) {
      // `unsub` and `credit` number a stream and wait for no answer.
      if (!isObject(data) || !count(data.id) || data.t === "unsub" || data.t === "credit") return;
      if (data.t === "sub") return this.#tell({ t: "end", id: data.id, reason: "refused" });
      return this.#answer(data.id, { refusal: refused("invalid_argument", "malformed", "That is no message of an application's.") });
    }
    switch (message.t) {
      case "op":
        return this.#answer(message.id, mayCall(message.op) ? this.#calls.call(message.op, { ...message.args }, message.idem) : { refusal: kept() });
      case "sub":
        return this.#sub(message);
      case "unsub": {
        const held = this.#streams.get(message.id);
        this.#streams.delete(message.id);
        if (held !== undefined) this.#sync.unsub(held);
        return;
      }
      case "credit": {
        const held = this.#streams.get(message.id);
        if (held !== undefined) this.#sync.credit(held, message.n);
        return;
      }
      case "open_frame":
        return this.#answer(message.id, this.#open(message.entry, message.binding));
      case "close_frame":
        return this.#frames.close(message.frame_id);
      case "place_frame":
        return this.#frames.place(message.frame_id, message.rect, message.visible, message.posture, message.covered);
      case "host": {
        // A form over a card would hide it, and once it closed, a click meant for the form would be the card's.
        if (this.#asked()) return this.#answer(message.id, { refusal: refused("conflict", "card_open", "Answer what your CYFR asks you first.") });
        const forms = this.#forms;
        const opened = message.act === "secret_form" ? forms.secret() : message.act === "pair_form" ? forms.pair() : forms.share();
        return this.#answer(message.id, this.#form(opened));
      }
    }
  }

  /** The application is gone: its streams end with it. */
  end(): void {
    this.#ended = true;
    for (const held of this.#streams.values()) this.#sync.unsub(held);
    this.#streams.clear();
  }

  #answer(id: number, outcome: Outcome | Promise<Outcome>): void {
    void Promise.resolve(outcome).then((settled) => this.#tell({ t: "ret", id, ...settled }));
  }

  #sub({ id, stream, args, credit, cursor }: ToKernel & { t: "sub" }): void {
    if (!mayRead(stream) || this.#streams.has(id)) return this.#tell({ t: "end", id, reason: "refused" });
    const held = this.#sync.sub(
      stream,
      args,
      {
        ev: (seq, data) => this.#tell({ t: "ev", id, seq: String(seq), data }),
        end: (reason) => {
          this.#streams.delete(id);
          this.#tell({ t: "end", id, reason });
        },
      },
      credit,
      cursor,
    );
    if (held === undefined) return this.#tell({ t: "end", id, reason: "refused" });
    this.#streams.set(id, held);
  }

  /** Opens a tincture: the home makes its frame's row, and the kernel its frame. */
  async #open(entry: string, binding: FrameBinding): Promise<Outcome> {
    // `frame.open` opens a tincture on its own data, and nothing bound to a thread.
    if (binding !== "tincture") return { refusal: refused("unavailable", "binding_not_offered", "That cannot be opened here yet.") };
    const outcome = await this.#sync.call("frame.open", { entry }, crypto.randomUUID());
    if ("refusal" in outcome) return outcome;
    const opened = isObject(outcome.ok) && isObject(outcome.ok.opened) ? outcome.ok.opened : {};
    const { frame, path, title } = opened;
    // The application that asked is gone: the frame the home made for it is ended there, and never shown here.
    if (this.#ended) return { ok: this.#sync.frame(String(frame), { t: "close" }) };
    if (typeof frame !== "string" || typeof path !== "string" || !this.#frames.open(frame, path, opened)) {
      return { refusal: refused("corrupt", "unreadable_answer", "The answer could not be read.") };
    }
    return { ok: { frame_id: frame, entry: opened.entry, title } };
  }

  /** A form's end, and never what was typed in it. */
  async #form(filled: Promise<Filled>): Promise<Outcome> {
    return { ok: await filled };
  }
}

/** The application's frame: sandboxed, with no permission and one port. */
export function mount(stage: HTMLElement, app: string, heard: (data: unknown) => void): { tell(message: ToApp): void; unmount(): void } {
  const frame = el("iframe", { sandbox: "allow-scripts", allow: "", referrerpolicy: "no-referrer", class: "app", title: "CYFR", src: `/_app/${app}/index.html` });
  const { port1: port, port2: theirs } = new MessageChannel();
  port.onmessage = (event) => heard(event.data);
  // An opaque origin has no name to post to. The port goes to the first page the frame loads.
  frame.addEventListener("load", () => frame.contentWindow?.postMessage({ cyfr: "port" }, "*", [theirs]), { once: true });
  stage.prepend(frame);
  return {
    tell: (message) => port.postMessage(message),
    // Its port first, then its page.
    unmount() {
      port.close();
      frame.remove();
    },
  };
}
