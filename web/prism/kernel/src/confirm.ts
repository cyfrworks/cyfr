// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A change its person has to sign for. The home answers the call with a
// card and does nothing; the person signs the card on their account's
// pages, which is another page than this one; and back here the signed
// card is settled and the call made again to the letter, naming it. What it
// was signed for may stand otherwise by then: the home answers with another
// card, and the call waits for that one as it did for the first. What has to
// outlast the visit is kept in the tab's own storage: the call, the session
// it was made in, its card's deadline and title, and which card went to be
// signed. A secret is sealed before it is a call.

import { parsed } from "./bytes.ts";
import type { Card } from "./card.ts";
import type { Home } from "./home.ts";
import { type Asked, DONE_ELSEWHERE, NOT_KEPT, type Outcome, OVER, cardOf } from "./outcome.ts";
import { type Sync, sendable } from "./sync.ts";
import { KEY, OPERATION, isObject } from "./wire/port.ts";
import { isCardId, refused } from "./wire/rejection.ts";

/** The tab's own storage. */
export type Store = { getItem(key: string): string | null; setItem(key: string, value: string): void; removeItem(key: string): void };

/**
 * A call as the tab keeps it while its card waits: with the session it was
 * made in and, once its card is heard of, until when the home lets the card
 * be answered and what the card is called. The deadline is the home's, and
 * the home alone says what is late: here it serves to throw away a call
 * that nobody will come back for. `again` says that another card was signed
 * for it before, and `from` which application asked for it, where one did.
 */
type Kept = Asked & { session_id: string; deadline?: number; title?: string; again?: true; from?: string };

/** What was heard of the cards while a call was on its way: those that were over by then, and whether some may have gone by unheard. */
type Heard = { over: Map<string, Card>; missed: boolean };

/** Why this page was left for the account's pages. */
export type Handoff = Door | { kind: "confirm"; card: string; revision: number };
/** Which of the home's doors lets its person in, with what the link to it held. */
export type Door = { kind: "sign_in" } | Link;
/** A door that a link opens, with the link's word. */
export type Link = { kind: "setup"; token: string } | { kind: "invite"; code: string };

/** The changes a form of the kernel's asks for by what its person filled in there, which is kept nowhere else. Any other is one press beside what it changes. */
export const FILLED: ReadonlySet<string> = new Set(["channel.create", "channel.pair", "share.create", "vault.authorize", "vault.put"]);

/** The operations the home does once for each time it is asked (`replay: never`): never sent twice. */
export const ONCE: ReadonlySet<string> = new Set(["channel.create", "channel.pair", "invitation.create", "program.input", "session.unlock", "vault.authorize"]);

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
/** How far past its card's deadline, by this browser's clock, a kept call is thrown away unheard. */
const LATE_MS = 60 * 60 * 1000;
const HANDOFF = "cyfr.handoff";
/** How long after a stream ended for no reason of its reader's it is read again: each time later, up to the last. */
const AGAIN_MS = [1_000, 5_000, 30_000];

/** Why a card is not signed from a tab that did not ask for its change. */
export const elsewhere = () => refused("conflict", "other_tab", "This was started in another tab. Sign it there, or cancel it here.");
/** Why what was signed is not used: its call was made in another session, is no longer kept, and is never made. */
const SESSION_CHANGED = () => refused("conflict", "session_changed", "You signed in again after you asked for this, so it wasn’t done. Ask for it again.");
/** What a window says whose call another window of its person's carried out. */
export const ELSEWHERE_DONE = () => refused("conflict", DONE_ELSEWHERE, "This was done in another window.");


const held = <Value>(store: Store, key: string) => (parsed(() => store.getItem(key) ?? "") ?? undefined) as Value | undefined;

export class Confirmations implements Home {
  readonly shownIn = "browser";
  readonly #sync: Sync;
  readonly #store: Store;
  readonly #leave: (url: string) => void;
  readonly #pages: string;
  readonly #anew: (card: string) => void;
  /** Who waits here to hear whether a card is signed, by the card. */
  readonly #waits = new Map<string, (signed: boolean) => void>();
  /** Whoever reads what stands for its person, as the Security page does: each reads it again at this. */
  readonly #readers = new Set<() => void>();
  /** What each call on its way hears of the cards: one may be over before the call it was raised for is answered. */
  readonly #hears = new Set<Heard>();
  /** The cards that wait for an answer, each as the stream last told it. */
  readonly #open = new Map<string, Card>();
  /** Whether the cards are heard of now. */
  #hearing = false;
  /** The session there is, once the home named it. */
  #session = "";
  /** The cards whose call another session made: it is no longer kept. */
  readonly #dropped = new Set<string>();
  /** The card this page came back from the account's pages for: what is kept for it is the home's to judge, and nothing here throws it away. */
  #returning: string | undefined;
  /** The cards that what was signed for them is settled with here, on its way or taken. */
  readonly #settles = new Set<string>();
  /** Whether every card that waits has been heard of since the cards were last read from their start. */
  #listed = false;
  readonly #now: () => number;
  /** The cards whose call is on its way again, each named by it. */
  readonly #making = new Set<string>();
  /** The cards a call was kept for as the cards were last read from their start. */
  #began = new Set<string>();

  /** `pages` is the address of the account's pages, and `leave` goes there. `anew` hears of a card that is asked in the place of one that was signed. `now` is this browser's time, by which nothing is refused. */
  constructor(sync: Sync, store: Store, pages: string, leave: (url: string) => void, anew: (card: string) => void, now: () => number = Date.now) {
    [this.#sync, this.#store, this.#pages, this.#leave, this.#anew, this.#now] = [sync, store, pages, leave, anew, now];
  }

  /** A kernel document is its home's own. */
  get origin(): string {
    return location.origin;
  }

  /** The host of the account service whose pages sign for this home. */
  get accounts(): string {
    return URL.canParse(this.#pages) ? new URL(this.#pages).hostname : "";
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
  call(op: string, args: Record<string, unknown>, idem: string = crypto.randomUUID()): Promise<Outcome> {
    return this.#make({ op, args, idem });
  }

  /**
   * Makes `asked`, naming `signed`, the card that was signed for it, if one
   * was. Whatever card it is answered with, it is kept under that one, to the
   * letter, and under none before it. One that was let go of meanwhile, by its
   * person or with its session or its `realm`, is kept no more.
   */
  async #make({ op, args, idem }: Asked, signed?: string, realm?: AbortSignal, from?: string): Promise<Outcome> {
    if (signed !== undefined) this.#making.add(signed);
    const made = await this.#sync.call(op, args, idem, signed, ONCE.has(op), !realm || signed !== undefined);
    if (signed !== undefined) this.#making.delete(signed);
    // Two windows of one person may wait for one card, with the same call. The home takes the signature once, for whichever makes the call first: the other is told that it was done in another window, and it is not made a second time.
    const outcome: Outcome = signed !== undefined && "refusal" in made && made.refusal.reason === "confirmation_used" ? { refusal: ELSEWHERE_DONE() } : made;
    if (realm?.aborted || (signed !== undefined && !this.holds(signed))) return outcome;
    const card = cardOf(outcome);
    const { [signed ?? ""]: _, ...rest } = this.#waiting();
    const waits: Kept = { op, args, idem, session_id: this.#session, ...(signed === undefined ? {} : { again: true }), ...(from === undefined ? {} : { from }) };
    try {
      if (card !== undefined) this.#keep({ ...rest, [card]: waits });
      else if (signed !== undefined) this.#keep(rest);
    } catch {
      // The home has it and asks for a signature, which would be for nothing: this tab could not make the call again.
      if (card !== undefined) return { refusal: refused("unavailable", NOT_KEPT, "This browser couldn’t keep what this CYFR asks you to sign. Cancel the card, and try again.") };
    }
    if (card !== undefined) {
      // The card may have been told before the call was answered with it: what it says of itself is kept with the call all the same.
      const told = this.#open.get(card);
      if (told) this.#note(told);
      // The card is this tab's own now, to sign or to cancel: where it is shown already it is drawn as that. One that is asked in the place of a signed one says so too.
      this.#anew(card);
    }
    return outcome;
  }

  /**
   * Reads the projection `stream` of its person's own until `end` is called: `heard` is told that it said something, and
   * `lost` that it says nothing for now. Where it was the socket that went, it goes on with the next one. Where it ended it is
   * read again from its start: at once where the home began again or something was missed, and otherwise in a while, or as
   * `again` is called. What its person always allows is none of any projection's: where a card of theirs ends with that, on
   * whichever of their screens, `heard` is told as well.
   */
  follows(stream: string, { heard, lost }: { heard(): void; lost(): void }): { again(): void; end(): void } {
    const sync = this.#sync;
    let held: number | undefined;
    let later: ReturnType<typeof setTimeout> | undefined;
    let ended = 0;
    const read = () => {
      clearTimeout(later);
      held = sync.sub(stream, {}, {
        ev: (_seq, said) => {
          sync.credit(held as number, 1);
          if (isObject(said) && "item" in said) heard();
        },
        cut: lost,
        end: (reason) => {
          held = undefined;
          if (reason === "gap" || reason === "activation_changed") return read();
          lost();
          later = setTimeout(read, AGAIN_MS[ended++] ?? AGAIN_MS.at(-1));
        },
      }, 16);
    };
    read();
    const again = () => (held === undefined ? read() : heard());
    this.#readers.add(again);
    return {
      again,
      end: () => {
        this.#readers.delete(again);
        clearTimeout(later);
        if (held !== undefined) sync.unsub(held);
      },
    };
  }

  /**
   * Makes a call as `call` does, and holds one that is answered with a card
   * until that card is over. Signed on another of its person's screens, as
   * in the CYFR app, the call is made again and its answer is this one's; one
   * that is answered with another card waits for that. Of a card that comes to
   * nothing, or that nothing is heard of, the answer is the one that named it:
   * that it has to be signed for.
   */
  async held(op: string, args: Record<string, unknown>, idem: string, realm: AbortSignal, from: string): Promise<Outcome> {
    for (let signed: string | undefined; ; ) {
      const heard: Heard = { over: new Map(), missed: !this.#hearing };
      this.#hears.add(heard);
      const outcome = await this.#make({ op, args, idem }, signed, realm, from);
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

  /** Leaves to have `card` signed, where its call is this tab's to make again. Otherwise says why it is not signed here. */
  sign(card: Card): string | undefined {
    if (!this.#asked(card.card)) return elsewhere().message;
    this.#note(card);
    try {
      this.leave({ kind: "confirm", card: card.card, revision: card.revision }, card.signing ?? "");
    } catch {
      // Back from the account's pages nobody would know what was signed. The card waits as it did.
      return "This browser couldn’t keep what you are about to sign. Free some of its storage, and sign again.";
    }
    return undefined;
  }

  /** Keeps with the call of `card` what the card says of itself: until when the home lets it be answered, and what it is called. */
  #note({ card, deadline, title }: Card): void {
    const kept = this.#asked(card);
    if (!kept || (kept.deadline === deadline && kept.title === title)) return;
    try {
      const waiting = this.#waiting();
      this.#keep({ ...waiting, [card]: { ...(waiting[card] as Kept), ...(deadline === undefined ? {} : { deadline }), title } });
    } catch {
      // The call is kept as it was: what the card says of itself is only for tidying up, and for a word afterwards.
    }
  }

  /** Leaves for `url`, another service's page that its person signs in at. */
  visit(url: string): void {
    this.#leave(url);
  }

  /** Opens the page of its person's devices at their account, in a tab of its own. */
  devices(): void {
    open(new URL("/account/devices", this.#pages), "_blank", "noopener");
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

  /** The entry that the call kept for `card` publishes, and the application that asked for it, where it is one that does. */
  publishes(card: string): { entry: string; from: string } | undefined {
    const { op, args, from } = this.#asked(card) ?? {};
    return op === "entry.publish" && typeof args?.entry === "string" && from !== undefined ? { entry: args.entry, from } : undefined;
  }

  /** Whether `card` is settled with what its person signed and brought here. */
  settles(card: string): boolean {
    return this.#settles.has(card);
  }

  /** Whether the call `card` was raised for is this tab's to make again. */
  holds(card: string): boolean {
    return this.#asked(card) !== undefined;
  }

  /** Whether `card` is asked in the place of one that was signed for the same call. */
  isAgain(card: string): boolean {
    return this.holds(card) && this.#waiting()[card]?.again === true;
  }

  /** Whether what its person filled in to a form here goes with `card`. */
  isFilled(card: string): boolean {
    const { op, from } = this.#asked(card) ?? {};
    return op !== undefined && from === undefined && FILLED.has(op);
  }

  /** The session is over: no call it held is made in another. */
  clear(): void {
    this.#store.removeItem(WAITING);
    this.#dropped.clear();
    this.#settles.clear();
    this.#open.clear();
    for (const card of [...this.#waits.keys()]) this.#end(card, false);
  }

  /**
   * The cards are read from their start, and heard of from here on. A call
   * whose card's deadline is an hour past is thrown away: its card is over,
   * though no page was there to hear it end. A browser's clock may be wrong
   * by minutes, so one that is past by less is kept for the home to say.
   * The browser's clock decides that for no call somebody came back to sign
   * for.
   */
  hearing(): void {
    this.#hearing = true;
    this.#listed = false;
    const now = this.#now();
    this.#prune((card, { deadline }) => card === this.#returning || deadline === undefined || now < deadline + LATE_MS);
    this.#began = new Set(Object.keys(this.#waiting()));
  }

  /** The cards are heard of no more, or not all of them: whoever waits on one is told that nothing came of it. */
  unheard(): void {
    this.#hearing = false;
    this.#listed = false;
    for (const heard of this.#hears) heard.missed = true;
    this.#open.clear();
    for (const card of [...this.#waits.keys()]) this.#end(card, false);
  }

  /** The person said no to `card`, or it is over: its call is never made. */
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
   * app, is this tab's to go on with.
   */
  heard(item: Card): void {
    const { card, state, verdict } = item;
    if (state === "open" || state === "left") {
      this.#open.set(card, item);
      return this.#note(item);
    }
    this.#open.delete(card);
    if (state === "settled" && verdict === "allow_always") for (const again of [...this.#readers]) again();
    // The cards that wait are told first, each as waiting. The first that is told as over says that all of them were: a call that was kept as the reading began, for a card that is not among them, is kept for nothing. One kept since is for a card raised since, which may be told only after this.
    if (!this.#listed) {
      this.#listed = true;
      this.#prune((held) => !this.#began.has(held) || held === card || held === this.#returning || this.#open.has(held) || this.#making.has(held));
    }
    // A call that is on its way may be answered with this card after it is over: its end is kept for that call, whoever else waits for the card.
    for (const { over } of this.#hears) over.set(card, item);
    if (!this.#waits.has(card)) {
      // Nobody waits to make its call again, and a card that is over is signed no more: what the tab kept for it is of no use. But for the card this page came back to sign for, and one whose call is on its way: that call ends what is kept.
      if (card !== this.#returning && !this.#making.has(card)) this.forget(card);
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
   * not hold is not settled here: it stays open for the tab that does. Nor
   * is one whose call was made in another session. Whether it is late is
   * the home's to say. Resolves to the call, what its card was called and
   * what it was answered, or to why the card was not settled. A card that
   * was over before this signature came is one of those: it ran out, was
   * taken back, or was answered in another window, which makes its call.
   */
  async signed(card: string, revision: number, signed: string): Promise<{ asked?: Asked; title?: string; from?: string; outcome: Outcome }> {
    if (this.#dropped.has(card)) return { outcome: { refusal: SESSION_CHANGED() } };
    const kept = this.#asked(card);
    if (!kept) return { outcome: { refusal: elsewhere() } };
    const { session_id: _, deadline: __, title, from, ...asked } = kept;
    this.#settles.add(card);
    const settled = await this.#sync.call("system.settle", { card, revision, verdict: "sign", signed }, crypto.randomUUID());
    if ("refusal" in settled) {
      this.#settles.delete(card);
      // A card there is none of, or that is over, is signed no more: its call is kept no longer, and is not made again, since the home would ask anew for one whose card ended unsigned. One that only changed, or that the home could not answer for now, may be signed yet.
      if (settled.refusal.class === "not_found" || settled.refusal.reason === OVER) this.forget(card);
      return { outcome: settled };
    }
    return { asked, ...(title === undefined ? {} : { title }), ...(from === undefined ? {} : { from }), outcome: await this.#make(asked, card, undefined, from) };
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
    const { op, args, idem, session_id, deadline, title, from } = kept;
    const named = typeof op === "string" && op.length <= 64 && OPERATION.test(op) && typeof idem === "string" && KEY.test(idem);
    const bound = typeof session_id === "string" && (deadline === undefined || Number.isSafeInteger(deadline)) && (title === undefined || typeof title === "string") && (from === undefined || typeof from === "string");
    if (!named || !bound) return undefined;
    // It is made again naming its card, and has to be something the home takes then: a signature is spent by settling.
    if (!sendable({ t: "call", id: Number.MAX_SAFE_INTEGER, op, args, idem, confirmation: card })) return undefined;
    return { op, args, idem, session_id, ...(deadline === undefined ? {} : { deadline: deadline as number }), ...(title === undefined ? {} : { title }), ...(from === undefined ? {} : { from }) };
  }

  #waiting(): Record<string, Kept> {
    const kept = held<unknown>(this.#store, WAITING);
    return isObject(kept) ? (kept as Record<string, Kept>) : {};
  }

  #keep(waiting: Record<string, Kept>): void {
    this.#store.setItem(WAITING, JSON.stringify(waiting));
  }
}
