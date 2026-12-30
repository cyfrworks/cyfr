// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A change its person has to sign for. The home answers the call with a
// card and does nothing; the person signs the card on their account's
// pages, which is another page than this one; and back here the signed
// card is settled and the call made again to the letter, naming it. What
// has to outlast the visit is kept in the tab's own storage: the call, the
// session it was made in, its card's deadline and title, and which card
// went to be signed. A secret is sealed before it is a call.

import { parsed } from "./bytes.ts";
import type { Card } from "./cards.ts";
import { type Outcome, type Sync, sendable } from "./sync.ts";
import { KEY, OPERATION, isObject } from "./wire/port.ts";
import { isCardId, refused } from "./wire/rejection.ts";

/** The tab's own storage. */
export type Store = { getItem(key: string): string | null; setItem(key: string, value: string): void; removeItem(key: string): void };

/** A call the kernel makes for itself. */
export type Asked = { op: string; args: Record<string, unknown>; idem: string };

/**
 * A call as the tab keeps it while its card waits: with the session it was
 * made in and, once its card is heard of, until when the home lets the card
 * be answered and what the card is called. The deadline is the home's, and
 * the home alone says what is late: here it serves to throw away a call
 * that nobody will come back for.
 */
type Kept = Asked & { session_id: string; deadline?: number; title?: string };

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
/** Why what was signed is not used: its call was made in another session, is no longer kept, and is never made. */
const SESSION_CHANGED = () => refused("conflict", "session_changed", "You signed in again since you asked for this, so it was not done. Ask for it again.");
/** Why the home takes no answer for a card that is over, however it ended: its words say how. */
export const OVER = "card_settled";
/** What a window says whose call another window of its person's carried out, under the one signature there was. */
export const DONE_ELSEWHERE = "done_elsewhere";
export const ELSEWHERE_DONE = () => refused("conflict", DONE_ELSEWHERE, "This was done in another window.");


const held = <Value>(store: Store, key: string) => (parsed(() => store.getItem(key) ?? "") ?? undefined) as Value | undefined;

export class Confirmations {
  readonly #sync: Sync;
  readonly #store: Store;
  readonly #leave: (url: string) => void;
  readonly #pages: string;
  /** Who waits here to hear what became of a call its card was raised for, by the card, and whether that call is being made again. */
  readonly #waits = new Map<string, { resolve(outcome: Outcome | undefined): void; making: boolean }>();
  /** What each call on its way hears of the cards: one may be over before the call it was raised for is answered. */
  readonly #hears = new Set<Heard>();
  /** The cards that wait for an answer, as far as the stream has said. */
  readonly #open = new Set<string>();
  /** Whether the cards are heard of now. */
  #hearing = false;
  /** The session there is, once the home named it. */
  #session = "";
  /** The cards whose call another session made: it is no longer kept. */
  readonly #dropped = new Set<string>();
  /** The card this page came back from the account's pages for: what is kept for it is the home's to judge, and nothing here throws it away. */
  #returning: string | undefined;
  /** Whether every card that waits has been heard of since the cards were last read from their start. */
  #listed = false;
  readonly #now: () => number;

  /** `pages` is the address of the account's pages, and `leave` goes there. `now` is this browser's time, by which nothing is refused. */
  constructor(sync: Sync, store: Store, pages: string, leave: (url: string) => void, now: () => number = Date.now) {
    [this.#sync, this.#store, this.#pages, this.#leave, this.#now] = [sync, store, pages, leave, now];
  }

  /** The home named the session this is. What the tab kept of another is dropped: it is not made under this one, whoever signs for it. */
  session(id: string): void {
    this.#session = id;
    this.#prune((card, kept) => {
      const mine = kept.session_id === id;
      if (!mine) this.#dropped.add(card);
      return mine;
    });
  }

  /** Keeps of what the tab kept only what `stays` says, of the calls that are whole. */
  #prune(stays: (card: string, kept: Kept) => boolean): void {
    const waiting = this.#waiting();
    const kept = Object.fromEntries(Object.keys(waiting).flatMap((card) => {
      const call = this.#asked(card);
      return call && !stays(card, call) ? [] : [[card, waiting[card]]];
    }));
    if (Object.keys(kept).length < Object.keys(waiting).length) this.#keep(kept as Record<string, Kept>);
  }

  /** Makes a call. One answered with a card is kept until the card is settled. */
  async call(op: string, args: Record<string, unknown>, idem: string = crypto.randomUUID(), realm?: AbortSignal): Promise<Outcome> {
    const outcome = await this.#sync.call(op, args, idem, undefined, ONCE.has(op), !realm);
    if (!realm?.aborted && "refusal" in outcome && outcome.refusal.class === "confirmation_required") {
      try {
        this.#keep({ ...this.#waiting(), [outcome.refusal.card]: { op, args, idem, session_id: this.#session } });
      } catch {
        // The home has it and asks for a signature, which would be for nothing: this tab could not make the call again.
        return { refusal: refused("unavailable", NOT_KEPT, "Your CYFR asks you to sign for this, but this browser could not remember what for. Cancel what it asks, and try again.") };
      }
    }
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
   * in the CYFR app, the call is made again and its answer is this one's.
   * Of a card that comes to nothing, or that nothing is heard of, the
   * answer is the home's first: that it has to be signed for.
   */
  async held(op: string, args: Record<string, unknown>, idem: string, realm: AbortSignal): Promise<Outcome> {
    const heard: Heard = { over: new Map(), missed: !this.#hearing };
    this.#hears.add(heard);
    const outcome = await this.call(op, args, idem, realm);
    this.#hears.delete(heard);
    if (!("refusal" in outcome) || outcome.refusal.class !== "confirmation_required") return outcome;
    const { card } = outcome.refusal;
    const forget = () => this.forget(card);
    if (realm.aborted) {
      forget();
      return outcome;
    }
    realm.addEventListener("abort", forget, { once: true });
    try {
      return (await this.#ended(card, heard)) ?? outcome;
    } finally {
      realm.removeEventListener("abort", forget);
    }
  }

  /** Leaves for the account's pages with what they sign. */
  leave(handoff: Handoff, signing: string): void {
    this.#store.setItem(HANDOFF, JSON.stringify(handoff));
    this.#leave(`${this.#pages}/account/sign#${signing}`);
  }

  /** Leaves to have `card` signed, where its call is this tab's to make again. Otherwise says why it is not signed here. */
  sign(card: Card): string | undefined {
    if (!this.#asked(card.card)) return elsewhere().message;
    this.#note(card);
    this.leave({ kind: "confirm", card: card.card, revision: card.revision }, card.signing ?? "");
    return undefined;
  }

  /** Keeps with the call of `card` what the card says of itself: until when the home lets it be answered, and what it is called. */
  #note({ card, deadline, title }: Card): void {
    const kept = this.#asked(card);
    if (!kept || (kept.deadline === deadline && kept.title === title)) return;
    try {
      this.#keep({ ...this.#waiting(), [card]: { ...kept, ...(deadline === undefined ? {} : { deadline }), title } });
    } catch {
      // The call is kept as it was: what the card says of itself is only for tidying up, and for a word afterwards.
    }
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
    if (handoff?.kind === "confirm") this.#returning = handoff.card;
    return handoff;
  }

  /** The session is over: no call it held is made in another. */
  clear(): void {
    this.#store.removeItem(WAITING);
    this.#dropped.clear();
    this.#open.clear();
    for (const card of [...this.#waits.keys()]) this.#end(card, undefined);
  }

  /**
   * The cards are read from their start, and heard of from here on. A call
   * whose card's deadline is past is thrown away: its card is over, though
   * no page was there to hear it end. The browser's clock decides that for
   * no call somebody came back to sign for.
   */
  hearing(): void {
    this.#hearing = true;
    this.#listed = false;
    const now = this.#now();
    this.#prune((card, { deadline }) => card === this.#returning || deadline === undefined || now < deadline);
  }

  /** The cards are heard of no more, or not all of them: whoever waits on one is told that nothing came of it, unless its call is on its way. */
  unheard(): void {
    this.#hearing = false;
    this.#listed = false;
    for (const heard of this.#hears) heard.missed = true;
    this.#open.clear();
    for (const [card, { making }] of [...this.#waits]) if (!making) this.#end(card, undefined);
  }

  /** The person said no to `card`, or it is over: its call is never made. */
  forget(card: string): void {
    const { [card]: kept, ...rest } = this.#waiting();
    if (kept !== undefined) this.#keep(rest);
    this.#end(card, undefined);
  }

  /**
   * Resolves once the call `card` was raised for is made again and
   * answered, or to nothing once it will not be. `heard` is what was heard
   * of the cards while that call was on its way: a card that is not known to
   * wait, and may have gone by unheard, is not waited for. One that is only
   * not here yet is.
   */
  #ended(card: string, { over: ended, missed }: Heard): Promise<Outcome | undefined> {
    return new Promise((resolve) => {
      this.#waits.set(card, { resolve, making: false });
      const over = ended.get(card);
      if (over) void this.heard(over);
      else if (missed && !this.#open.has(card)) this.#end(card, undefined);
    });
  }

  /**
   * What became of a card, as the stream says it. One that is waited for
   * here and was signed on another of its person's screens, as in the CYFR
   * app, is this tab's to go on with.
   */
  async heard(item: Card): Promise<void> {
    const { card, state, verdict } = item;
    if (state === "open" || state === "left") {
      this.#open.add(card);
      return this.#note(item);
    }
    this.#open.delete(card);
    // The cards that wait are told first, each as waiting. The first that is told as over says that all of them were: a call kept for a card that is not among them is kept for nothing.
    if (!this.#listed) {
      this.#listed = true;
      this.#prune((held) => held === card || held === this.#returning || this.#open.has(held) || this.#waits.get(held)?.making === true);
    }
    const wait = this.#waits.get(card);
    if (!wait) {
      for (const { over } of this.#hears) over.set(card, item);
      // Nobody waits to make its call again, and a card that is over is signed no more: what the tab kept for it is of no use.
      return this.forget(card);
    }
    if (wait.making) return;
    const asked = this.#asked(card);
    if (state !== "settled" || verdict !== "sign" || !asked) return this.forget(card);
    wait.making = true;
    const outcome = await this.#again(card, asked);
    // The session ended meanwhile, and what it kept with it: nobody waits, and nothing is written again.
    if (this.#waits.get(card) !== wait) return;
    this.#end(card, outcome);
    this.forget(card);
  }

  /**
   * Makes the call `card` was signed for again, naming the card. Two
   * windows of one person may wait for one card, with the same call: the
   * home takes the signature once, for whichever makes it first, and the
   * other is told that it was done in another window. It is not made a
   * second time, and no second signature is asked for.
   */
  async #again(card: string, { op, args, idem }: Asked): Promise<Outcome> {
    const outcome = await this.#sync.call(op, args, idem, card, ONCE.has(op));
    return "refusal" in outcome && outcome.refusal.reason === "confirmation_used" ? { refusal: ELSEWHERE_DONE() } : outcome;
  }

  #end(card: string, outcome: Outcome | undefined): void {
    const wait = this.#waits.get(card);
    this.#waits.delete(card);
    wait?.resolve(outcome);
  }

  /**
   * Settles the card the account's pages signed, and makes its call again.
   * A signature is used up by settling, so a card whose call this tab does
   * not hold is not settled here: it stays open for the tab that does. Nor
   * is one whose call was made in another session. Whether it is late is
   * the home's to say. Resolves to the call, what its card was called and
   * what it was answered, or to why the card was not settled. A card that
   * was over before this signature came is one of those: it ran out, was
   * taken back, or was answered in another window, which makes its call.
   */
  async signed(card: string, revision: number, signed: string): Promise<{ asked?: Asked; title?: string; outcome: Outcome }> {
    if (this.#dropped.has(card)) return { outcome: { refusal: SESSION_CHANGED() } };
    const kept = this.#asked(card);
    if (!kept) return { outcome: { refusal: elsewhere() } };
    const { session_id: _, deadline: __, title, ...asked } = kept;
    const settled = await this.#sync.call("system.settle", { card, revision, verdict: "sign", signed }, crypto.randomUUID());
    if ("refusal" in settled) {
      // A card there is none of, or that is over, is signed no more: its call is kept no longer, and is not made again, since the home would ask anew for one whose card ended unsigned. One that only changed, or that the home could not answer for now, may be signed yet.
      if (settled.refusal.class === "not_found" || settled.refusal.reason === OVER) this.forget(card);
      return { outcome: settled };
    }
    const outcome = await this.#again(card, asked);
    this.forget(card);
    return { asked, ...(title === undefined ? {} : { title }), outcome };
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
  #asked(card: string): Kept | undefined {
    const waiting: Record<string, unknown> = this.#waiting();
    const kept = isCardId(card) && Object.hasOwn(waiting, card) ? waiting[card] : undefined;
    if (!isObject(kept) || !isObject(kept.args)) return undefined;
    const { op, args, idem, session_id, deadline, title } = kept;
    const named = typeof op === "string" && op.length <= 64 && OPERATION.test(op) && typeof idem === "string" && KEY.test(idem);
    const bound = typeof session_id === "string" && (deadline === undefined || Number.isSafeInteger(deadline)) && (title === undefined || typeof title === "string");
    if (!named || !bound) return undefined;
    // It is made again naming its card, and has to be something the home takes then: a signature is spent by settling.
    if (!sendable({ t: "call", id: Number.MAX_SAFE_INTEGER, op, args, idem, confirmation: card })) return undefined;
    return { op, args, idem, session_id, ...(deadline === undefined ? {} : { deadline: deadline as number }), ...(title === undefined ? {} : { title }) };
  }

  #waiting(): Record<string, Kept> {
    const kept = held<unknown>(this.#store, WAITING);
    return isObject(kept) ? (kept as Record<string, Kept>) : {};
  }

  #keep(waiting: Record<string, Kept>): void {
    this.#store.setItem(WAITING, JSON.stringify(waiting));
  }
}
