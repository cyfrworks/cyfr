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
import { type FromFrame, type Rect, type ToApp, type Told, count, isFrameId, isObject, none, readFromFrame, readToFrame } from "./wire/port.ts";

/** How long a link may wait, for the home and then for its person: less than its page waits for the answer, so that none is opened that its page was told was not. */
export const LINK_MS = 25_000;
/** How often its person may close the form of a secret a frame asks for before that frame may ask no more. */
export const CREDENTIAL_ASKS = 3;

interface Open {
  /** The version it is, as the home named it. */
  entry: string;
  frame: HTMLIFrameElement;
  port: MessagePort;
  /** The number of the last thing it asked. */
  last: number;
  /** What it asked that the home has not answered, and each stream it has open: the home's word is taken on these alone. */
  asked: Map<number, "call" | "stream">;
  /** The links it asked to open, by the call each was asked in, until one is opened or let go. The home is asked first whether its card holds one. */
  links: Map<number, { url: string; stop(): void }>;
  /** Whether its person can see it: it is shown, and what covers it leaves some of it bare. */
  seen: boolean;
  covered: Rect[];
  /** How often its person closed the form of a secret it asked for. */
  declined: number;
  /** What it was last told of its place, as text: it is told nothing twice. */
  placed: Map<Told, string>;
}

export interface Carrier {
  /** Carries a frame's message to the home. False when it was not sent. */
  send(frameId: string, msg: unknown): boolean;
  /** Tells the application what a frame did, and never what it said. */
  tell(message: ToApp & { t: "frame_verb" }): void;
  /** Asks the person for the secret the tincture `entry` calls `name`, in the kernel's own form, and resolves to whether one was stored, or to nothing where they could not be asked. */
  credential(name: string, entry: string): Promise<boolean | undefined>;
}

/** What a frame its person cannot see does not get done: each is answered as cancelled, and goes nowhere. */
const SEEN = ["open", "open_link", "card", "prefs", "request"];

/** What is bare and thinner than this, in pixels, nobody sees: two rects that meet may miss each other by how a fraction is counted. */
const HAIR = 0.1;
/**
 * Whether `rects` together cover all of a frame `width` by `height`: each is
 * cut out of what those before it left bare, to the last fraction, and only
 * what is bare in the end is held to a hair. The thinner sides of its pieces
 * add up to one at the least where a square of that side is bare, however it
 * was cut.
 */
function covers(rects: Rect[], width: number, height: number): boolean {
  let bare = [{ left: 0, top: 0, right: width, bottom: height }];
  for (const { x, y, width, height } of rects) {
    bare = bare.flatMap((piece) => {
      const [left, top] = [Math.max(piece.left, x), Math.max(piece.top, y)];
      const [right, bottom] = [Math.min(piece.right, x + width), Math.min(piece.bottom, y + height)];
      if (left >= right || top >= bottom) return [piece];
      const beside = [{ ...piece, bottom: top }, { ...piece, top: bottom }, { left: piece.left, top, right: left, bottom }, { left: right, top, right: piece.right, bottom }];
      return beside.filter((made) => made.right > made.left && made.bottom > made.top);
    });
  }
  return bare.reduce((thin, { left, top, right, bottom }) => thin + Math.min(right - left, bottom - top), 0) < HAIR;
}

export class Frames {
  /** Where the kernel asks before it opens a link: outside the stage, where no frame draws. */
  readonly bar = el("aside", { class: "link", "aria-label": "Open a link", "aria-live": "polite", hidden: "" });
  /** The link the bar asks about. */
  #link: { open: Open; id: number } | undefined;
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
  open(frameId: string, path: string, { canvas = null, thread = null, subject = null, entry = "" }: Record<string, unknown> = {}): boolean {
    const own = path.startsWith(`/_t/${frameId}/`) && /^[A-Za-z0-9._/-]+$/.test(path) && !path.includes("..");
    if (!isFrameId(frameId) || !own || this.#open.has(frameId)) return false;
    const frame = el("iframe", { sandbox: "allow-scripts", allow: "", referrerpolicy: "no-referrer", class: "tincture", hidden: "", src: path });
    const { port1: port, port2: theirs } = new MessageChannel();
    port.onmessage = (event) => this.#heard(frameId, event.data);
    const handshake = { cyfr: "port", frame: frameId, canvas, thread, subject };
    // The port goes to the first page the frame loads, and to no later one.
    frame.addEventListener("load", () => frame.contentWindow?.postMessage(handshake, "*", [theirs]), { once: true });
    this.#open.set(frameId, { entry: String(entry), frame, port, last: -1, asked: new Map(), links: new Map(), seen: false, covered: [], declined: 0, placed: new Map() });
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
    open.covered = covered ?? open.covered;
    open.seen = !open.frame.hidden && !covers(open.covered, width, height);
    // What its person was to be asked about is asked no more once they do not see who asks.
    if (!open.seen) for (const id of [...open.links.keys()]) this.#unlink(open, id, "cancelled");
    const said: [Told, unknown][] = [["posture", posture], ["covered", covered], ["state", open.seen ? "live" : "frozen"]];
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
    for (const id of [...open.links.keys()]) this.#unlink(open, id, "cancelled");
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
    if (read.t !== "told") {
      // The home's word on what this frame does not wait for, or waits for no more, is no word.
      const kind = open.asked.get(read.id);
      if (!kind) return;
      if (read.t === "result" || (kind === "stream" && (read.event as { type?: unknown }).type === "ended")) open.asked.delete(read.id);
      if (read.t === "result" && open.links.has(read.id)) {
        // Only one plain word says that its card holds the link. Whether it is opened is then its person's to say.
        const { ok } = read as { ok?: unknown };
        if (isObject(ok) && Object.keys(ok).length === 1 && none(ok.found)) return this.#confirm(open, read.id);
        this.#forget(open, read.id);
        if ("ok" in read && !(isObject(ok) && "refused" in ok)) return open.port.postMessage({ t: "result", id: read.id, refusal: refused("corrupt", "unreadable_answer", "The answer could not be read.") });
      }
    }
    open.port.postMessage(read);
  }

  /**
   * The socket is gone. A frame outlasts it, as its row at the home does,
   * but the answers to what it asked do not, nor do its streams: each is
   * answered here, a call as one that may or may not have been done. No
   * link is asked about any more.
   */
  lost(): void {
    const refusal = refused("uncertain", "answer_lost", "Your CYFR's answer was lost: this may or may not have been done.");
    for (const open of this.#open.values()) {
      for (const id of [...open.links.keys()]) this.#unlink(open, id, "cancelled");
      for (const id of open.asked.keys()) open.port.postMessage({ t: "result", id, refusal });
      open.asked.clear();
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
    const hidden = !open.seen;
    if (hidden && "id" in message && SEEN.includes(message.t === "verb" ? message.verb : message.t)) return answer(message.id, { cancelled: {} });
    switch (message.t) {
      case "verb":
        return this.#verb(frameId, message, hidden, answer);
      case "credential":
        return void this.#credential(open, message.name).then((saved) => answer(message.id, { saved }));
      case "unsub":
        // Only what it reads is let go. Nothing answers it, so nothing says that a number was none of its streams'.
        if (open.asked.get(message.id) !== "stream") return;
        open.asked.delete(message.id);
        return void this.#carrier.send(frameId, message);
      case "tell":
        // Nothing answers it, so nothing says it was not carried.
        return void this.#carrier.send(frameId, message);
      case "request":
        // An app asks only for what the catalog lets an app ask. Nothing else reaches the home.
        if (!mayRequest(message.operation)) return refuse(message.id, refused("forbidden", "not_requestable", "An app may not ask for that."));
    }
    if (!this.#carrier.send(frameId, message)) return refuse(message.id, refused("unavailable", "not_sent", "This could not be sent to your CYFR."));
    open.asked.set(message.id, message.t === "sub" ? "stream" : "call");
    if (message.t !== "open_link") return;
    const late = setTimeout(() => this.#unlink(open, message.id, "cancelled"), LINK_MS);
    open.links.set(message.id, { url: message.url, stop: () => clearTimeout(late) });
  }

  /** What a frame does with its own place, or shows its person: the application's to do, told what and never by whose words. */
  #verb(frameId: string, message: FromFrame & { t: "verb" }, hidden: boolean, answer: (id: number, ok: object) => void): void {
    if (message.verb === "close") return this.close(frameId);
    if (hidden && (message.verb === "settings" || message.verb === "show")) return;
    this.#carrier.tell({ t: "frame_verb", frame_id: frameId, verb: message.verb, args: message.args });
    if (message.verb === "open") answer(message.id, { opened: {} });
  }

  /** Asks the person for a secret, unless they do not see who asks or closed the form for it often enough. */
  async #credential(open: Open, name: string): Promise<boolean> {
    if (!open.seen || open.declined >= CREDENTIAL_ASKS) return false;
    const saved = await this.#carrier.credential(name, open.entry);
    if (saved === false) open.declined++;
    return saved === true;
  }

  /** Asks the person whether to open a link of `open`'s, naming the host it goes to. One asked about before is not opened. */
  #confirm(open: Open, id: number): void {
    const { url } = open.links.get(id) as { url: string };
    if (this.#link) this.#unlink(this.#link.open, this.#link.id, "cancelled");
    // A click meant for what stood here before is none of this link's.
    const armedAt = performance.now() + GUARD_MS;
    const link = el("a", { href: url, target: "_blank", rel: "noopener noreferrer" }, "Open");
    link.addEventListener("click", (event) => (performance.now() < armedAt ? event.preventDefault() : this.#unlink(open, id, "opened")));
    const cancel = el("button", { type: "button" }, "Cancel");
    cancel.addEventListener("click", () => this.#unlink(open, id, "cancelled"));
    this.bar.replaceChildren(el("p", {}, "Open ", el("strong", {}, new URL(url).host), " in a new tab?"), cancel, link);
    this.bar.hidden = false;
    this.#link = { open, id };
  }

  /** What became of a link: its page is told, and it is asked about no more, by the home's word or in the bar. */
  #unlink(open: Open, id: number, outcome: "opened" | "cancelled"): void {
    if (!this.#forget(open, id)) return;
    open.asked.delete(id);
    open.port.postMessage({ t: "result", id, ok: { [outcome]: {} } });
  }

  #forget(open: Open, id: number): boolean {
    open.links.get(id)?.stop();
    if (this.#link?.open === open && this.#link.id === id) {
      this.#link = undefined;
      this.bar.hidden = true;
    }
    return open.links.delete(id);
  }
}
