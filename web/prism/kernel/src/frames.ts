// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The frame manager: one sandboxed frame per open tincture, beside the
// application's and never inside it. A frame gets its files by its path and
// everything else over the one port the kernel hands it; the kernel reads
// each message's shape, answers what is its own, and carries the rest to
// the home as that frame's, where the frame's own row decides. A call that
// is not carried is refused to the frame that made it, and says why.

import { mayRequest } from "./allow.ts";
import { el } from "./dom.ts";
import { refused } from "./sync.ts";
import { type Rect, type ToApp, count, isFrameId, isObject, readFromFrame, readToFrame } from "./wire/port.ts";

interface Open {
  frame: HTMLIFrameElement;
  port: MessagePort;
  /** The calls it made that the home has not answered. */
  asked: Set<number>;
}

export interface Carrier {
  /** Carries a frame's message to the home. False when it was not sent. */
  send(frameId: string, msg: unknown): boolean;
  /** Tells the application what a frame did, and never what it said. */
  tell(message: ToApp & { t: "frame_verb" }): void;
}

export class Frames {
  readonly #open = new Map<string, Open>();
  readonly #stage: HTMLElement;
  readonly #carrier: Carrier;

  /** Frames are made in `stage`, where the application's own frame is. */
  constructor(stage: HTMLElement, carrier: Carrier) {
    [this.#stage, this.#carrier] = [stage, carrier];
  }

  /** Opens the frame the home made a row for. False for a page that is not that frame's. */
  open(frameId: string, path: string): boolean {
    const own = path.startsWith(`/_t/${frameId}/`) && /^[A-Za-z0-9._/-]+$/.test(path) && !path.includes("..");
    if (!isFrameId(frameId) || !own || this.#open.has(frameId)) return false;
    const frame = el("iframe", { sandbox: "allow-scripts", allow: "", referrerpolicy: "no-referrer", class: "tincture", hidden: "", src: path });
    const { port1: port, port2: theirs } = new MessageChannel();
    port.onmessage = (event) => this.#heard(frameId, event.data);
    // The port goes to the first page the frame loads, and to no later one.
    frame.addEventListener("load", () => frame.contentWindow?.postMessage({ cyfr: "port", frame: frameId }, "*", [theirs]), { once: true });
    this.#open.set(frameId, { frame, port, asked: new Set() });
    this.#stage.append(frame);
    return true;
  }

  /** Puts a frame where the application says, never outside the stage. */
  place(frameId: string, rect: Rect, visible: boolean): void {
    const open = this.#open.get(frameId);
    if (!open) return;
    const x = Math.max(0, rect.x);
    const y = Math.max(0, rect.y);
    const width = Math.max(0, Math.min(rect.x + rect.width, this.#stage.clientWidth) - x);
    const height = Math.max(0, Math.min(rect.y + rect.height, this.#stage.clientHeight) - y);
    open.frame.hidden = !visible || width === 0 || height === 0;
    Object.assign(open.frame.style, { left: `${x}px`, top: `${y}px`, width: `${width}px`, height: `${height}px` });
  }

  /** Ends a frame: its port first, then its page. The home is told, unless it said so. */
  close(frameId: string, byHome = false): void {
    const open = this.#open.get(frameId);
    if (!open) return;
    this.#open.delete(frameId);
    open.port.close();
    open.frame.remove();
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
    if (typeof msg === "object" && msg !== null && (msg as { t?: unknown }).t === "closed") return this.close(frameId, true);
    const read = readToFrame(msg);
    if (!read) return;
    if (read.t === "result") open.asked.delete(read.id);
    open.port.postMessage(read);
  }

  /**
   * The socket is gone. A frame outlasts it, as its row at the home does,
   * but the answers to what it asked do not: each call the home has not
   * answered is answered here, as one that may or may not have been done.
   */
  lost(): void {
    const refusal = refused("uncertain", "answer_lost", "Your CYFR's answer was lost: this may or may not have been done.");
    for (const { port, asked } of this.#open.values()) {
      for (const id of asked) port.postMessage({ t: "result", id, refusal });
      asked.clear();
    }
  }

  #heard(frameId: string, data: unknown): void {
    const open = this.#open.get(frameId);
    if (!open) return;
    const refuse = (id: unknown, refusal: ReturnType<typeof refused>) => void (count(id) && open.port.postMessage({ t: "result", id, refusal }));
    const message = readFromFrame(data);
    if (!message) {
      refuse(isObject(data) ? data.id : undefined, refused("invalid_argument", "malformed", "That is no message of a tincture's."));
    } else if (message.t === "verb") {
      if (message.verb === "close") this.close(frameId);
      else this.#carrier.tell({ t: "frame_verb", frame_id: frameId, verb: message.verb, args: message.args });
    } else if (message.t === "tell") {
      // Nothing answers it, so nothing says it was not carried.
      this.#carrier.send(frameId, message);
    } else if (message.t === "request" && (open.frame.hidden || !mayRequest(message.operation))) {
      // An app asks only for what the catalog lets an app ask, and only while its person can see it. Nothing else reaches the home.
      refuse(message.id, refused("forbidden", open.frame.hidden ? "hidden" : "not_requestable", "An app may not ask for that."));
    } else if (this.#carrier.send(frameId, message)) {
      open.asked.add(message.id);
    } else {
      refuse(message.id, refused("unavailable", "not_sent", "This could not be sent to your CYFR."));
    }
  }
}
