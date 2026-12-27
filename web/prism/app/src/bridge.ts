// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The application's bridge to its host. One realm serves exactly one home,
// so no message names one: each names the epoch of that home's session, in
// both directions, and what is of an epoch that is over is dropped. A
// browser's host hands over one port; a native host offers one command and
// one channel (`host/tauri.ts`). The messages are the same on both.

import type { Refusal, Saved } from "./kernel.ts";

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
  state: "live" | "lost" | "locked" | "mismatch" | "signed_out";
}

export type ToHost =
  | { t: "op"; id: number; op: string; args: object; idem: string }
  | { t: "sub"; id: number; stream: string; args: object; cursor?: string; credit: number }
  | { t: "unsub"; id: number }
  | { t: "credit"; id: number; n: number }
  | { t: "asset"; id: number; thread: string; blob: string }
  | { t: "cancel"; id: number }
  | { t: "draft"; draft: string }
  | { t: "host"; id: number; act: "secret_form" | "pair_form" | "share_form" | "security" | "homes" }
  | { t: "host"; id: number; act: "open_link" | "copy"; arg: string }
  | { t: "host"; id: number; act: "download"; arg: Saved }
  | { t: "host"; id: number; act: "pick"; arg: { accept: string[]; many: boolean } };

export type ToApp = { t: "ret"; id: number; ok: unknown } | { t: "ret"; id: number; refusal: Refusal } | { t: "ev"; id: number; seq: string; data: unknown } | { t: "end"; id: number; reason: string };

export type FromApp = { epoch: number; msg: ToHost };
export type FromHost = { epoch: number; msg: ToApp } | { t: "home"; home: Home; draft?: string } | { t: "sys_state"; open: boolean; waiting: number };

/** The most a draft is, as UTF-8. */
export const DRAFT_BYTES = 64 * 1024;

/** One way to a host: what posts a message to it, and what hears each of its own. */
export interface Transport {
  post(message: FromApp): void;
  listen(heard: (message: unknown) => void): void;
}

/** A browser's host: the one port its page transferred. */
export function portTransport(port: Pick<MessagePort, "postMessage" | "start"> & { onmessage: ((event: MessageEvent) => void) | null }): Transport {
  return {
    post: (message) => port.postMessage(message),
    listen: (heard) => {
      port.onmessage = (event) => heard(event.data);
      port.start();
    },
  };
}

/** What the bridge tells of the home, and whom it hands the rest to. */
export interface Bridged {
  /** The home, whenever anything of it changes. `draft` comes with the first alone. `restarted` says its activation is another than before. */
  home(home: Home, more: { draft?: string; restarted: boolean }): void;
  /** One message of this epoch's, or of the host's own: a kernel hears it. */
  heard(message: ToApp | { t: "sys_state"; open: boolean; waiting: number }): void;
}

const isHeld = (value: unknown): value is Record<string, unknown> => typeof value === "object" && value !== null && !Array.isArray(value);

export class HostBridge {
  /** This realm's one home, once its host has said it. */
  home: Home | undefined;
  readonly #transport: Transport;
  readonly #to: Bridged;
  /** What was posted before the host named an epoch to post it under. */
  #waiting: ToHost[] = [];

  constructor(transport: Transport, to: Bridged) {
    this.#transport = transport;
    this.#to = to;
    transport.listen((message) => this.#hear(message));
  }

  /** Posts one message under the epoch of this realm's home. */
  post(msg: ToHost): void {
    if (this.home) this.#transport.post({ epoch: this.home.epoch, msg });
    else this.#waiting.push(msg);
  }

  /** Hands the host what the person has not sent yet. The newest replaces the one before. Answers whether it was small enough to hand over. */
  draft(draft: string): boolean {
    if (new TextEncoder().encode(draft).length > DRAFT_BYTES) return false;
    this.post({ t: "draft", draft });
    return true;
  }

  #hear(message: unknown): void {
    if (!isHeld(message)) return;
    if (message.t === "home" && isHeld(message.home)) {
      const home = message.home as unknown as Home;
      const [first, restarted] = [this.home === undefined, this.home !== undefined && this.home.activation !== home.activation];
      // What waited under an epoch that is over was answered by the host already.
      if (this.home && this.home.epoch > home.epoch) return;
      this.home = home;
      // What was asked before the host named an epoch goes out first, in the order it was asked: whatever hearing of the home asks comes after it.
      for (const msg of this.#waiting.splice(0)) this.#transport.post({ epoch: home.epoch, msg });
      this.#to.home(home, { ...(first && typeof message.draft === "string" ? { draft: message.draft } : {}), restarted });
      return;
    }
    if (message.t === "sys_state") return this.#to.heard(message as { t: "sys_state"; open: boolean; waiting: number });
    // Nothing is delivered under an epoch that is over, or one that has not begun.
    if (typeof message.epoch !== "number" || message.epoch !== this.home?.epoch || !isHeld(message.msg)) return;
    this.#to.heard(message.msg as ToApp);
  }
}
