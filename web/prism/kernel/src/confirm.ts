// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A change its person has to sign for. The home answers the call with a
// card and does nothing; the person signs the card on their account's
// pages, which is another page than this one; and back here the signed
// card is settled and the call made again to the letter, naming it. What it
// was signed for may stand otherwise by then: the home answers with another
// card, and the call waits for that one as it did for the first. What has to
// outlast the visit is kept in the tab's own storage: the call, and which
// card went to be signed. A secret is sealed before it is a call.

import { parsed } from "./bytes.ts";
import type { Card } from "./cards.ts";
import { type Outcome, type Sync, sendable } from "./sync.ts";
import { KEY, OPERATION, isObject } from "./wire/port.ts";
import { isCardId, refused } from "./wire/rejection.ts";

/** The tab's own storage. */
export type Store = { getItem(key: string): string | null; setItem(key: string, value: string): void; removeItem(key: string): void };

/** A call the kernel makes for itself. */
export type Asked = { op: string; args: Record<string, unknown>; idem: string };

/** One that waits for its card, and whether another card was signed for it before. */
type Waiting = Asked & { again?: true };

/** What was heard of the cards while a call was on its way: those that were over by then, and whether some may have gone by unheard. */
type Heard = { over: Map<string, Card>; missed: boolean };

/** Why this page was left for the account's pages. */
export type Handoff = Door | { kind: "confirm"; card: string; revision: number };
/** Which of the home's doors lets its person in, with what the link to it held. */
export type Door = { kind: "sign_in" } | Link;
/** A door that a link opens, with the link's word. */
export type Link = { kind: "setup"; token: string } | { kind: "invite"; code: string };

/** The reason of a call whose card is raised and that this tab could not keep: it is not made again. */
export const NOT_KEPT = "not_kept";

/** The operations the home answers once only (`replay: never`): never sent twice. */
export const ONCE: ReadonlySet<string> = new Set(["channel.create", "channel.pair", "invitation.create", "session.unlock", "vault.authorize"]);

/**
 * The origin of the account's pages a kernel document names as its directory,
 * or "" when it names none the CYFR app would take either: an `https` address
 * written the one way, with no credentials, query or fragment, and no slash
 * at its end. Only a kernel document that is itself served over plain `http`
 * at `127.0.0.1`, a home tried on one machine, may name plain `http` there:
 * `kernel` is the origin of the kernel document.
 */
export function pagesOf(directory: string, kernel: string): string {
  const url = URL.canParse(directory) ? new URL(directory) : undefined;
  const local = (origin: string) => /^http:\/\/127\.0\.0\.1(:\d+)?$/.test(origin);
  const safe = url?.protocol === "https:" || (url !== undefined && local(kernel) && local(url.origin));
  const plain = url && !url.username && !url.password && !url.search && !url.hash && !/[#?/]$/.test(directory);
  return safe && plain && (url.pathname === "/" ? url.origin : url.href) === directory ? url.origin : "";
}

const WAITING = "cyfr.waiting";
const HANDOFF = "cyfr.handoff";

/** Why a card is not signed from a tab that did not ask for its change. */
export const elsewhere = () => refused("conflict", "other_tab", "This was started in another tab. Sign it there, or cancel it here.");

/** The card that `outcome` waits for, if it waits for one. */
export const cardOf = (outcome: Outcome): string | undefined => ("refusal" in outcome && outcome.refusal.class === "confirmation_required" ? outcome.refusal.card : undefined);

const held = <Value>(store: Store, key: string) => (parsed(() => store.getItem(key) ?? "") ?? undefined) as Value | undefined;

export class Confirmations {
  readonly #sync: Sync;
  readonly #store: Store;
  readonly #leave: (url: string) => void;
  readonly #pages: string;
  readonly #anew: (card: string) => void;
  /** Who waits here to hear whether a card is signed, by the card. */
  readonly #waits = new Map<string, (signed: boolean) => void>();
  /** What each call on its way hears of the cards: one may be over before the call it was raised for is answered. */
  readonly #hears = new Set<Heard>();
  /** The cards that wait for an answer, as far as the stream has said. */
  readonly #open = new Set<string>();
  /** Whether the cards are heard of now. */
  #hearing = false;

  /** `pages` is the address of the account's pages, and `leave` goes there. `anew` hears of a card that is asked in the place of one that was signed. */
  constructor(sync: Sync, store: Store, pages: string, leave: (url: string) => void, anew: (card: string) => void) {
    [this.#sync, this.#store, this.#pages, this.#leave, this.#anew] = [sync, store, pages, leave, anew];
  }

  /** Makes a call. One answered with a card is kept until the card is settled. */
  call(op: string, args: Record<string, unknown>, idem: string = crypto.randomUUID()): Promise<Outcome> {
    return this.#make({ op, args, idem });
  }

  /**
   * Makes `asked`, naming `signed`, the card that was signed for it, if one
   * was. Whatever card it is answered with, it is kept under that one, to the
   * letter, and under none before it. One that was let go of meanwhile, by its
   * person or with its session or its `realm`, is kept no more.
   */
  async #make({ op, args, idem }: Asked, signed?: string, realm?: AbortSignal): Promise<Outcome> {
    const outcome = await this.#sync.call(op, args, idem, signed, ONCE.has(op), !realm || signed !== undefined);
    if (realm?.aborted || (signed !== undefined && !this.holds(signed))) return outcome;
    const card = cardOf(outcome);
    const { [signed ?? ""]: _, ...rest } = this.#waiting();
    const waits: Waiting = { op, args, idem, ...(signed === undefined ? {} : { again: true }) };
    try {
      if (card !== undefined) this.#keep({ ...rest, [card]: waits });
      else if (signed !== undefined) this.#keep(rest);
    } catch {
      // The home has it and asks for a signature, which would be for nothing: this tab could not make the call again.
      if (card !== undefined) return { refusal: refused("unavailable", NOT_KEPT, "Your CYFR asks you to sign for this, but this browser could not remember what for. Cancel what it asks, and try again.") };
    }
    if (card !== undefined && signed !== undefined) this.#anew(card);
    return outcome;
  }

  /** Every page of the list `held` in what `op` answers as `name`, each asked for after the last `key` of the one before. Nothing when it cannot be read whole. */
  async list(op: string, name: string, key: string, held = name): Promise<Record<string, unknown>[] | undefined> {
    const all: Record<string, unknown>[] = [];
    for (let more = true; more; ) {
      const outcome = await this.call(op, all.length > 0 ? { after: all.at(-1)?.[key] } : {});
      const page = "ok" in outcome && isObject(outcome.ok) ? outcome.ok[name] : undefined;
      if (!isObject(page) || !Array.isArray(page[held])) return undefined;
      all.push(...page[held].filter(isObject));
      more = page.more === true && page[held].length > 0;
    }
    return all;
  }

  /**
   * Makes a call as `call` does, and holds one that is answered with a card
   * until that card is over. Signed on another of its person's screens, as
   * in the CYFR app, the call is made again and its answer is this one's; one
   * that is answered with another card waits for that. Of a card that comes to
   * nothing, or that nothing is heard of, the answer is the one that named it:
   * that it has to be signed for.
   */
  async held(op: string, args: Record<string, unknown>, idem: string, realm: AbortSignal): Promise<Outcome> {
    for (let signed: string | undefined; ; ) {
      const heard: Heard = { over: new Map(), missed: !this.#hearing };
      this.#hears.add(heard);
      const outcome = await this.#make({ op, args, idem }, signed, realm);
      this.#hears.delete(heard);
      if (realm.aborted && signed !== undefined) this.forget(signed);
      const card = cardOf(outcome);
      if (card === undefined || !this.holds(card)) return outcome;
      const forget = () => this.forget(card);
      realm.addEventListener("abort", forget, { once: true });
      const isSigned = await this.#signed(card, heard);
      realm.removeEventListener("abort", forget);
      if (!isSigned) return outcome;
      signed = card;
    }
  }

  /** Leaves for the account's pages with what they sign. */
  leave(handoff: Handoff, signing: string): void {
    this.#store.setItem(HANDOFF, JSON.stringify(handoff));
    this.#leave(`${this.#pages}/account/sign#${signing}`);
  }

  /** Leaves for `url`, another service's page that its person signs in at. */
  visit(url: string): void {
    this.#leave(url);
  }

  /** Keeps a link's word in this tab, however often its page is loaded, until its door is handed it. Where the tab keeps nothing, this page alone has it. */
  keep(link: Link): void {
    try {
      this.#store.setItem(HANDOFF, JSON.stringify(link));
    } catch {}
  }

  /** Why the page was left, once. */
  returned(): Handoff | undefined {
    const handoff = held<Handoff>(this.#store, HANDOFF);
    this.#store.removeItem(HANDOFF);
    return handoff;
  }

  /** Whether the call `card` was raised for is this tab's to make again. */
  holds(card: string): boolean {
    return this.#asked(card) !== undefined;
  }

  /** Whether `card` is asked in the place of one that was signed for the same call. */
  isAgain(card: string): boolean {
    return this.holds(card) && this.#waiting()[card]?.again === true;
  }

  /** The session is over: no call it held is made in another. */
  clear(): void {
    this.#store.removeItem(WAITING);
    this.#open.clear();
    for (const card of [...this.#waits.keys()]) this.#end(card, false);
  }

  /** The cards are heard of from here on. */
  hearing(): void {
    this.#hearing = true;
  }

  /** The cards are heard of no more, or not all of them: whoever waits on one is told that nothing came of it. */
  unheard(): void {
    this.#hearing = false;
    for (const heard of this.#hears) heard.missed = true;
    this.#open.clear();
    for (const card of [...this.#waits.keys()]) this.#end(card, false);
  }

  /** The person said no to `card`: its call is never made. */
  forget(card: string): void {
    const { [card]: kept, ...rest } = this.#waiting();
    // A session that is over has left nothing here, and nothing is written after it.
    if (kept !== undefined) this.#keep(rest);
    this.#end(card, false);
  }

  /**
   * Resolves once `card` is over, to whether it was signed. `heard` is what
   * was heard of the cards while the call it was raised for was on its way: a
   * card that is not known to wait, and may have gone by unheard, is not
   * waited for. One that is only not here yet is.
   */
  #signed(card: string, { over: ended, missed }: Heard): Promise<boolean> {
    return new Promise((resolve) => {
      this.#waits.set(card, resolve);
      const over = ended.get(card);
      if (over) this.heard(over);
      else if (missed && !this.#open.has(card)) this.#end(card, false);
    });
  }

  /**
   * What became of a card, as the stream says it. One that is waited for
   * here and was signed on another of its person's screens, as in the CYFR
   * app, is this tab's to go on with: the call is this tab's alone.
   */
  heard(item: Card): void {
    const { card, state, verdict } = item;
    if (state === "open" || state === "left") return void this.#open.add(card);
    this.#open.delete(card);
    if (!this.#waits.has(card)) {
      for (const { over } of this.#hears) over.set(card, item);
    } else if (state === "settled" && verdict === "sign" && this.holds(card)) this.#end(card, true);
    else this.forget(card);
  }

  #end(card: string, signed: boolean): void {
    const resolve = this.#waits.get(card);
    this.#waits.delete(card);
    resolve?.(signed);
  }

  /**
   * Settles the card the account's pages signed, and makes its call again.
   * A signature is used up by settling, so a card whose call this tab does
   * not hold is not settled here: it stays open for the tab that does.
   * Resolves to the call and what it was answered, or to why the card was
   * not settled.
   */
  async signed(card: string, revision: number, signed: string): Promise<{ asked?: Asked; outcome: Outcome }> {
    const asked = this.#asked(card);
    if (!asked) return { outcome: { refusal: elsewhere() } };
    const settled = await this.#sync.call("system.settle", { card, revision, verdict: "sign", signed }, crypto.randomUUID());
    if ("refusal" in settled) return { outcome: settled };
    return { asked, outcome: await this.#make(asked, card) };
  }

  /** Settles a card that needs no signature. */
  settle(card: Card, verdict: string): Promise<Outcome> {
    if (verdict === "cancel" || verdict === "deny") this.forget(card.card);
    return this.#sync.call("system.settle", { card: card.card, revision: card.revision, verdict }, crypto.randomUUID());
  }

  /**
   * The call kept for `card`: its own, under a card's id, and whole. What every object has (`toString`, `__proto__`)
   * is no call, and neither is what the tab's storage holds there that could not be made again as one.
   */
  #asked(card: string): Asked | undefined {
    const waiting: Record<string, unknown> = this.#waiting();
    const kept = isCardId(card) && Object.hasOwn(waiting, card) ? waiting[card] : undefined;
    if (!isObject(kept) || !isObject(kept.args)) return undefined;
    const { op, args, idem } = kept;
    const named = typeof op === "string" && op.length <= 64 && OPERATION.test(op) && typeof idem === "string" && KEY.test(idem);
    // It is made again naming its card, and has to be something the home takes then: a signature is spent by settling.
    return named && sendable({ t: "call", id: Number.MAX_SAFE_INTEGER, op, args, idem, confirmation: card }) ? { op, args, idem } : undefined;
  }

  #waiting(): Record<string, Waiting> {
    const kept = held<unknown>(this.#store, WAITING);
    return isObject(kept) ? (kept as Record<string, Waiting>) : {};
  }

  #keep(waiting: Record<string, Waiting>): void {
    this.#store.setItem(WAITING, JSON.stringify(waiting));
  }
}
