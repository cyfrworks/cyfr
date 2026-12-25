// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A change its person has to sign for. The home answers the call with a
// card and does nothing; the person signs the card on their account's
// pages, which is another page than this one; and back here the signed
// card is settled and the call made again to the letter, naming it. What
// has to outlast the visit is kept in the tab's own storage: the call, and
// which card went to be signed. A secret is sealed before it is a call.

import type { Card } from "./cards.ts";
import { type Outcome, type Sync } from "./sync.ts";

/** The tab's own storage. */
export interface Store {
  getItem(key: string): string | null;
  setItem(key: string, value: string): void;
  removeItem(key: string): void;
}

/** A call the kernel makes for itself. */
export interface Asked {
  op: string;
  args: Record<string, unknown>;
  idem: string;
}

/** Why this page was left for the account's pages. */
export type Handoff = { kind: "sign_in" } | { kind: "confirm"; card: string; revision: number };

const WAITING = "cyfr.waiting";
const HANDOFF = "cyfr.handoff";

function held<Value>(store: Store, key: string): Value | undefined {
  try {
    return JSON.parse(store.getItem(key) ?? "null") ?? undefined;
  } catch {
    return undefined;
  }
}

export class Confirmations {
  readonly #sync: Sync;
  readonly #store: Store;
  readonly #leave: (url: string) => void;
  readonly #pages: string;

  /** `pages` is the address of the account's pages, and `leave` goes there. */
  constructor(sync: Sync, store: Store, pages: string, leave: (url: string) => void) {
    this.#sync = sync;
    this.#store = store;
    this.#pages = pages;
    this.#leave = leave;
  }

  /** Makes a call. One answered with a card is kept until the card is settled. */
  async call(op: string, args: Record<string, unknown>, idem: string = crypto.randomUUID()): Promise<Outcome> {
    const outcome = await this.#sync.call(op, args, idem);
    if ("refusal" in outcome && outcome.refusal.class === "confirmation_required") {
      this.#keep({ ...this.#waiting(), [outcome.refusal.card]: { op, args, idem } });
    }
    return outcome;
  }

  /** Leaves for the account's pages with what they sign. */
  leave(handoff: Handoff, signing: string): void {
    this.#store.setItem(HANDOFF, JSON.stringify(handoff));
    this.#leave(`${this.#pages}/account/sign#${signing}`);
  }

  /** Why the page was left, once. */
  returned(): Handoff | undefined {
    const handoff = held<Handoff>(this.#store, HANDOFF);
    this.#store.removeItem(HANDOFF);
    return handoff;
  }

  /** The person said no to `card`: its call is never made. */
  forget(card: string): void {
    const { [card]: _, ...rest } = this.#waiting();
    this.#keep(rest);
  }

  /**
   * Settles the card the account's pages signed, and makes its call again.
   * Resolves to the call and what it was answered, or to the refusal alone
   * when the card did not settle or no call of this tab waited for it.
   */
  async signed(card: string, revision: number, signed: string): Promise<{ asked?: Asked; outcome: Outcome }> {
    const settled = await this.#sync.call("system.settle", { card, revision, verdict: "sign", signed }, crypto.randomUUID());
    const asked = this.#waiting()[card];
    if ("refusal" in settled || !asked) return { outcome: settled };
    const outcome = await this.#sync.call(asked.op, asked.args, asked.idem, card);
    this.forget(card);
    return { asked, outcome };
  }

  /** Settles a card that needs no signature. */
  settle(card: Card, verdict: string): Promise<Outcome> {
    if (verdict === "cancel" || verdict === "deny") this.forget(card.card);
    return this.#sync.call("system.settle", { card: card.card, revision: card.revision, verdict }, crypto.randomUUID());
  }

  #waiting(): Record<string, Asked> {
    return held<Record<string, Asked>>(this.#store, WAITING) ?? {};
  }

  #keep(waiting: Record<string, Asked>): void {
    this.#store.setItem(WAITING, JSON.stringify(waiting));
  }
}
