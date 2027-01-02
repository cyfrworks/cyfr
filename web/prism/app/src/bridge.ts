// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The application's bridge to its host. One realm serves exactly one home,
// so no message names one: each names the epoch of that home's session, in
// both directions, and what is of an epoch that is over is dropped. A
// browser's host hands over one port; a native host offers one command and
// one channel (`host/tauri.ts`). The messages are the same on both.

import { isByLink } from "../../shared/src/address.ts";
import type { Refusal, Saved } from "./kernel.ts";
import { SECTIONS } from "./places.ts";

/** This realm's home, as its host knows it. */
export interface Home {
  /** The home's exact origin. */
  origin: string;
  /** As the person named it on the host's page. */
  name: string;
  /** Counts this home's sessions on this host. */
  epoch: number;
  /** The home's activation, as its last `ready` named it. */
  activation: string;
  state: "live" | "lost" | "locked" | "key_locked" | "mismatch" | "signed_out";
}

/** Whether a browser has a way to the home at `origin`: not to one under the name that only its private link leads to. */
export const isBrowsed = (origin: string): boolean => origin !== "" && !isByLink(origin);

export type ToHost =
  | { t: "op"; id: number; op: string; args: object; idem: string }
  | { t: "sub"; id: number; stream: string; args: object; cursor?: string; credit: number }
  | { t: "unsub"; id: number }
  | { t: "credit"; id: number; n: number }
  | { t: "asset"; id: number; thread: string; blob: string }
  | { t: "cancel"; id: number }
  | { t: "draft"; draft: string }
  | { t: "page"; page: Page }
  | { t: "unread"; unread: boolean }
  | { t: "host"; id: number; act: "secret_form"; arg?: string }
  | { t: "host"; id: number; act: "pair_form" | "share_form" | "security" | "homes" }
  | { t: "host"; id: number; act: "cards" }
  | { t: "host"; id: number; act: "open_link" | "copy"; arg: string }
  | { t: "host"; id: number; act: "download"; arg: Saved }
  | { t: "host"; id: number; act: "pick"; arg: { accept: string[]; many: boolean } };

export type ToApp = { t: "ret"; id: number; ok: unknown } | { t: "ret"; id: number; refusal: Refusal } | { t: "ev"; id: number; seq: string; data: unknown } | { t: "end"; id: number; reason: string };

export type FromApp = { epoch: number; msg: ToHost };
export type FromHost = { epoch: number; msg: ToApp } | { t: "home"; home: Home; bar?: true; draft?: string; page?: Page; thread?: string; led?: true; entry?: string; signed?: true; program?: string; refused?: { op: string; args: Record<string, unknown>; why?: string } } | { t: "sys_state"; open: boolean; waiting: number };

/** The pages a host is told of, each by its name: which one its person is on, and nothing of what it shows. */
export const PAGES = ["thread", "entries", "automation", "files", ...SECTIONS.map((section) => `settings.${section}` as const)] as const;
export type Page = (typeof PAGES)[number];

/** The most a draft is, as UTF-8: more than the longest message is, whatever it is written in. */
export const DRAFT_BYTES = 192 * 1024;

/** One way to a host. A rejected post may carry the host's refusal. */
export interface Transport {
  post(message: FromApp): void | Promise<void>;
  listen(heard: (message: unknown) => void): void | Promise<void>;
}

/** A browser's host: the one port its page transferred. */
export function portTransport(port: Pick<MessagePort, "postMessage" | "start"> & { onmessage: ((event: MessageEvent) => void) | null }): Transport {
  return {
    post: (message) => { port.postMessage(message); },
    listen: (heard) => {
      port.onmessage = (event) => heard(event.data);
      port.start();
    },
  };
}

/** A call of this application's that its person signed for and the home then refused, with what it was sent with and why, in the home's words. */
export interface Handed {
  op: string;
  args: Record<string, unknown>;
  why: string;
}

/** What the bridge tells of the home, and whom it hands the rest to. */
export interface Bridged {
  /** The home as it changes. The first message says whether its host has a bar of its own, and may carry a draft, and the page its person was on, with the thread they had open, or the entry they signed to publish from there. A later one says the page `thread` with a thread where the host leads them there, as by a press on a notice. Any may carry a call that is handed back, once, or say that what its person signed for, or did on a page of the kernel's, is done (`signed`): what was read before may be of before that. Where that added a program for this application, it says which (`program`). A new session or activation sets `restarted`. */
  home(home: Home, more: { bar?: boolean; draft?: string; page?: Page; thread?: string; led?: true; entry?: string; signed?: true; program?: string; refused?: Handed; restarted: boolean }): void;
  /** One message of this epoch's, or of the host's own: a kernel hears it. */
  heard(message: ToApp | { t: "sys_state"; open: boolean; waiting: number }): void;
  closed(refusal: Refusal): void;
}

const isHeld = (value: unknown): value is Record<string, unknown> => typeof value === "object" && value !== null && !Array.isArray(value);

const unavailable: Refusal = { class: "unavailable", reason: "bridge_closed", message: "This page lost its connection.", stage: "surface" };
/** What a host says of what names a session that is over. It took nothing of it. */
const over: Refusal = { class: "stale", reason: "epoch_over", message: "The session this was asked in is over.", stage: "surface" };
const uncertain: Refusal = { class: "uncertain", reason: "uncertain", message: "CYFR didn’t confirm that this arrived.", stage: "surface" };

function postRefusal(error: unknown): Refusal {
  if (isHeld(error)) {
    const { class: kind, reason, message, stage } = error;
    if (typeof kind === "string" && typeof reason === "string" && typeof message === "string" && typeof stage === "string") {
      return { class: kind, reason, message, stage };
    }
  }
  return uncertain;
}

export class HostBridge {
  /** This realm's one home, once its host has said it. */
  home: Home | undefined;
  readonly #transport: Transport;
  readonly #to: Bridged;
  /** Startup messages, until the host announces its first live session. */
  #waiting: ToHost[] | undefined = [];
  #closed = false;
  /** What the host was asked and has not answered, each with the epoch it was asked under. */
  readonly #asked = new Map<number, number>();
  /** Whether something is unread, as it was last said. */
  #unread = false;

  constructor(transport: Transport, to: Bridged) {
    this.#transport = transport;
    this.#to = to;
    const close = () => {
      this.#closed = true;
      this.#waiting = undefined;
      this.#to.closed(unavailable);
    };
    try {
      void transport.listen((message) => this.#hear(message))?.catch(close);
    } catch {
      queueMicrotask(close);
    }
  }

  /** Posts one message under the epoch of this realm's home. */
  post(msg: ToHost): void {
    if (this.#closed) return this.#failed(msg, unavailable);
    // The list of homes is the host's own: it waits for no session, and opens under whatever epoch there is.
    const isHosts = msg.t === "host" && msg.act === "homes" && this.home !== undefined;
    if (this.#waiting && !isHosts) {
      if (msg.t === "cancel" || msg.t === "unsub") {
        this.#waiting = this.#waiting.filter((waiting) => !("id" in waiting) || waiting.id !== msg.id);
      } else {
        if (msg.t === "draft") this.#waiting = this.#waiting.filter((waiting) => waiting.t !== "draft");
        this.#waiting.push(msg);
      }
      return;
    }
    const home = this.home;
    if (!home) return this.#failed(msg, unavailable);
    if (msg.t === "op" || msg.t === "sub" || msg.t === "asset" || msg.t === "host") this.#asked.set(msg.id, home.epoch);
    // Whoever lets go of one waits for nothing of it.
    else if (msg.t === "unsub" || msg.t === "cancel") this.#asked.delete(msg.id);
    const dropped = (error: unknown) => this.#failed(msg, postRefusal(error));
    try {
      void this.#transport.post({ epoch: home.epoch, msg })?.catch(dropped);
    } catch (error) {
      dropped(error);
    }
  }

  #failed(msg: ToHost, refusal: Refusal): void {
    if ("id" in msg && msg.t !== "cancel" && msg.t !== "unsub") this.#tells({ t: "ret", id: msg.id, refusal });
  }

  /** Says what the host answered, or what is answered in its place: nobody waits for that any more. A stream goes on past what it says. */
  #tells(msg: ToApp): void {
    if (msg.t !== "ev") this.#asked.delete(msg.id);
    this.#to.heard(msg);
  }

  /** Hands the host what the person has not sent yet. The newest replaces the one before. Answers whether it was small enough to hand over. */
  draft(draft: string): boolean {
    if (new TextEncoder().encode(draft).length > DRAFT_BYTES) return false;
    this.post({ t: "draft", draft });
    return true;
  }

  /** Tells the host which page its person is on, and in which `thread` where that is one's. The newest replaces the one before. */
  page(page: Page, thread?: string): void {
    this.post({ t: "page", page, ...(thread !== undefined && { thread }) });
  }

  /** Tells the host whether something is unread. It holds that for one session, and is told again in the next. */
  unread(unread: boolean): void {
    this.#unread = unread;
    this.post({ t: "unread", unread });
  }

  #hear(message: unknown): void {
    if (this.#closed || !isHeld(message)) return;
    if (message.t === "home" && isHeld(message.home)) {
      const home = message.home as unknown as Home;
      const first = this.home === undefined;
      const restarted = this.home !== undefined && (this.home.epoch !== home.epoch || this.home.activation !== home.activation);
      // What waited under an epoch that is over was answered by the host already.
      if (this.home && this.home.epoch > home.epoch) return;
      this.home = home;
      // A host answers all it took in a session before it tells of the next. What is unanswered now it never took: it was on its way here as that session ended, and nothing more is said under its epoch.
      for (const [id, epoch] of [...this.#asked]) if (epoch < home.epoch) this.#tells({ t: "ret", id, refusal: over });
      if (home.state === "live" && this.#waiting) {
        const waiting = this.#waiting;
        this.#waiting = undefined;
        for (const msg of waiting) this.post(msg);
      }
      if (restarted && this.#unread) this.post({ t: "unread", unread: true });
      const page = first || (message.page === "thread" && typeof message.thread === "string") ? PAGES.find((name) => name === message.page) : undefined;
      const { refused } = message;
      const handed = isHeld(refused) && typeof refused.op === "string" && isHeld(refused.args) ? { refused: { op: refused.op, args: refused.args as Record<string, unknown>, why: typeof refused.why === "string" ? refused.why : "" } } : {};
      this.#to.home(home, { ...(first ? { bar: message.bar === true } : {}), ...(first && typeof message.draft === "string" ? { draft: message.draft } : {}), ...(page ? { page } : {}), ...(page === "thread" && typeof message.thread === "string" ? { thread: message.thread, ...(message.led === true ? { led: true } : {}) } : {}), ...(page === "entries" && typeof message.entry === "string" ? { entry: message.entry } : {}), ...(message.signed === true ? { signed: true, ...(typeof message.program === "string" ? { program: message.program } : {}) } : {}), ...handed, restarted });
      return;
    }
    if (message.t === "sys_state") return this.#to.heard(message as { t: "sys_state"; open: boolean; waiting: number });
    // Nothing is delivered under an epoch that is over, or one that has not begun.
    if (typeof message.epoch !== "number" || message.epoch !== this.home?.epoch || !isHeld(message.msg)) return;
    this.#tells(message.msg as ToApp);
  }
}
