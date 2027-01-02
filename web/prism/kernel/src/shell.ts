// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The kernel document's parts, put together: the session's socket, the
// System Layer and the kernel's forms, and the application in a sandboxed
// frame that reaches the home only by asking it.

import { Bridge, mount } from "./app.ts";
import { Asking } from "./asking.ts";
import { Assets } from "./assets.ts";
import { Bar } from "./bar.ts";
import { fromBase64Url } from "./bytes.ts";
import { LONGEST, lasts } from "./card.ts";
import { SystemLayer } from "./cards.ts";
import type { Guard } from "./guard.ts";
import { Confirmations, type Door, type Handoff, type Link, type Store } from "./confirm.ts";
import { el } from "./dom.ts";
import { RECONNECTS } from "./form.ts";
import { Forms } from "./forms.ts";
import { CATALOG_DIGEST } from "./gen/catalog_digest.ts";
import { AT_WORK, NOT_CONFIRMED, type Outcome, copied } from "./outcome.ts";
import { showOwn } from "./own.ts";
import { type Clock, type Dial, type Posted, type Ready, Sync } from "./sync.ts";
import { aquaFace } from "../../shared/src/aqua.ts";
import { account } from "../../shared/src/names.ts";
import { RUNS } from "../../shared/src/runs.ts";
import { addedBy } from "../../shared/src/setups.ts";
import { type Fault, type FromHost, type Place, type Refused, isObject, isPlace } from "./wire/port.ts";

/** What a door answered, with its status and its headers. */
type Answered = Posted & { status: number; headers: { get(name: string): string | null } };
/** The same once it was read. Of one that takes no more from here now, `after` is in how many seconds it does: none where it was too busy to read what was posted. */
type Said = { ok: boolean; said: unknown; after?: number };

/** What the kernel document has of its browser. */
export interface Browser {
  dial: Dial;
  clock: Clock;
  store: Store;
  /** The address of the account's pages, or "" when the home names none. */
  pages: string;
  leave(url: string): void;
  /** What was put in this page's fragment, by the account's pages or a link to it, read once and cleared. */
  fragment(): string;
  /** Posts the JSON `body` to one of the home's own doors, until `signal` calls it off. Nothing when it was not reached. */
  post(path: string, body: string, with_?: { headers?: Record<string, string>; signal?: AbortSignal }): Promise<Answered | undefined>;
  /** The most bytes of pictures and models this page keeps. */
  room: number;
  /** Writes plain text to the clipboard, within the click that allowed it. */
  copy(text: string): Promise<void>;
  /** Saves `bytes` as a file called `name`. */
  save(name: string, bytes: Blob): void;
  /** What was put in this page's query, read once and cleared: its address becomes the home's own, `/`. */
  query(): URLSearchParams;
  /** The path this page was opened at. */
  page: string;
  /** The session is this page's: its address becomes the home's own, `/`. */
  arrived(): void;
  /** What holds back every answer that gives something to somebody. */
  guard: Guard;
}

/** The path each door is posted to. */
const DOORS = { sign_in: "/auth/sign-in", setup: "/auth/setup", invite: "/auth/invite" };
/** What is said of a link the home itself did not take, each by the reason the home gives for it. An invitation that is used, taken back or run out is refused as an account nobody let in is, and the home says no more than that. */
const DEAD = {
  setup: ["setup_closed", "This setup link no longer works. Ask for a new one."],
  invite: ["not_admitted", "This invitation didn’t work. It was used, cancelled or expired, or this account is blocked here. Ask the person who sent it for a new one."],
} as const;
/** What the bar says while what was signed for is at work, in one word so that nothing under it moves on a narrow page. */
const WORKS = "Working…";
/** What is said where a sign-in did not come to an end for a reason that passes: the link is as good as it was. */
const AGAIN = "That didn’t sign you in. Try again.";
/** Whether `outcome` is the home's own no to a call that was signed for: from where it reads a call on, or before that for being too busy or closing. Not what the kernel says itself: that it could not keep the call, that its answer did not read, or that another window did it. Nor that it may have been done, or that another card is asked for it. */
const isRefused = (outcome: Outcome): boolean =>
  "refusal" in outcome && (outcome.refusal.stage !== "surface" || [UNREAD, CLOSING].includes(outcome.refusal.reason)) && !["uncertain", "confirmation_required"].includes(outcome.refusal.class) && outcome.refusal.reason !== AT_WORK;
/** That a link's page cannot say whether its link is still good: nobody who is not signed in is told what a word is worth. */
const CHECKED = "Whether it still works is checked once you are signed in.";
/** What the page says while nobody is signed in: a title that greets or says what the link is, and never what the key under it says, and what the link does. Whoever comes without a link is told nothing before the key: what only some of them need stands behind one quiet question under it. */
const OPENS: Record<keyof typeof DOORS, readonly [title: string, ...says: string[]]> = {
  setup: ["This is a setup link", `Anyone who signs in with this link becomes an administrator of this CYFR. ${CHECKED}`],
  invite: ["You’re invited", `This link lets one person into this CYFR: the first to sign in with it. ${CHECKED}`, RUNS],
  sign_in: ["Welcome to this CYFR"],
};
/** What each door's key is called. */
const ENTERS: Record<keyof typeof DOORS, string> = { setup: "Set up this CYFR", invite: "Join this CYFR", sign_in: "Sign in" };
/** What only some who come without a link need: who lets people in, and what whoever installed it does, since nobody who is not signed in is told whether it is set up. It stands behind the question, under the key. */
const NEW_HERE: readonly [asks: string, ...says: string[]] = ["Not a member, or just installed it?", "Its administrators invite people. Ask one of them to invite you.", "Just installed it? Open the setup link that cyfr up printed, or make a new one with cyfr setup-link."];
/** What is said of a sign-in that ended by itself, by when that is. */
const ended = (after: string) => `Sign in again to continue. This happens after ${after}, when the passkey is removed from your account, or when you sign this browser out on another device.`;
/** How long a sign-in lasts on a computer that its person said isn't theirs. */
const THERE = "four hours on a computer that isn’t yours, a few minutes after CYFR is closed there";
/** What it says in the place of who is let in here to somebody who was signed in on it: by their own press, or not, and then what it may have been. The home ends a sign-in without a word of why. */
const OUT = {
  pressed: ["You’re signed out", "Sign in again to continue."],
  /** A tab knows only of its own sign-in whether its person said that the computer isn't theirs: another tab of the same sign-in is told of both, which is so for either. */
  ended: ["You were signed out", ended(`14 days, or ${THERE}`)],
  /** On a computer that they said isn't theirs. */
  there: ["You were signed out", ended(THERE)],
} as const;
/** Where the tab keeps which of these it was. */
const WAS = "cyfr.out";
/** Where it keeps that its person said the computer isn't theirs, over the visit to their account's pages and a reload too: as `SAID` until they are in, and from then on by the session that it was said for. What one person said counts for nobody after them, so it goes with that session, and as another link is opened. */
const BORROWED = "cyfr.borrowed";
const SAID = "said";
/** What the kernel's line says until the home has said who is signed in, and where it did not. */
const READING = "Reading who is signed in…";
/** How much room a field that has the focus keeps below the kernel's line, for the ring around it. */
const FOCUS_PX = 6;
const UNSAID = "This CYFR didn’t say who is signed in.";
/** What is said beside an account whose name the home has not read at its registry yet. */
const UNNAMED = ", name not known yet";
/** How soon who is signed in is asked again while the home has not said it whole, and how often after the last of these. */
const SOON_MS = [2_000, 10_000, 60_000];
const AGAIN_MS = 5 * 60_000;
/** What is said while the application is closed for having taken the keyboard from what the kernel asks. */
const TAKEN = "The page behind this took the keyboard, so it was closed. It opens again when you’re done here.";
/** Where the tab keeps which page of the application its person is on, over a visit to the account's pages too. */
const PAGE = "cyfr.page";
/** Where the tab keeps what its person has not sent, beside the session it was written in, over that visit and a reload too. */
const DRAFT = "cyfr.draft";
/** How soon the cards are read again once their stream ended though the session goes on: later each time, up to the last of these, until a stream has stood for so long. */
const CARDS_AGAIN_MS = [1_000, 5_000, 30_000];
const CARDS_STEADY_MS = 60_000;
const TITLE = "CYFR";
/** How often the kernel looks whether the application has the keyboard while its person is asked something. */
const KEYS_MS = 50;
/** What a home refuses for want of a place, before it reads what is posted. */
const UNREAD = "too_many_at_once";
/** What a home that is closing refuses everything new with. */
const CLOSING = "home_closing";
/** Said while the home takes no more from where this page is, which it is asked again. */
const BUSY = "This CYFR is busy. Trying again…";
const STILL_BUSY = "This CYFR is busy. Try again in a moment.";
/** How long this page waits before it asks a busy home again, each time, and how often. */
const BUSY_WAIT_MS = 3_000;
const BUSY_TRIES = 10;
/** How long an application that has loaded may say nothing before it is taken for none, and the most that becomes. */
const SILENT_MS = 3_000;
const MOST_SILENT_MS = 60_000;
const UNREACHED = "This CYFR couldn’t be reached.";
const isLink = (left: Handoff | undefined): left is Link => left?.kind === "setup" || left?.kind === "invite";
/** By which scheme the app is come back to: its own name, as its package has it (`apps/prism/shell/tauri.conf.json`), which a home's image is not built with. */
const APP = "works.cyfr.prism";
/** This page's own release, which the build gives it. */
declare const CYFR_RELEASE: string;
const VERSION = /^(0|[1-9]\d*)(\.(0|[1-9]\d*)){2}(-(0|[1-9]\d*|\d*[a-z-][\da-z-]*)(\.(0|[1-9]\d*|\d*[a-z-][\da-z-]*))*)?$/i;
/** `version` as text that orders as SemVer does: each number after its length, any word after every number, and a release after all that leads up to it. Nothing where it is no version, or longer than one ever is. */
const ordered = (version: unknown) =>
  typeof version === "string" &&
  version.length < 256 &&
  VERSION.test(version) &&
  version
    .replace(/^[^-]+$/, "$&-~")
    .replace("-", ".")
    .split(".")
    .map((part) => (/\D/.test(part) ? "~" : `${part.length}`.padStart(3)) + part)
    .join(" ");
/** Which is the older of this page and a home of another catalog, which has `release`, and what helps. Neither, where that cannot be told. */
function older(release: unknown): string {
  const [home, page] = [ordered(release), ordered(CYFR_RELEASE)];
  if (!home || !page || home === page) return "This page doesn’t match this CYFR. Reload it.";
  return home < page ? "This CYFR is older than this page. Update it." : "This page is older than this CYFR. Reload it.";
}
/** Whether `text` spells 32 bytes, as an invitation's code does. */
const isKey = (text: string) => text.length === 43 && fromBase64Url(text)?.length === 32;

/** Fills the document's body, opens the socket, and resolves to the System Layer. */
export async function boot(browser: Browser): Promise<SystemLayer> {
  const status = el("p", { role: "status" });
  const signOut = el("button", { type: "button" }, "Sign out");
  const security = el("button", { type: "button" }, "Security");
  const signedIn = el("span", { class: "own", hidden: "" }, security, signOut);
  /** The cards its person set aside, counted: pressed, they are asked again. It counts down, so no browser translates it. */
  const aside = browser.guard.button("", () => layer.resume(), { class: "aside", translate: "no", hidden: "" }, "nothing");
  /** What the page says while nobody is signed in, in the middle of it, with the one way on. */
  const outside = el("section", { class: "outside" });
  const on = el("button", { type: "button", class: "approve" });
  /** Said by whoever signs in on a computer that isn't theirs: that sign-in ends with its last page. */
  const borrowed = el("input", { type: "checkbox" });
  const borrows = el("label", { class: "check" }, borrowed, el("span", {}, "This isn’t my computer"));
  const stage = el("main", {}, outside);

  let shown: { hash: string; bridge: Bridge; assets: Assets; tell(message: FromHost, bytes?: ArrayBuffer[]): void; focused(): boolean; focus(): void; spoke(): boolean; unmount(): void } | undefined;
  /** The application's frame was taken down while its person is asked something, and what it asked for is still open. */
  let taken = false;
  /** Where in the application its person is, as the application last said it: the application that is loaded next opens there. */
  let place = ((): Place | undefined => {
    try {
      const held: unknown = JSON.parse(browser.store.getItem(PAGE) ?? "null");
      return isObject(held) && isPlace(held) ? (held as Place) : undefined;
    } catch {
      return undefined;
    }
  })();
  let wanted: string | undefined;
  let cards: number | undefined;
  /** When the cards are read again, or their stream has stood, and how often it ended before that. */
  let turn: unknown;
  let ended = 0;
  let activation = "";
  /** The id of the session this page is of. */
  let own = "";
  /** Whether the home is there. */
  let live = false;
  /** How long the application that is loaded next may say nothing. */
  let silent = SILENT_MS;
  /** What its person has not sent yet, as the application last said it: it is given to the application that is loaded next in this session. */
  let draft = "";
  /** Something was done in the kernel's own page that the application may not show yet. */
  let changed = false;
  /** Which session this is, from 1. What a session began is not finished in the next, nor after it. */
  let session = 1;
  /** A call of an application's that was signed for and then refused by the home, until that application has heard of it: `to` is the frame that was told, which may be gone before it heard. */
  let handed: { from: string; refused: Refused; to?: Bridge } | undefined;
  /** The account that stands on the kernel's line, and how often the home was asked for it. */
  let stands: string | undefined;
  /** What the line says of them now: nothing before it was written first. */
  let said: string | undefined;
  let reading = 0;
  /** When it is asked again, and which time that is, while the home has not said it whole. */
  let again: unknown;
  let soon = 0;
  let signed = "";
  /** What its person signed to publish, until the application that asked for it is on a page: it opens on that entry, which its person left to sign. */
  let published: { entry: string; from: string } | undefined;
  /** Something that was signed for is at work, and whether it is a publication. */
  let working: { publishes: boolean } | undefined;
  /** The card its person signed, once, on the account's pages. */
  let handoff: Extract<Handoff, { kind: "confirm" }> | undefined;
  /** The link this tab kept the word of, until the home says whether somebody is signed in: a tab's storage may come back from a browser's memory with a word that was used since. */
  let waiting: Link | undefined;
  /** The door its button asks. */
  let door: Door = { kind: "sign_in" };
  /** What became of what this page was opened with, said once. */
  let notice = "";
  /** What is said of it to somebody who is not signed in, and to nobody else. */
  let unsigned = "";
  /** How whoever was signed in here came to be so no more, until somebody is again. */
  let out: keyof typeof OUT | undefined;
  /** That the computer isn't its person's, as the tab keeps it. */
  let lent: string | undefined;
  /** Its person pressed *Sign out*. */
  let leaves = false;

  const sync = new Sync(
    browser.dial,
    {
      ready,
      revoke(reason, release) {
        // As another session takes its place, or its page is opened anew, nobody was signed out.
        if (!signedIn.hidden && reason !== "mismatch" && reason !== "session_changed") {
          wasOut(leaves ? "pressed" : lent === own ? "there" : "ended");
          lends();
        }
        leaves = false;
        // The session is over first: nothing it began may load a frame or open a form from here on.
        signedIn.hidden = true;
        unload(reason === "mismatch" ? "catalog_mismatch" : "epoch_over");
        session++;
        handed = published = undefined;
        works();
        reading++;
        for (const timer of [again, turn]) browser.clock.cancel(timer);
        soon = ended = 0;
        whose();
        wanted = undefined;
        // A home of another release is opened anew in the same session: what was written goes on there.
        if (reason === "mismatch") draft = "";
        else holds("");
        place = undefined;
        asking.clear();
        try {
          browser.store.removeItem(PAGE);
        } catch {}
        forms.over();
        confirmations.clear();
        layer.clear(true);
        quiet();
        // The home serves the matching page. Reload once for this kernel's digest.
        if (reason === "mismatch" && browser.store.getItem(reason) !== CATALOG_DIGEST) {
          browser.store.setItem(reason, CATALOG_DIGEST);
          return browser.leave("/");
        }
        if (waiting && reason === "no_session") invited(waiting);
        else {
          // Whoever signed in and was refused is told that, and not to do it again.
          if (unsigned) wasOut();
          stand(reason === "mismatch" ? older(release) : notice || unsigned || undefined);
        }
        notice = unsigned = "";
        waiting = undefined;
        on.focus();
      },
      connected(is) {
        live = is;
        signOut.disabled = !is;
        shown?.assets.connected(is);
        if (!is) shown?.tell(home());
        status.textContent = is ? (working ? WORKS : notice) : RECONNECTS;
        if (working) forms.works({ ...working, lost: !is });
        if (is) notice = unsigned = "";
      },
      post: (path, body, headers) => browser.post(path, body, { headers }),
    },
    browser.clock,
  );
  const confirmations = new Confirmations(sync, browser.store, browser.pages, browser.leave, (card) => layer.anew(card));
  for (const event of ["online", "focus"]) globalThis.addEventListener?.(event, sync.wake);
  // The line is as high as its window is narrow.
  globalThis.addEventListener?.("resize", () => fits());
  const { guard } = browser;
  const forms = new Forms(confirmations, () => layer.open, guard, { alone, shown: () => void (fits(), signedIn.hidden || who()), copy: (text) => copied(browser.copy(text)), changed: () => void ((changed = true), renews()) });
  // Firefox gives a frame no focus while a key is being handled, as the one that answered: it is given once that is over, where nothing has it yet.
  const bar = new Bar(guard, () => layer.open || forms.dialog.open, () => (gives(), browser.clock.after(0, gives)));
  const layer = new SystemLayer({
    settle: (card, verdict) => confirmations.settle(card, verdict),
    removes: ({ device }) => confirmations.call("pairing.remove", { device: device?.key }),
    sign: (card) => confirmations.sign(card),
    isAgain: ({ card }) => confirmations.isAgain(card),
    isFilled: ({ card }) => confirmations.isFilled(card),
    own: ({ card }) => confirmations.holds(card),
    signed: ({ card }) => confirmations.settles(card),
    over: (line) => void (status.textContent = line),
    shown: () => void (fits(), signedIn.hidden || who()),
    later(count, until) {
      // What was set aside is counted in the bar, with when the first of it runs out, where one does: setting a card aside stops no deadline.
      const cards = `${count} ${count === 1 ? "card" : "cards"}`;
      const say = (left?: string) => `${cards}, ${count === 1 ? (left ?? "out of time") : left ? `one ${left}` : "one out of time"}`;
      const says = until === undefined ? `${cards} waiting` : say(lasts(until));
      aside.hidden = count === 0;
      // It is as wide as the widest it says of its time: what stands beside it and beneath it stays where it is.
      aside.setAttribute("data-room", until === undefined ? "" : [say(), ...LONGEST.map(say)].join("\n"));
      if (aside.textContent !== says) aside.textContent = says;
    },
    state(open, waiting) {
      shown?.tell({ t: "sys_state", open, waiting });
      if (open) return;
      // What a card stood over is uncovered: a click meant for the card is none of its.
      guard.arm();
      load();
    },
    guard,
  });

  /** Keeps the word of `link` until it is known whether somebody is signed in. */
  function wait(link: Link): void {
    waiting = link;
    confirmations.keep(link);
  }

  /** The door a link opened stands alone, where there is an account to sign in with, until its person presses it. */
  function invited(link: Link): SystemLayer {
    door = link;
    confirmations.keep(link);
    return stand(browser.pages ? "" : undefined);
  }

  /** Sign-in stands alone, where there is an account to sign in with, beside `said` or what there is to do. */
  function stand(said?: string): SystemLayer {
    status.textContent = said ?? (browser.pages ? "Sign in to open this CYFR." : "This CYFR has no account service to sign in with.");
    // The page says in the middle of it what stands there, and has the one way on: Aqua's face, a title, what the link does or where its person signs in, what they may say of the computer, and the key.
    const opens = browser.pages === "" ? undefined : out && door.kind === "sign_in" ? OUT[out] : OPENS[door.kind];
    const [title = "", ...all]: readonly string[] = opens ?? [];
    // What the home's own refusal tells already is not told twice.
    const says = all.filter((one) => !said?.includes(one));
    const [asks, ...needs] = NEW_HERE;
    // Who comes without a link and is new is told what to do behind one quiet question: most who come here are neither.
    const fewer = door.kind === "sign_in" ? [el("details", { class: "more" }, el("summary", {}, asks), ...needs.filter((one) => !said?.includes(one)).map((one) => el("p", {}, one)))] : [];
    outside.replaceChildren(...(opens ? [el("div", { class: "mark", "aria-hidden": "true" }, el("div", { class: "bust" }, aquaFace("whole"))), el("h2", {}, title), ...says.map((one) => el("p", {}, one)), el("p", {}, `You sign in with your account at ${new URL(browser.pages).host} and come back here.`), ...(door.kind === "setup" ? [] : [borrows]), on, ...fewer] : []));
    on.textContent = ENTERS[door.kind];
    return layer;
  }

  /**
   * Says above every card and form which CYFR asks, and of which account,
   * in the kernel's own words: whoever is signed in under another account
   * than they think, or at another CYFR, sees it there. The CYFR is said by
   * this page's whole origin. The account is said as the home says it now:
   * by a short end of its id, always, and by the name it holds at its
   * registry, where the home knows one. Until it stands there nothing is
   * approved and nothing is sent, and what waits for the guard waits anew
   * as it comes to stand or changes.
   */
  function whose(now?: { account: string } | typeof READING | typeof UNSAID): void {
    const account = isObject(now) ? now.account : undefined;
    const says = account ?? (typeof now === "string" ? now : "");
    // What stands there already is left as it is: a card that is being answered is not drawn in again for nothing.
    if (said === says) return;
    said = says;
    for (const { dialog, whose: said } of [layer, forms]) {
      const row = el("div", { class: "who" }, says, ...(now === UNSAID ? [" ", guard.button("Try again", () => void who(), {}, "nothing")] : []));
      // The button that asked again goes with what it stood in: the focus it had stays in its dialog.
      const focused = said.contains(document.activeElement);
      said.replaceChildren(el("div", {}, location.origin), " ", row);
      if (focused) dialog.focus({ preventScroll: true });
    }
    fits();
    bar.sure(account !== undefined);
    if (account === stands) return;
    stands = account;
    guard.sure(account !== undefined);
  }

  /** Keeps what gets the focus in a dialog out from under the line, which stays at its top: a field that is scrolled to stands below it, with room for the ring around it. */
  function fits(): void {
    for (const { dialog, whose: line } of [layer, forms]) dialog.style.scrollPaddingTop = `${(line.offsetHeight || 0) + FOCUS_PX}px`;
  }

  /** The account of the session there is, once its home said it. */
  let whoseSession: { session: typeof session; account: string } | undefined;
  /**
   * Asks the home who is signed in: whose the session is, until it has said,
   * and the name they hold. Only the newest asking of the session there is
   * counts. Where the home did not say, or does not know their name yet, as
   * of somebody who has only just come in, it is asked again in a while:
   * sooner at first.
   */
  async function who(): Promise<void> {
    const [mine, began] = [++reading, session];
    browser.clock.cancel(again);
    if (stands === undefined) whose(READING);
    // Whose it is, is said by their account, as every host of theirs says it: the home tells that to its host alone, and once a session is enough.
    const isTold = whoseSession?.session === began;
    const [me, said] = await Promise.all([confirmations.call("athanor.get", {}), isTold ? undefined : confirmations.call("session.whose", {})]);
    if (mine !== reading || began !== session) return;
    const told = said !== undefined && "ok" in said && isObject(said.ok) && isObject(said.ok.whose) ? said.ok.whose.account : undefined;
    if (typeof told === "string") whoseSession = { session: began, account: told };
    // The account is the session's to say, and the name alone is the other answer's: without that one the name is not known yet.
    const own = whoseSession?.session === began ? whoseSession.account : undefined;
    const { name, name_read: isRead } = "ok" in me && isObject(me.ok) && isObject(me.ok.athanor) ? me.ok.athanor : ({} as Record<string, unknown>);
    const isNamed = typeof name === "string";
    whose(own === undefined ? UNSAID : { account: `${account(own, isNamed ? name : undefined)}${isNamed || isRead === true ? "" : UNNAMED}` });
    if (own !== undefined && (isNamed || isRead === true)) return void (soon = 0);
    again = browser.clock.after(SOON_MS[soon++] ?? AGAIN_MS, () => void who());
  }

  /**
   * Hands the refused call there is to the application it came from, once
   * nothing of the kernel's own is open over it: an application that takes
   * the focus under a dialog is taken down, and would have the call no
   * more. It is kept until a frame of that application has heard of it and
   * spoken since, and no longer. Another application is told nothing of it.
   */
  function hand(): void {
    if (!handed || !shown || asking.dialog) return;
    if (shown.hash !== handed.from) return void (handed = undefined);
    if (handed.to === shown.bridge) return;
    shown.tell({ ...home(), refused: handed.refused });
    handed.to = shown.bridge;
    if (shown.spoke()) handed = undefined;
  }

  /** Tells the application, once nothing of the kernel's own is open over it, that something was done there: what it shows may be of before. What was still on its way as the last page closed is told as it is done. */
  function renews(): void {
    if (!changed || !shown || asking.dialog) return;
    changed = false;
    shown.tell({ ...home(), signed: true });
  }

  /** Holds what its person has not sent, in the tab too, for this session alone. One the tab has no room for leaves none that is older. */
  function holds(said: string): void {
    draft = said;
    try {
      browser.store.removeItem(DRAFT);
      if (said) browser.store.setItem(DRAFT, JSON.stringify({ session_id: own, draft: said }));
    } catch {}
  }

  /** What the tab holds that was not sent in the session `id`. What it holds of another is dropped. */
  function unsent(id: string): string {
    try {
      const kept: unknown = JSON.parse(browser.store.getItem(DRAFT) ?? "null");
      if (isObject(kept) && kept.session_id === id && typeof kept.draft === "string") return kept.draft;
      browser.store.removeItem(DRAFT);
    } catch {}
    return "";
  }

  /** Keeps how whoever was signed in came to be so no more, over a reload too, or nothing of it. */
  function wasOut(how?: keyof typeof OUT): void {
    out = how;
    try {
      if (how) browser.store.setItem(WAS, how);
      else browser.store.removeItem(WAS);
    } catch {}
  }

  /** Keeps of the computer that it was `said` not to be its person's, or for which session, or nothing of it. */
  function lends(said?: string): void {
    lent = said;
    borrowed.checked = said === SAID;
    try {
      if (said) browser.store.setItem(BORROWED, said);
      else browser.store.removeItem(BORROWED);
    } catch {}
  }

  function ready(told: Ready): void {
    wasOut();
    if (lent === SAID) lends(told.session_id);
    outside.replaceChildren();
    signedIn.hidden = false;
    // Whoever is in needs no link.
    if (waiting) confirmations.returned();
    waiting = undefined;
    browser.arrived();
    confirmations.session(told.session_id);
    void who();
    // The page is of this session from here on, and goes on with what was written in it.
    if (own !== told.session_id) draft = unsent(told.session_id);
    // Another activation is another run of the home, whose streams have ended by now.
    [activation, own] = [told.activation, told.session_id];
    shown?.tell(home());
    watch();
    if (/^[A-Za-z0-9_-]{1,64}$/.test(told.app)) wanted = told.app;
    if (handoff) published = confirmations.publishes(handoff.card);
    load();
    if (handoff) {
      const { card, revision } = handoff;
      const began = session;
      handoff = undefined;
      if (confirmations.holds(card)) works({ publishes: confirmations.publishes(card) !== undefined });
      void confirmations.signed(card, revision, signed).then(({ asked, title, from, outcome }) => {
        if (began !== session) return;
        works();
        /** The program that one press added, for the application to go on with: its window says by itself that it is there, and no notice lies over that. One that its person filled in is theirs to go on with. */
        const program = !("refusal" in outcome) && asked?.op === "program.create" && addedBy(asked.args) && from === shown?.hash ? String(asked.args.program) : undefined;
        if ("refusal" in outcome) {
          // What the home refused once it was signed for is the application's to fill in again, where it asked for it: the call goes back to it, once.
          if (asked && from !== undefined && isRefused(outcome)) handed = { from, refused: { op: asked.op, args: asked.args, why: outcome.refusal.message } };
        } else if (asked) {
          // It is done, and may have changed what the application read as it was loaded meanwhile, whoever asked for it.
          shown?.tell({ ...home(), signed: true, ...(program !== undefined && { program }) });
        }
        if (program === undefined) forms.done(asked, outcome, title);
        forms.rests();
        hand();
        layer.raise();
      });
    }
  }

  /** Has the bar say whether what was signed for is at work. While it is, the kernel's word of it stands over the page, and its person begins nothing else. */
  function works(is?: { publishes: boolean }): void {
    working = is;
    if (is) {
      status.textContent = WORKS;
      forms.works({ ...is, lost: false });
    } else if (status.textContent === WORKS) status.textContent = "";
  }

  /** Reads the cards that wait, on the lane that needs no credit. */
  function watch(): void {
    if (cards !== undefined) return;
    browser.clock.cancel(turn);
    turn = browser.clock.after(CARDS_STEADY_MS, () => void (ended = 0));
    confirmations.hearing();
    cards = sync.sub("system.cards", {}, {
      ev(_seq, item) {
        const card = layer.take(item);
        if (card) confirmations.heard(card);
      },
      end(reason) {
        cards = undefined;
        layer.clear();
        confirmations.unheard();
        // Past what the home replays, or of another run of it: read what waits now, from the start.
        if (reason === "gap" || reason === "activation_changed") return watch();
        // It ended for something at the home that passes. While the session goes on a card that comes is asked: the cards are read again in a while.
        browser.clock.cancel(turn);
        if (!signedIn.hidden) turn = browser.clock.after(CARDS_AGAIN_MS[ended++] ?? CARDS_AGAIN_MS.at(-1)!, watch);
      },
    });
  }

  /** The home of this page, as the application is told it. */
  const home = (): FromHost & { t: "home" } => ({ t: "home", home: { origin: location.origin, name: new URL(location.origin).host, epoch: session, activation, state: live ? "live" : "lost" } });

  /** Takes the application's frame down, with what it could catch keys by, until its person is done with what the kernel asks: with no page there is nobody to listen. What it asked stays asked. */
  function alone(): void {
    if (taken || !shown) return;
    taken = true;
    shown.unmount();
  }

  /**
   * What is typed while a card or a form of the kernel's is open is typed
   * to the kernel alone. No browser keeps a frame that its person has
   * pressed in from taking the focus by a script, drawn or not. So the
   * application is taken down the moment it takes the focus under a dialog:
   * the page losing the focus while its window keeps it, with nothing of
   * the dialog having it any more, is that moment, since nothing else in
   * the page can take it from a modal dialog, and it is so whoever has the
   * focus a moment later. The dialog says what
   * happened, and the application is loaded anew once its person is done.
   * Answers whether it was taken down.
   */
  function taking(lost: boolean): boolean {
    if (!asking.dialog || taken || !shown || !(lost ? document.hasFocus() : shown.focused())) return false;
    alone();
    for (const said of [layer.notice, forms.notice]) [said.textContent, said.hidden] = [TAKEN, false];
    return true;
  }
  /**
   * Gives the application the focus where nothing has it and nothing of the
   * kernel's is open: what it shows is before its person's eyes, and what
   * they type is for it. What waited to be said until then comes first. One
   * that has not spoken yet is given none, and has it as it first speaks: its
   * frame may hold no document of its own yet, and a browser that draws a
   * frame in a process of its own does not always pass on to the document
   * that comes what the frame was given before. The page then says that the
   * frame has the focus, and what is typed goes to nobody.
   */
  function gives(): void {
    forms.frees();
    if (!asking.dialog && shown?.spoke() && (document.activeElement ?? document.body) === document.body) shown.focus();
  }

  /** Holds where its person is, in the tab too: it is where they come back to from the account's pages. */
  function keep(said: Place): void {
    [place, published] = [said, undefined];
    try {
      browser.store.setItem(PAGE, JSON.stringify(said));
    } catch {}
  }

  /** The tab's title stands where anyone sees it who looks at the browser: it says that something is unread, and nothing of it. */
  function titled(unread: boolean): void {
    document.title = unread ? `• ${TITLE}` : TITLE;
  }

  /** Says no longer, in either dialog, that the application was closed for taking the keyboard. */
  const quiet = () => {
    for (const said of [layer.notice, forms.notice]) [said.textContent, said.hidden] = ["", true];
  };

  /** Loads the application the home names, unless its person is asked or fills in something over the one shown. While the home is not there, nothing is asked of it: neither this nor a sign-out. */
  function load(): void {
    if (!layer.open && !forms.dialog.open) {
      // Its person is done with what they were asked: nothing says any longer that the application took the keyboard, what it had open is over with it, and it is loaded anew.
      quiet();
      if (taken) unload("epoch_over");
    }
    // One that another is loaded in the place of now hears of nothing more.
    if (wanted === shown?.hash) hand();
    if (!live || signedIn.hidden || !wanted || wanted === shown?.hash || layer.open || forms.dialog.open) return;
    unload("epoch_over");
    // What was read for one application is given to no other.
    const assets = new Assets((body, signal) => browser.post("/api/v2/call/canvas.asset", body, { signal }), browser.clock, browser.room);
    const bridge = new Bridge({ sync, calls: confirmations, forms, bar, assets, host: browser, tell: (...said) => shown?.tell(...said), draft: holds, page: keep, cards: () => layer.resume(), unread: titled, app: wanted });
    let spoke = false;
    const heard = (data: unknown) => {
      if (!spoke && status.textContent === BUSY) status.textContent = "";
      const first = !spoke;
      [spoke, silent] = [true, SILENT_MS];
      if (first) gives();
      // It is there to have heard what it was handed.
      if (handed?.to === bridge) handed = undefined;
      bridge.heard(data);
    };
    // A home that is busy refuses a file of the application's, and the frame is left with nothing that could say so.
    const came = () =>
      browser.clock.after(silent, () => {
        if (spoke || shown?.bridge !== bridge) return;
        silent = Math.min(silent * 2, MOST_SILENT_MS);
        status.textContent = BUSY;
        unload("epoch_over");
        load();
      });
    shown = { hash: wanted, bridge, assets, spoke: () => spoke, ...mount(stage, wanted, heard, came) };
    // It reads all it shows after what was done before it was there.
    changed = false;
    bridge.raise(session);
    bridge.enable();
    assets.connected(true);
    // Its home is the first thing it hears, with what the kernel held for it, and how many cards wait: those that were set aside are among them.
    shown.tell({ ...home(), bar: true, ...(draft ? { draft } : {}), ...place, ...(place?.page === "entries" && published?.from === wanted ? { entry: published.entry } : {}) });
    shown.tell({ t: "sys_state", open: false, waiting: layer.waiting });
    hand();
  }

  /** Ends the application there is, and answers what it asked with `why` it is over. */
  function unload(why: Fault): void {
    taken = false;
    shown?.bridge.shut(why);
    shown?.bridge.over();
    shown?.assets.connected(false);
    shown?.unmount();
    shown = undefined;
    titled(false);
  }

  /** Posts to a door of the home's, and again while it is too busy to read what is posted: nothing was done, and nothing is spent. Whatever else it refuses it may have read, and what is good once is spent by it. */
  async function post(path: string, body: object): Promise<Said | undefined> {
    const stood = status.textContent;
    for (let tries = 1; ; tries++) {
      const answer = await browser.post(path, JSON.stringify(body));
      const said = await answer?.json().catch(() => undefined);
      const unread = answer?.status === 429 && isObject(said) && said.reason === UNREAD;
      if (!unread || tries === BUSY_TRIES) {
        if (status.textContent === BUSY) status.textContent = stood;
        if (!answer) return undefined;
        const after = unread ? 0 : Number(answer.headers.get("retry-after")) || 60;
        return { ok: answer.ok, said, ...(answer.status === 429 ? { after } : {}) };
      }
      status.textContent = BUSY;
      await new Promise<void>((done) => browser.clock.after(BUSY_WAIT_MS, done));
    }
  }
  /** What is said where the home takes no more from here for `after` seconds. The button waits as long. */
  function later(after: number): string {
    if (after === 0) return STILL_BUSY;
    const said = `Too many tries. Try again in ${after} second${after === 1 ? "" : "s"}.`;
    on.disabled = true;
    browser.clock.after(after * 1_000, () => {
      on.disabled = false;
      if (status.textContent === said) status.textContent = "";
    });
    return said;
  }
  // Each door is asked for what to sign, and later handed what was signed.
  /** Asks the door there is for what the account's pages sign, and leaves for them with it. */
  const enter = async () => {
    // The home keeps that with what it asks to have signed, so nothing of it goes to the account's pages. Whoever sets a CYFR up is asked nothing of the kind.
    const answer = await post(DOORS[door.kind], door.kind !== "setup" && borrowed.checked ? { borrowed: true } : {});
    const challenge = answer?.ok ? answer.said : undefined;
    if (isObject(challenge) && typeof challenge.request === "string") confirmations.leave(door, challenge.request);
    else if (answer?.after !== undefined) status.textContent = later(answer.after);
    // Nothing of a link is judged here: its word goes to the home with what is signed. So whatever the home answers now passes, and the same button is pressed again.
    else status.textContent = answer ? AGAIN : UNREACHED;
  };
  on.addEventListener("click", enter);
  borrowed.addEventListener("change", () => lends(borrowed.checked ? SAID : undefined));

  security.addEventListener("click", () => {
    const began = session;
    void showOwn(forms, () => began === session && !layer.open && !forms.dialog.open);
  });
  // Asked at a door, and not over the socket: the answer takes the session's cookie away, and the socket is told the session is over.
  // It names the session this page is of, and is asked once for each press: the browser may have another's cookie by then.
  signOut.addEventListener("click", async () => {
    leaves = true;
    if ((await browser.post("/api/v2/call/session.end", JSON.stringify({ session: own })))?.ok) return;
    leaves = false;
    status.textContent = "You are still signed in. This CYFR couldn’t be reached.";
  });

  // What waited for a form to close is loaded once it has.
  forms.dialog.addEventListener("close", () => (load(), renews()));
  // A card closes after the application was told how the cards stand: what waits to be handed over is, once the last of the kernel's dialogs is closed, whichever it was.
  layer.dialog.addEventListener("close", () => (hand(), renews()));
  const asking = new Asking(guard, [layer.dialog, forms.dialog], () => (bar.asks ? bar.element : undefined), gives);
  // The page is told as it loses the focus, and decides then. The focus is given back a moment later, when every browser lets it be. A frame that had the focus before its person was asked tells nothing, so the kernel looks as well.
  globalThis.addEventListener?.("blur", (event) => {
    // What takes the focus while nothing is asked may have it: a browser gives it back to the application as a dialog closes, and so does the kernel. That is not looked at again under the dialog that opens next.
    const dialog = asking.dialog;
    if (event.target !== globalThis || !dialog) return;
    // A frame that takes the focus takes it from what had it in the dialog: the page then says the frame has it, or nothing. Where the dialog's own control still has it, another window took the focus, and may give it back before the next look: that is no doing of the application's.
    if (dialog.contains(document.activeElement)) return;
    const seen = taking(true);
    // Not every browser says in the event that its window kept the focus: where it says no, it is asked once more a moment later. That is asked only where something of the dialog had the focus and has it no more. Where nothing of it had it, the page reads the same after another window as after a frame, so the event's own word decides, and the look that follows.
    const had = asking.within;
    browser.clock.after(0, () => void ((seen || (had && taking(true))) && asking.back()));
  });
  const looks = () => {
    if (taking(false)) asking.back();
    // The guard's time passes by itself, and so does a card's.
    layer.passes();
    asking.looks();
    browser.clock.after(KEYS_MS, looks);
  };
  looks();
  whose();
  const header = el("header", {}, el("strong", {}, "CYFR"), status, signedIn, bar.element, aside);
  // A press of the pointer on the line leaves the keyboard where it is: what it opens gives that back as it closes. What the bar asks may be marked, and copied.
  header.addEventListener("mousedown", (event) => void (bar.element.contains(event.target as Node) || event.preventDefault()));
  new MutationObserver(() => asking.moves()).observe(header, { subtree: true, childList: true, attributes: true, attributeFilter: ["hidden"] });
  document.body.append(header, stage, forms.dialog, layer.dialog);
  const left = confirmations.returned();
  try {
    const was = browser.store.getItem(WAS);
    if (was === "pressed" || was === "ended" || was === "there") out = was;
    const said = browser.store.getItem(BORROWED);
    if (said) lends(said);
  } catch {}
  const { page } = browser;
  if (page === "/setup" || page === "/invite") {
    // Each is opened by a link with one word in it, used once. Whatever this tab had left for is dropped, so the
    // word goes to no other door, and one that is refused opens no older session. Nor is what the tab kept of
    // whoever was here before kept for whoever the word lets in.
    const word = browser.fragment();
    const isOne = page === "/setup" ? /^[0-9a-f]{64}$/.test(word) : isKey(word);
    if (isOne) {
      confirmations.clear();
      holds("");
      lends();
      return invited(page === "/setup" ? { kind: "setup", token: word } : { kind: "invite", code: word });
    }
    if (word !== "") notice = "This link doesn’t work.";
    else if (isLink(left) && `/${left.kind}` === page) wait(left);
    else unsigned = "This link doesn’t work.";
  } else if (page === "/auth/oauth/callback") {
    // Back from another service, which its person let this CYFR into. How `state` begins says who asked, and this page reads nothing else of it.
    const query = browser.query();
    const [state, code] = [query.get("state") ?? "", query.get("code")];
    const asked = isKey(state.slice(2)) && code ? state.slice(0, 2) : "";
    if (asked === "n." && code) {
      // The app asked, and only it can finish: a browser opens it once this is pressed, and nobody need be signed in here.
      status.textContent = "Go back to the CYFR app to finish.";
      stage.append(el("a", { href: `${APP}:/oauth?state=${state}&code=${encodeURIComponent(code)}` }, "Return to the CYFR app"));
      return layer;
    }
    const answer = asked === "b." ? await post(page, { state, code }) : { ok: false, said: { class: "not_found", reason: "asked_by_nobody" } };
    // It may be connected where the home's answer was lost, or is no word of the home's: only what it refused is known not to be.
    const isKnown = isObject(answer?.said) && typeof answer.said.reason === "string" && typeof answer.said.class === "string" && answer.said.class !== "uncertain";
    if (!answer?.ok) notice = isKnown ? "That account wasn’t connected." : NOT_CONFIRMED.join(". ");
  } else if (page === "/login" && left) {
    // Back from the account's pages, which lead here and nowhere else: what they signed is in the fragment, and
    // only this page reads it, and only when it left for them.
    signed = browser.fragment();
    if (signed === "") {
      // Nothing is signed, as when getting a name took longer than a request lasts.
      if (isLink(left)) wait(left);
    } else if (left.kind === "confirm") handoff = left;
    else {
      const { kind, ...word } = left;
      const answer = await post(DOORS[kind], { signed, ...word });
      const { reason, message } = answer?.ok !== true && isObject(answer?.said) ? answer.said : {};
      const why = typeof message === "string" ? message : "";
      if (isLink(left) && !answer?.ok) {
        // Whoever was removed from this CYFR is told that and not of the link, which was good. A link that is refused opens no older session.
        if (reason === "removed" && why) return stand(why);
        // What the home itself says of the link is the end of it, and is told as what it is, with what to do about it.
        if (reason === DEAD[left.kind][0]) return stand(DEAD[left.kind][1]);
        // Anything else passes: a home that was not reached or is busy, a signature whose time ran out, an answer that was lost. The link is as good as it was, for a new signature.
        invited(left);
        return stand(!answer ? UNREACHED : answer.after !== undefined ? later(answer.after) : why || AGAIN);
      }
      if (answer?.after !== undefined) notice = later(answer.after);
      unsigned = why;
    }
  }
  sync.start();
  return layer;
}
