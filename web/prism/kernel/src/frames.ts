// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The frame manager: one sandboxed frame per open tincture, beside the
// application's and never inside it. A frame gets its files by its path and
// everything else over the one port the kernel hands it; the kernel reads
// each message's shape, answers what is its own, and carries the rest to
// the home as that frame's, where the frame's own row decides. A call that
// is not carried is refused to the frame that made it, and says why.

import { mayRequest } from "./allow.ts";
import { GUARD_MS } from "./cards.ts";
import { el } from "./dom.ts";
import { refused } from "./sync.ts";
import { type FromFrame, type Rect, type ToApp, type Told, count, isFrameId, isObject, readFromFrame, readToFrame } from "./wire/port.ts";

interface Open {
  frame: HTMLIFrameElement;
  port: MessagePort;
  /** The number of the last thing it asked. */
  last: number;
  /** What it asked that the home has not answered, and each stream it has open. */
  asked: Set<number>;
  /** The links it asked to open, by the call each was asked in: the home is asked first whether its card holds one. */
  links: Map<number, string>;
  /** What it was last told of its place, as text: it is told nothing twice. */
  placed: Map<Told, string>;
}

export interface Carrier {
  /** Carries a frame's message to the home. False when it was not sent. */
  send(frameId: string, msg: unknown): boolean;
  /** Tells the application what a frame did, and never what it said. */
  tell(message: ToApp & { t: "frame_verb" }): void;
  /** Asks the person for the secret `name` in the kernel's own form, and resolves to whether one was stored. */
  credential(name: string): Promise<boolean>;
}

/** What a frame its person cannot see does not get done: each is answered as cancelled, and goes nowhere. */
const SEEN = ["open", "open_link", "card", "prefs"];

export class Frames {
  /** Where the kernel asks before it opens a link: outside the stage, where no frame draws. */
  readonly bar = el("aside", { class: "link", "aria-label": "Open a link", "aria-live": "polite", hidden: "" });
  /** Answers the frame whose link the bar asks about. */
  #link: { frameId: string; answer(outcome: "opened" | "cancelled"): void } | undefined;
  readonly #open = new Map<string, Open>();
  readonly #stage: HTMLElement;
  readonly #carrier: Carrier;

  /** Frames are made in `stage`, where the application's own frame is. */
  constructor(stage: HTMLElement, carrier: Carrier) {
    [this.#stage, this.#carrier] = [stage, carrier];
  }

  /**
   * Opens the frame the home made a row for, whose page is told what the
   * home says it is opened on. False for a page that is not that frame's.
   */
  open(frameId: string, path: string, { canvas = null, thread = null, subject = null }: Record<string, unknown> = {}): boolean {
    const own = path.startsWith(`/_t/${frameId}/`) && /^[A-Za-z0-9._/-]+$/.test(path) && !path.includes("..");
    if (!isFrameId(frameId) || !own || this.#open.has(frameId)) return false;
    const frame = el("iframe", { sandbox: "allow-scripts", allow: "", referrerpolicy: "no-referrer", class: "tincture", hidden: "", src: path });
    const { port1: port, port2: theirs } = new MessageChannel();
    port.onmessage = (event) => this.#heard(frameId, event.data);
    const handshake = { cyfr: "port", frame: frameId, canvas, thread, subject };
    // The port goes to the first page the frame loads, and to no later one.
    frame.addEventListener("load", () => frame.contentWindow?.postMessage(handshake, "*", [theirs]), { once: true });
    this.#open.set(frameId, { frame, port, last: -1, asked: new Set(), links: new Map(), placed: new Map() });
    this.#stage.append(frame);
    return true;
  }

  /** Puts a frame where the application says, never outside the stage, and tells its page what became of it. */
  place(frameId: string, rect: Rect, visible: boolean, posture?: "desk" | "hand", covered?: Rect[]): void {
    const open = this.#open.get(frameId);
    if (!open) return;
    const x = Math.max(0, rect.x);
    const y = Math.max(0, rect.y);
    const width = Math.max(0, Math.min(rect.x + rect.width, this.#stage.clientWidth) - x);
    const height = Math.max(0, Math.min(rect.y + rect.height, this.#stage.clientHeight) - y);
    open.frame.hidden = !visible || width === 0 || height === 0;
    Object.assign(open.frame.style, { left: `${x}px`, top: `${y}px`, width: `${width}px`, height: `${height}px` });
    const said: [Told, unknown][] = [["posture", posture], ["covered", covered], ["state", open.frame.hidden ? "frozen" : "live"]];
    for (const [on, value] of said) {
      const text = JSON.stringify(value);
      if (value === undefined || open.placed.get(on) === text) continue;
      open.placed.set(on, text);
      open.port.postMessage({ t: "told", on, value });
    }
  }

  /** Ends a frame: its port first, then its page. The home is told, unless it said so. */
  close(frameId: string, byHome = false): void {
    const open = this.#open.get(frameId);
    if (!open) return;
    this.#open.delete(frameId);
    open.port.close();
    open.frame.remove();
    if (this.#link?.frameId === frameId) this.#link.answer("cancelled");
    if (!byHome) this.#carrier.send(frameId, { t: "close" });
    this.#carrier.tell({ t: "frame_verb", frame_id: frameId, verb: "close", args: {} });
  }

  closeAll(byHome = false): void {
    for (const frameId of [...this.#open.keys()]) this.close(frameId, byHome);
  }

  /** What the home says to a frame. */
  deliver(frameId: string, msg: unknown): void {
    const open = this.#open.get(frameId);
    if (!open) return;
    if (isObject(msg) && msg.t === "closed") return this.close(frameId, true);
    const read = readToFrame(msg);
    if (!read) return;
    if (read.t === "result") {
      open.asked.delete(read.id);
      const url = open.links.get(read.id);
      open.links.delete(read.id);
      // Its card holds that link. Whether it is opened is its person's to say.
      if (url !== undefined && "ok" in read) return this.#confirm(frameId, read.id, url);
    }
    open.port.postMessage(read);
  }

  /**
   * The socket is gone. A frame outlasts it, as its row at the home does,
   * but the answers to what it asked do not, nor do its streams: each is
   * answered here, a call as one that may or may not have been done.
   */
  lost(): void {
    const refusal = refused("uncertain", "answer_lost", "Your CYFR's answer was lost: this may or may not have been done.");
    for (const { port, asked, links } of this.#open.values()) {
      for (const id of asked) port.postMessage({ t: "result", id, refusal });
      asked.clear();
      links.clear();
    }
  }

  #heard(frameId: string, data: unknown): void {
    const open = this.#open.get(frameId);
    if (!open) return;
    const refuse = (id: unknown, refusal: ReturnType<typeof refused>) => void (count(id) && open.port.postMessage({ t: "result", id, refusal }));
    const answer = (id: number, ok: object) => open.port.postMessage({ t: "result", id, ok });
    const message = readFromFrame(data);
    if (!message) return refuse(isObject(data) ? data.id : undefined, refused("invalid_argument", "malformed", "That is no message of a tincture's."));
    if ("id" in message && message.t !== "unsub") {
      // A number is one ask's alone: what the home says of one is never taken for its word on another.
      if (message.id <= open.last) return refuse(message.id, refused("invalid_argument", "number_reused", "That number was another ask's."));
      open.last = message.id;
    }
    const hidden = open.frame.hidden !== false;
    if (hidden && "id" in message && SEEN.includes(message.t === "verb" ? message.verb : message.t)) return answer(message.id, { cancelled: {} });
    switch (message.t) {
      case "verb":
        return this.#verb(frameId, message, hidden, answer);
      case "credential":
        return void (hidden ? Promise.resolve(false) : this.#carrier.credential(message.name)).then((saved) => answer(message.id, { saved }));
      case "unsub":
        open.asked.delete(message.id);
        return void this.#carrier.send(frameId, message);
      case "tell":
        // Nothing answers it, so nothing says it was not carried.
        return void this.#carrier.send(frameId, message);
      case "request":
        // An app asks only for what the catalog lets an app ask, and only while its person can see it. Nothing else reaches the home.
        if (hidden || !mayRequest(message.operation)) return refuse(message.id, refused("forbidden", hidden ? "hidden" : "not_requestable", "An app may not ask for that."));
    }
    if (!this.#carrier.send(frameId, message)) return refuse(message.id, refused("unavailable", "not_sent", "This could not be sent to your CYFR."));
    open.asked.add(message.id);
    if (message.t === "open_link") open.links.set(message.id, message.url);
  }

  /** What a frame does with its own place, or shows its person: the application's to do, told what and never by whose words. */
  #verb(frameId: string, message: FromFrame & { t: "verb" }, hidden: boolean, answer: (id: number, ok: object) => void): void {
    if (message.verb === "close") return this.close(frameId);
    if (hidden && (message.verb === "settings" || message.verb === "show")) return;
    this.#carrier.tell({ t: "frame_verb", frame_id: frameId, verb: message.verb, args: message.args });
    if (message.verb === "open") answer(message.id, { opened: {} });
  }

  /** Asks the person whether to open `url`, naming the host it goes to. One asked about before is not opened. */
  #confirm(frameId: string, id: number, url: string): void {
    this.#link?.answer("cancelled");
    const { port } = this.#open.get(frameId) as Open;
    const answer = (outcome: "opened" | "cancelled") => {
      this.#link = undefined;
      this.bar.hidden = true;
      port.postMessage({ t: "result", id, ok: { [outcome]: {} } });
    };
    // A click meant for what stood here before is none of this link's.
    const armedAt = performance.now() + GUARD_MS;
    const link = el("a", { href: url, target: "_blank", rel: "noopener noreferrer" }, "Open");
    link.addEventListener("click", (event) => (performance.now() < armedAt ? event.preventDefault() : answer("opened")));
    const cancel = el("button", { type: "button" }, "Cancel");
    cancel.addEventListener("click", () => answer("cancelled"));
    this.bar.replaceChildren(el("p", {}, "Open ", el("strong", {}, new URL(url).host), " in a new tab?"), cancel, link);
    this.bar.hidden = false;
    this.#link = { frameId, answer };
  }
}
