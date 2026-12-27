// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What the shipped tinctures are tried against: the kernel's own frame
// manager, and behind it a home that answers what a frame asks as the wire
// says it does. It holds one thread's cards, checks each act against them
// as they stand, and sends what changed. It runs in plain Node and in a
// browser's page alike.

import { Bar } from "../kernel/src/bar.ts";
import { Guard } from "../kernel/src/cards.ts";
import { Frames } from "../kernel/src/frames.ts";

export type Json = Record<string, any>;

/** What a tincture is opened on, and each stream it may read, as its items stand. */
export interface Opening {
  frame: string;
  path: string;
  canvas?: Json;
  thread?: Json;
  streams: Record<string, Json[]>;
}

const FORECAST = {
  current_condition: [{ temp_C: "18", temp_F: "64", FeelsLikeC: "17", FeelsLikeF: "63", humidity: "60", windspeedKmph: "9", weatherDesc: [{ value: "Sunny" }] }],
  nearest_area: [{ areaName: [{ value: "Paris" }], country: [{ value: "France" }] }],
};

export class TinctureHome {
  readonly frames: Frames;
  /** What came of the frame to the home, and to the application, in order. */
  readonly sent: Json[] = [];
  readonly told: Json[] = [];
  #open: Opening | undefined;
  /** The stream each number is of. */
  readonly #reading = new Map<number, string>();

  constructor(stage: HTMLElement) {
    this.frames = new Frames(stage, {
      send: (_frame, msg) => {
        this.sent.push(msg as Json);
        // An answer never comes before the ask is over.
        queueMicrotask(() => this.#asked(msg as Json));
        return true;
      },
      tell: (message) => void this.told.push(message),
      credential: async () => false,
    }, new Bar(new Guard(() => performance.now()), () => false));
  }

  /** Opens a tincture where its person sees it, and forgets the one before. */
  open(opening: Opening): boolean {
    this.frames.closeAll();
    this.sent.length = this.told.length = 0;
    this.#reading.clear();
    this.#open = opening;
    const opened = this.frames.open(opening.frame, opening.path, { canvas: opening.canvas, thread: opening.thread });
    this.show(true);
    return opened;
  }

  show(visible: boolean): void {
    this.frames.place((this.#open as Opening).frame, { x: 0, y: 0, width: 1200, height: 800 }, visible, "desk", []);
  }

  #say(message: Json): void {
    this.frames.deliver((this.#open as Opening).frame, message);
  }

  #card(id: unknown): Json | undefined {
    return this.#open?.streams["cards.changes"]?.find((item) => item.id === id);
  }

  #asked(msg: Json): void {
    const { id } = msg;
    const ok = (ok: unknown) => this.#say({ t: "result", id, ok });
    const refuse = (cls: string, message: string) => this.#say({ t: "result", id, refusal: { class: cls, reason: cls, message, stage: "handler" } });
    switch (msg.t) {
      case "sub": {
        const items = this.#open?.streams[msg.stream];
        if (!items) return refuse("forbidden", "This tincture does not declare that stream.");
        this.#reading.set(id, msg.stream);
        const event = (event: Json) => this.#say({ t: "event", id, event });
        event({ type: "subscribed" });
        for (const data of items) event({ type: "event", stream: msg.stream, subject: null, id: null, data });
        return event({ type: "snapshot", at: "2026-12-05T09:42:00Z" });
      }
      case "unsub":
        return void this.#reading.delete(id);
      case "card": {
        for (const [at, { card, act, base }] of msg.acts.entries()) {
          const held = this.#card(card);
          if (!held) return ok({ refused: { reason: "not_found", at } });
          if (act === "change" && base !== held.revision) return ok({ refused: { reason: "stale", at, revision: held.revision } });
        }
        ok({ accepted: {} });
        for (const { card, act, set, picked, words } of msg.acts) {
          const held = this.#card(card) as Json;
          const answered = { question: null, waits: false, answer: { picked: picked ?? [], words: words ?? null } };
          Object.assign(held, act === "change" ? set : act === "answer" ? answered : { mark: "dropped", stands: "dropped" }, { revision: held.revision + 100 });
        }
        // A home says that the thread's cards moved, and not which: whoever reads them reads them again.
        for (const [id, stream] of this.#reading) {
          if (stream === "cards.changes") this.#say({ t: "event", id, event: { type: "event", stream, subject: null, id: null, data: { kind: "reset", id: "daily", revision: 1 } } });
        }
        return;
      }
      case "prefs": {
        const { prefs } = this.#open?.canvas as Json;
        if (msg.base !== prefs.revision) return ok({ stale: prefs });
        Object.assign(prefs, { document: { ...prefs.document, widgets: { ...prefs.document.widgets, ...msg.document.widgets } }, revision: prefs.revision + 1 });
        return ok({ saved: prefs });
      }
      case "open_link": {
        const held = this.#card(msg.card);
        return held?.revision === msg.revision && held?.text.includes(msg.url) ? ok({ found: {} }) : refuse("not_found", "Its card holds no such link.");
      }
      case "invoke":
        if (msg.ref !== "r:local.http:2.0.4") return refuse("forbidden", "This tincture does not name that reagent.");
        return ok({ ok: { status: 200, headers: [], body: btoa(JSON.stringify(FORECAST)), truncated: false } });
    }
  }
}
