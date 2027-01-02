// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The system port: what the desktop app's host tells its system document,
// and what that answers. `prism_host::system::port` is the host's side, and
// contracts/vectors/system_port.json holds both.

import type { Card, Fact, Verdict } from "../card.ts";
import type { Outcome } from "../outcome.ts";
import type { Rejection } from "../../../shared/src/port.ts";

/** Whose account it is. How that is said is `account()`'s, of what both rings share. */
export type AccountFace = { id: string; name?: string };
/** Which home asks, by the host's own record of it. */
export type HomeFace = { name: string; origin: string; account: AccountFace };
/** One presentation, answered by its token once. It is of no home where it is the app's own. `rests` where its person may be typing for a prompt of the system's that is gone. */
export type Showing = { token: string; seq: number; home: HomeFace | null; rests?: true };

/** What came of it that a person was to let this device in by their passkey: their account's page is open for that, `instead` where the system had no passkey to give, they pressed for it and the home has not said yet what they sign, they signed it and their account's record is read or the home has not answered yet, `held_up` where that record cannot be had yet, what they signed does not hold by that record and the home was told nothing of it (`failed`), the system opened no browser, what they are to sign was out of time as the home said it, they did not in time, they used a passkey of another account, or the home did not take what they signed and says why. */
export type Passkey = { opened: { instead?: true } } | { pressed: object } | { signed: { held_up?: true } } | { failed: { why: Unheld } } | { no_browser: object } | { clock: object } | { over: object } | { other_account: object } | { refused: { says: string } };

/** What there is to say of a home beside how it is connected: by its name, with the home's own words where it has any, and with the code of this device's key where its person finds the device by it there. `unplaced` where nobody answers by its link, which may be for not knowing it, and `unusable` where the home said that it let this device in before anybody said who they are: its answer is used for nothing. A home that `waits` says `removed` where it had let this device in and does so no more. */
export type Note = { waits: { says: string; code: string; removed?: true; passkey?: Passkey } } | { refused: { says: string; code: string } } | { ended: { code: string } } | { [name in "later" | "elsewhere"]?: { says: string } } | { [name in "unreached" | "unplaced" | "unrelayed" | "not_this_time" | "untrusted" | "another" | "no_home" | "unusable" | "other_directory" | "app_older" | "home_older" | "unlike" | "stopped"]?: object };

/** One home in the list of a person's own. It has no `state` before it is gone to: whoever signs in to an account that this app was not of sees the list first. `home` names it in this app, and `origin` is where it is shown to be. `by_link` where it has no address but the name that its private link gives it, which no browser has the way of. */
export type HomeRow = { home: string; name: string; origin: string; by_link?: true; state?: "live" | "lost" | "locked" | "key_locked" | "mismatch" | "signed_out"; note?: Note; waiting: number; new?: true; shown: boolean };

/** What the system asks a passkey for, where that lets this computer in at a home: `origin` is the address that is signed, `code` the one of this device's key, and `removed` that its person had removed it there. */
export type LetsIn = { home: string; name: string; origin: string; by_link?: true; code: string; removed?: true };
/** Whose passkey signed in a browser for this computer, and for which home: `accounts` is the host of the account service, `origin` the address that was signed, and `code` the one of this device's key. Nothing is done by it before they have said that it is theirs. */
export type Computer = { account: AccountFace; accounts: string; home: string; name: string; origin: string; by_link?: true; code: string };
/** Why what a passkey signed does not hold by its account's record: the account does not list that passkey, the record could not be trusted, it is of a later release than this app, or that passkey is of no account, as one of an account that was not finished. */
export type Unheld = "unknown_passkey" | "not_trusted" | "account_newer" | "no_such_account" | "window_failed";

/** The terms of the account service as they are now: their `version`, what they are called, and their `text` in Markdown. */
export type Terms = { version: string; title: string; text: string };
/** What holds the making of an account up, and is tried again by itself: the account service does not answer, was asked too often and says `until` when, takes nobody new, has no room, or this computer's disk has none. */
export type Trouble = { unreached: object } | { too_often: { until?: number } } | { closed: object } | { full: object } | { disk: object };
/** An account that is made in the app, step by step. `accounts` is the host of the account service, and `name` the one its person chose, without its @. */
export type Making = { page: "making"; accounts: string } & (
  /** They choose a name: `name` is what they chose before, `terms` are none while they are fetched. */
  | { step: "name"; name?: string; terms?: Terms; trouble?: Trouble }
  /** The system asks for a passkey, in a window over this page: to make one, or as they finish it later to accept the terms or to have the name. */
  | { step: "passkey"; name: string; what: "new" | "terms" | "name" }
  /** The recovery code as it is spelled: none while it is covered, after a lock. `copied` says that it is on the clipboard. */
  | { step: "code"; name: string; code?: string; copied?: true }
  | { step: "saved"; name: string }
  | { step: "working"; name: string; trouble?: Trouble }
  /** The name is somebody else's by now, or one that nobody gets. */
  | { step: "another"; name: string; why: "taken" | "reserved" }
  /** There are newer terms than were accepted. */
  | { step: "terms"; name: string; terms: Terms }
  /** It was begun here and not finished: how often the passkey is asked, and why the last try came to nothing. */
  | { step: "finish"; name: string; touches: 1 | 2; why?: "unknown_passkey" | "no_passkey" | "window_failed" | "unreached" | "too_often" }
  | { step: "failed"; name: string; why: "no_key" | "no_window" | "unfit" | "clock" | "refused" }
);

/** Why a sign-in ended without one. */
export type Failure = "not_answered" | "expired" | "unknown_passkey" | "held_up" | "not_trusted" | "account_newer" | "no_such_account" | "window_failed" | "no_key" | "key_locked" | "lock_unwatched" | "key_unopened" | "unread" | "no_browser";

/** The kernel's own forms, by the names the host has for them. */
export type FormName = "secret" | "pair" | "share" | "security";

/** Why a presentation closed. */
export type Why = "answered" | "settled_elsewhere" | "withdrawn" | "expired" | "revoked" | "replaced";

/** What the host says of something that is over, which is only read: that a card its person was looking at is, by what it was called, why its home ended it, what it was answered and where, and what is so still, that an answer came too late for one, that one went with its home, that what was signed for was not done, that what came back from a provider's page is of no connection that is open here, or that a sign-in came back which this app did not ask for. */
export type Notice =
  | ({ notice: "card"; title: string; why: Exclude<Why, "answered" | "revoked" | "replaced"> } & Pick<Card, "verdict" | "answered_on" | "undone">)
  /** An answer came to a card that was over by then: `says` is what its home said became of it, in the home's own words. */
  | { notice: "late"; title: string; says: string }
  /** The home of the card went out of reach while the system asked whether its person is there. `again` where the card is asked again once it is back. */
  | { notice: "lost"; title: string; again: boolean }
  /** What was signed for came to nothing, or nobody knows what it came to, and whoever had asked for it is gone. */
  | { notice: "undone"; title: string; refusal: Rejection }
  | { notice: "not_finished" }
  | { notice: "not_confirmed" }
  | { notice: "not_kept"; browser?: true }
  /** `accounts` is the host of the account service. */
  | { notice: "unasked"; accounts: string }
  /** The app is this release since this start, and was an older one before. */
  | { notice: "updated"; version: string };

/** What stands in the surface: the app's own pages, each with what the host knows for it; a form of the kernel's; that what was signed for is at work; and what the host says of something that is over. */
export type HostPage =
  /** `accounts` is the host of the account service, `entry` the credential whose secret is replaced or `service` the one a key is typed for, by the name the host knows it by, and `done` what a call came to that its person signed for: the form says that first. */
  | { page: "form"; form: FormName; accounts: string; entry?: string; service?: string; done?: { op: string; args: Record<string, unknown>; title?: string } & Outcome }
  /** `later` where the home cannot do it just now, and is asked again. */
  | { page: "works"; later?: true }
  /** Something is written in threads of `homes`, by their names, and not sent. It is gone once its person is `leaving`. */
  | { page: "unsent"; leaving: "quit" | "newer"; homes: string[] }
  /** Its person signs out, and says whether what is kept of theirs here goes too: `others` where CYFRs of another account are kept as well. What they wrote in threads of `unsent`, by their names, is gone either way. They are signed out by themselves at `deadline`, in milliseconds since 1970, where there is one, and nothing is removed by that. */
  | { page: "sign_out"; unsent: string[]; others?: true; deadline?: number }
  /** The app goes on once its window is closed, and is `seen` there: in a Mac's Dock, beside the clock of Windows, in the panel of a Linux desktop, or nowhere. */
  | { page: "stays"; seen: "dock" | "clock" | "panel" | "nowhere" }
  | ({ page: "notice" } & Notice)
  /** A newer release of the app: `this` and `newer` are the two versions, `older` the CYFRs of an older release than the newer one and `unknown` those that have not said theirs, `unsent` those something is written for that is not sent and goes as the app starts anew, each by its name, and `why` what came of it before. */
  | { page: "update"; step: "asks"; this: string; newer: string; older: string[]; unknown: string[]; unsent: string[]; why: string | null; notes: string }
  | { page: "update"; step: "fetching" | "installing"; newer: string }
  /** The system installs it, by this command of its person's, which is on the clipboard where they had it `copied`. */
  | { page: "update"; step: "fetched"; newer: string; command: string; copied?: true }
  /** `offered` is a link that was pressed elsewhere, which stands in the field and is sent by nobody but its person. `adding` is the home that is gone to from this page, where there is one, with what came of the last try: nothing while there is nothing to say of it yet, and no home before it is known where a link leads. `origin` is where it has this computer wait, where that is another address of its than `home`. `invited` where an invitation goes with what was given. With `passkey` the system asks for the passkey itself, and the browser is the other way. `confirms` is what it asks for now: the page is of that alone. `first` where this computer knows nobody: the home that its person gives is the one their passkey says who they are at. `computer` is what a browser brought for an account that is not here yet, which waits for its person's word. `elsewhere` where the system had no passkey to give for the home that is gone to: the page asks where theirs is, and is of that alone. `named` for as long as the page stands that whoever has their name since just now adds a home on. */
  | { page: "homes"; homes: HomeRow[]; account?: AccountFace; first?: true; adds?: true; elsewhere?: true; named?: true; computer?: Computer; adding?: { home?: string; name?: string; origin?: string; by_link?: true; invited?: true; note?: Note }; offered?: string; passkey?: true; confirms?: LetsIn }
  /** It names nobody, whoever was signed in last. `first` where the key that signs in leads to the page that asks for a home, and opens no browser. `yours` is the name of the account that was made here, whose person is not in by it yet. `left` is how they left just now, and whether everything was removed then. `offered` says that a link was pressed elsewhere, which is kept until they are signed in. With `passkey` the system asks for the passkey itself, and the browser is the other way. */
  | { page: "sign_in"; step: "start"; accounts: string; first?: true; passkey?: true; yours?: string; offered?: true; left?: "signed_out" | "removed" }
  | { page: "sign_in"; step: "passkey"; accounts: string }
  | { page: "sign_in"; step: "waiting"; accounts: string }
  /** The system had no passkey to give: its person says where theirs is. */
  | { page: "sign_in"; step: "elsewhere"; accounts: string }
  /** `held_up` where the account's record cannot be had yet, and is asked for again. */
  | { page: "sign_in"; step: "signing_in"; accounts: string; held_up?: true }
  /** Where the computer's key does not open (`key_unopened`), or what is kept can't be read (`unread`), everything can be removed there, with what is kept of `others`. */
  | { page: "sign_in"; step: "failed"; why: Failure; passkey?: true; yours?: string; others?: true }
  | Making;

/** What the host asks before it does what the application asked for. */
export type Question = "open_link" | "download";

export type ToSurface =
  /** `own` where a call made in this app waits for the card: such a card is not set aside. `again` where it is asked in the place of one its person signed, and `filled` where what they filled in to a form goes with it. */
  | { t: "card"; showing: Showing; card: Card; own?: true; again?: true; filled?: true }
  | { t: "page"; showing: Showing; page: HostPage }
  | { t: "ask"; showing: Showing; ask: Question; facts: Fact[] }
  /** Nothing changed for the guard's time, and its window is in front: it is answered from now on. It is so for the `nth` time, which whatever is said brings back (`arm`). */
  | { t: "arm"; token: string; nth: number }
  /** The window moved, was sized or covered, or another is in front: nothing is answered until it is armed again. */
  | { t: "hold"; token: string }
  /** A sign was taken, and the system asks whether its person is there. */
  | { t: "wait"; token: string }
  /** They were, and the card is signed: its home is told. */
  | { t: "signed"; token: string }
  /** Its person is about to close the window itself, and it stays for what is typed in it. */
  | { t: "leaves"; token: string }
  | { t: "say"; token: string; field?: string; refusal: Rejection }
  /** What a form's call came to, by the number it was made under. */
  | ({ t: "ret"; token: string; id: number } & Outcome)
  /** What the form follows said something, or cannot be heard for now. */
  | { t: "changes"; token: string; lost: boolean }
  | { t: "close"; token: string; why: Why };

/** What a page of the app's own sends. */
export type Submission =
  | { page: "homes"; act: { show: { home: string } } | { add: { address: string } } | { rename: { home: string; name: string } } | { remove: { home: string } } | { confirm: { home: string; in_browser?: true } } | { add_computer: object } | { sign_in: object } | { phone: object } | { new: object } | { lost: object } | { browse: { home: string } } | { unlock: object } | { stop: object } | { guide: object } | { sign_out: object } }
  /** To `remove` everything that is kept here is offered to whoever did not sign out: where the account lists this computer no more, or its key does not open. */
  | { page: "sign_in"; act: { start: object } | { browse: object } | { remove: object } | { cancel: object } | { phone: object } | { new: object } | { lost: object } }
  /** What the making of an account takes, each at its step. */
  | { page: "making"; act: { make: { name: string; terms: string } } | { copy: object } | { saved: object } | { show: object } | { yes: object } | { rename: { name: string } } | { accept: { terms: string } } | { go_on: object } | { another: object } | { again: object } | { browse: object } | { cancel: object } }
  /** To begin the update or, once it is fetched for the system to install, to have its command on the clipboard. */
  | { page: "update" }
  | { page: "works"; act: { let_go: object } }
  /** To leave all the same. */
  | { page: "unsent" }
  | { page: "sign_out"; act: { sign_out: object } | { remove: object } }
  /** To quit, in the place of an app that goes on. */
  | { page: "stays" };

/** What answers what is presented, each by a command of its own: `system_` and its name. `closed` says that its person is done with a page or a question, and of a card that they set it aside. */
export type Response = { t: "verdict"; verdict: Verdict } | { t: "submit"; submit: Submission } | { t: "answer"; yes: boolean } | { t: "closed" };
/** What a form asks while it stands, all by `system_call` and each answered by its number: a call to its home, text for the clipboard, the provider's page the last answer named, or to sign out of the account on this computer. */
export type Request = { t: "call"; id: number; op: string; args: Record<string, unknown> } | { t: "copy"; id: number; text: string } | { t: "visit"; id: number } | { t: "sign_out"; id: number };
/** Whether something is typed that goes with what is presented, of which its person was not told. It comes by `system_call` too, and nothing answers it. */
export type Typed = { t: "typed"; is: boolean };
/** That its person is at something else of a page than what they sent: what stands open there, or a field. It comes by `system_call` too, and nothing answers it. */
export type Begins = { t: "begins" };
/** That its person sets a card aside which tells of a device of theirs, to have that removed: they sign for it next. */
export type Removes = { t: "removes" };
export type FromSurface = Response | Request | Typed | Begins | Removes;

/** The command `message` goes by. */
export const commandOf = ({ t }: FromSurface): string => (t === "verdict" || t === "submit" || t === "answer" || t === "closed" ? `system_${t}` : "system_call");
