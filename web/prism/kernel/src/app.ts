// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The application's frame and its one port. The application asks and the
// kernel decides what is carried: an operation or a stream the catalog
// keeps to the kernel is refused here, before the home hears of it.

import { may } from "./allow.ts";
import { fromBase64 } from "./bytes.ts";
import type { Confirmations } from "./confirm.ts";
import { el } from "./dom.ts";
import type { Forms } from "./forms.ts";
import type { Frames } from "./frames.ts";
import type { Browser } from "./shell.ts";
import { type Outcome, type Seq, type Sync, refused, unreadable } from "./sync.ts";
import { type Saved, type ToApp, type ToKernel, count, isObject, readToKernel } from "./wire/port.ts";
import type { Rejection } from "./wire/rejection.ts";

/** What a bridge stands between. */
export interface Between {
  sync: Sync;
  /** Makes the application's calls as it makes the kernel's own: one the home answers once is sent once, and one answered with a card is kept until the card is settled. */
  calls: Confirmations;
  frames: Frames;
  forms: Forms;
  /** What of the browser the kernel uses for the application, and never hands it. */
  host: Pick<Browser, "copy" | "save">;
  tell(message: ToApp): void;
}

/** What the application asked, decided: carried to the home, or refused here. */
export class Bridge {
  /** The application's numbers for its streams, and the socket's. */
  readonly #streams = new Map<number, number>();
  readonly #on: Between;
  /** Takes back what the bar asks for this application. */
  #drop: (() => void) | undefined;
  #ended = false;

  constructor(between: Between) {
    // What an application asked is answered to it alone, and never to the one loaded after it.
    this.#on = { ...between, tell: (message) => void (this.#ended || between.tell(message)) };
  }

  /** One message of the application's. One that is none is dropped, and where it names a call or a stream, that is refused or ended. */
  heard(data: unknown): void {
    const message = readToKernel(data);
    if (!message) {
      // `unsub` and `credit` number a stream and wait for no answer.
      if (!isObject(data) || !count(data.id) || data.t === "unsub" || data.t === "credit") return;
      if (data.t === "sub") return this.#on.tell({ t: "end", id: data.id, reason: "refused" });
      return this.#answer(data.id, { refusal: refused("invalid_argument", "malformed", "That is no message of an application's.") });
    }
    switch (message.t) {
      case "op":
        if (may("http", message.op)) return this.#answer(message.id, { refusal: refused("invalid_argument", "use_asset", "A picture or a model is asked for as one.") });
        if (!may("operations", message.op)) return this.#answer(message.id, { refusal: refused("forbidden", "kernel_only", "Only your CYFR's own screen may do that.") });
        return this.#answer(message.id, this.#on.calls.call(message.op, { ...message.args }, message.idem));
      case "sub":
        return this.#sub(message);
      case "unsub": {
        const held = this.#streams.get(message.id);
        this.#streams.delete(message.id);
        if (held !== undefined) this.#on.sync.unsub(held);
        return;
      }
      case "credit": {
        const held = this.#streams.get(message.id);
        if (held !== undefined) this.#on.sync.credit(held, message.n);
        return;
      }
      case "open_frame":
        return this.#answer(message.id, this.#open(message));
      case "close_frame":
        return this.#on.frames.close(message.frame_id);
      case "place_frame":
        return this.#on.frames.place(message.frame_id, message.rect, message.visible, message.posture, message.covered);
      case "host": {
        const refusal = this.#busy();
        return this.#answer(message.id, refusal ? { refusal } : this.#does(message));
      }
    }
  }

  /** The application is gone: its streams end with it. */
  end(): void {
    this.#ended = true;
    this.#drop?.();
    for (const held of this.#streams.values()) this.#on.sync.unsub(held);
    this.#streams.clear();
  }

  #answer(id: number, outcome: Outcome | Promise<Outcome>): void {
    void Promise.resolve(outcome).then((settled) => this.#on.tell({ t: "ret", id, ...settled }));
  }

  #sub({ id, stream, args, credit, cursor }: ToKernel & { t: "sub" }): void {
    const end = (reason: string) => this.#on.tell({ t: "end", id, reason });
    if (!may("streams", stream) || this.#streams.has(id)) return end("refused");
    const ev = (seq: Seq, data: unknown) => this.#on.tell({ t: "ev", id, seq: String(seq), data });
    const held = this.#on.sync.sub(stream, args, { ev, end: (reason) => (this.#streams.delete(id), end(reason)) }, credit, cursor);
    if (held === undefined) return end("refused");
    this.#streams.set(id, held);
  }

  /** Opens a tincture: the home makes its frame's row, and the kernel its frame. */
  async #open({ entry, binding, subject }: ToKernel & { t: "open_frame" }): Promise<Outcome> {
    const thread = binding === "tincture" ? {} : { thread: "thread" in binding ? binding.thread : binding.shared };
    const outcome = await this.#on.sync.call("frame.open", { entry, ...thread, ...(subject ? { subject } : {}) }, crypto.randomUUID());
    if ("refusal" in outcome) return outcome;
    const opened = isObject(outcome.ok) && isObject(outcome.ok.opened) ? outcome.ok.opened : {};
    const { frame, path, title } = opened;
    // The application that asked is gone: the frame the home made for it is ended there, and never shown here.
    if (this.#ended) return { ok: this.#on.sync.frame(String(frame), { t: "close" }) };
    if (typeof frame !== "string" || typeof path !== "string" || !this.#on.frames.open(frame, path, opened)) return { refusal: unreadable() };
    return { ok: { frame_id: frame, entry: opened.entry, title } };
  }

  /** Why nothing is asked of its person now: something else is. What came over it would hide it, and what took its place would be answered as it. */
  #busy(): Rejection | undefined {
    const { forms, frames } = this.#on;
    if (forms.asked()) return refused("conflict", "card_open", "Answer what your CYFR asks you first.");
    if (forms.dialog.open) return refused("conflict", "form_open", "Finish what is open first.");
    return frames.bar.asks ? refused("conflict", "question_open", "Answer what the bar at the top asks you first.") : undefined;
  }

  /** What of the browser the application asked for: by its person's click, or in the kernel's own form, of which it learns the end and never what was typed. */
  async #does(message: ToKernel & { t: "host" }): Promise<Outcome> {
    const forms = this.#on.forms;
    switch (message.act) {
      case "download":
        return this.#download(message.arg);
      case "open_link":
        return new Promise((resolve) => void (this.#drop = this.#on.frames.bar.link(message.arg, (yes) => resolve({ ok: { [yes ? "opened" : "cancelled"]: {} } }))));
      case "copy": {
        // How much there is stands before it: what is past the box it is shown in is not copied unseen.
        const lines = message.arg.split(/\r\n|[\n\v\f\r\u0085\u2028\u2029]/).length;
        const long = lines > 1 ? `${lines} lines` : message.arg.length > 120 ? `${message.arg.length} characters` : "";
        const box = el("q", {}, message.arg);
        const asked = this.#asks([long ? `Copy all of it, ${long}? Scroll to read it. ` : "Copy ", box], "Copy");
        // Letters may be so wide that few of them are more than the box shows.
        if (!long && box.scrollHeight > box.clientHeight) box.before("all of it? Scroll to read it. ");
        if (!(await asked)) return { ok: { cancelled: {} } };
        return this.#on.host.copy(message.arg).then(() => ({ ok: { copied: {} } }), () => ({ refusal: refused("unavailable", "not_copied", "This browser did not let that be copied.") }));
      }
      default:
        return { ok: await { secret_form: () => forms.secret(), pair_form: () => forms.pair(), share_form: () => forms.share() }[message.act]() };
    }
  }

  /** Saves a file, once its person said so in the bar. It is read of the home, whole and of one revision: its bytes are never the application's word. */
  async #download({ kind, ...of }: Saved): Promise<Outcome> {
    let name = "";
    const pieces: (string | Uint8Array<ArrayBuffer>)[] = [];
    let first: unknown;
    for (let from: unknown = 0; from !== undefined; ) {
      const outcome = await this.#on.sync.call(kind === "file" ? "file.read" : "message.attachment", from === 0 ? of : { ...of, from }, crypto.randomUUID());
      if ("refusal" in outcome || this.#ended) return outcome;
      const piece: Record<string, unknown> = isObject(outcome.ok) && isObject(outcome.ok.piece) ? outcome.ok.piece : {};
      // What is attached to a message never changes: it is of no revision, and its piece holds its bytes itself.
      const { content = piece, revision = kind === "file" ? undefined : 0, next, size } = piece;
      const { text, base64 } = isObject(content) ? content : {};
      const bytes = typeof base64 === "string" ? fromBase64(base64) : text;
      if ((kind === "attachment" && typeof piece.name !== "string") || (typeof bytes !== "string" && !(bytes instanceof Uint8Array)) || !count(size) || !count(revision) || !(next === undefined || (count(next) && next > Number(from) && next <= size))) return { refusal: unreadable() };
      // This page holds all of it until it is saved.
      if (size > 64_000_000) return { refusal: refused("invalid_argument", "too_large", "That file is over 64 MB, more than this page saves.") };
      // Its own name, with nothing in it that a screen or a disk reads as more than letters.
      name ||= String("path" in of ? of.path : piece.name).replace(/^.*\//s, "").replace(/[\p{C}\\/:*?"<>|]|^[. ]+|[. ]+$/gu, "_") || "file";
      // A card or a form may have come while it was read.
      const refusal = from === 0 ? this.#busy() : undefined;
      if (refusal) return { refusal };
      if (from === 0 && !(await this.#asks(["Save ", el("strong", {}, name), `, ${Math.ceil(size / 1000)} kB?`], "Save"))) return { ok: { cancelled: {} } };
      if (revision !== (first ??= revision)) return { refusal: refused("conflict", "file_changed", "That file changed while it was read. Try again.") };
      pieces.push(bytes as string);
      from = next;
    }
    // Bytes of no type: a browser saves them, and shows them as no page of the home's.
    this.#on.host.save(name, new Blob(pieces, { type: "application/octet-stream" }));
    return { ok: { saved: {} } };
  }

  /** Asks its person `question` in the bar, and resolves within the click that answers it. */
  #asks(question: (Node | string)[], yes: string): Promise<boolean> {
    return new Promise((resolve) => void (this.#drop = this.#on.frames.bar.ask(question, el("button", { type: "button", class: "approve" }, yes), resolve)));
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
