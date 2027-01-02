// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The sign-in's pages on the desktop app's system surface: where it begins,
// what it waits for, and why it came to nothing. Each is the column that
// every page of the app's own is: Aqua's face, one heading, at most one line,
// the key that goes on across the column, and what else there is as a quiet
// line under it. What is needed only later is said on the page where it
// becomes so. The surface draws them with what it draws every page of its own
// with.

import { TAGLINE } from "../../shared/src/tagline.ts";
import { el, passing } from "./dom.ts";
import type { FormDialog } from "./form.ts";
import type { Guard } from "./guard.ts";
import type { Outcome } from "./outcome.ts";
import type { Failure, FromSurface, HostPage, Submission } from "./wire/surface.ts";
import { NO_ACCOUNT, WINDOW_FAILED, aqua, elsewhere, moving, trouble } from "./yours.ts";

/** What the surface draws a page of its own with, for the presentation `Mine` that the page is of. */
export interface Draws<Mine> {
  guard: Guard;
  /** Has the page send `submit`, and resolves to what the host says of it. */
  sends(mine: Mine, submit: Submission): Promise<Outcome>;
  /** A key of the page that sends `submit`, and says in its form why the host would not. Whoever made it hears that it was `pressed`, before it is sent. */
  goes(mine: Mine, form: FormDialog, label: string, submit: Submission, pressed?: () => void): HTMLElement;
  /** Asks its person for more before the page sends something, in that page's place. Where they keep it, `again` shows the page as it was. */
  aside(mine: Mine, form: FormDialog, again: () => void, title: string, sentence: string, fields: HTMLElement[], submit: () => Submission, yes: string, no: string): void;
  /** Asks the host something for the page, as a form asks its home, and resolves to what it says. No guard holds it: it changes nothing. */
  calls(mine: Mine, op: string, args: Record<string, unknown>): Promise<Outcome>;
}

/** How long a sign-in may take, as the host counts it (`native_sign_in.json`, `attempt_ms`). */
const SIGN_IN_LASTS = "ten minutes";
/** Why a sign-in came to nothing, and what to do about it. */
const FAILED: Record<Exclude<Failure, "unread">, string> = {
  not_answered: "You didn’t sign in in your browser. Try again when you’re ready.",
  expired: `That took longer than ${SIGN_IN_LASTS}. Try again.`,
  unknown_passkey: "Your account doesn’t list that passkey. You may have removed it. Try another, or use your browser.",
  held_up: "Your account’s record couldn’t be read in time. You did your part. Try again in a while.",
  not_trusted: "Your account’s record couldn’t be verified, so nobody was signed in.",
  account_newer: "Update this app to use this account here.",
  no_such_account: NO_ACCOUNT.alone,
  // The key under it says to try again.
  window_failed: `${WINDOW_FAILED}.`,
  no_key: "This computer has no keyring for this app to keep your key in, so nobody can sign in here. Use CYFR in your browser.",
  key_locked: "Your computer’s keyring is locked. Unlock it, then try again.",
  lock_unwatched: "This app can’t tell when this computer is locked, so it signs nothing here. Use CYFR in your browser.",
  key_unopened: "This app’s key doesn’t open on this computer. You may have moved to a new one. Sign in again, and it gets a new key.",
  no_browser: "No browser opened. Set a default browser, then try again.",
};
/** What is kept here can't be read, as that of an older release is after an update: the way on is to remove it and sign in, which the page says and has as its key. Nothing of a CYFR goes by that, and each asks for the passkey once more. */
const UNREAD: [title: string, says: string] = ["What this app kept here can’t be read", "Remove everything from this computer, then sign in and add your CYFRs again. Nothing in them changes."];
/** What the waiting page says beside where to go on: how long there is, and what to do where the browser's page never came or was closed, of which nothing tells the app. */
const NO_PAGE = `Finish there within ${SIGN_IN_LASTS}. No page there? Press Cancel and try again.`;
/** What its person does in the browser, and that they are back here after it: they sign in there, or make their account, where that is what they pressed for. The app stays theirs to use. */
const THERE = {
  signs: (accounts: string) => `Sign in at ${accounts}, in your browser, then you come back here.`,
  names: (accounts: string) => `Make your account at ${accounts}, in your browser: an @name and a passkey. Then you come back here.`,
};
/** Whether the browser was opened by the key that gets a name, which the page that waits for it says: the host says of both ways only that it waits. It is so from that press until a page that begins anew. */
let isNaming = false;
/** What holds up the sign-in of whoever has done their part: their account's record, which is kept at `accounts`, cannot be had yet. */
const HELD = (accounts: string) => ({ says: "Your account’s record can’t be read yet.", more: `It is kept at ${accounts}. You are signed in here once it can be read.` });
/** Which of the desktop app's own pages these are, for how they are laid out: the column in the middle of the window, as every such page. */
const FACE = "signin";
/** Where the key that signs in opens the browser, that is said before it does, with where it opens: what to look for there. */
const OPENS = (accounts: string) => `Your browser opens at ${accounts}.`;
/** What the first window says besides to whoever has no account: it is got on the page that opens. */
const NEWCOMER = "New to CYFR? You get your @name there.";
/** What the system asks a passkey of `accounts` for. Its own window names the site and no more. */
const TOUCH = (accounts: string): [title: string, says: string] => ["Use your passkey", `This computer asks for your ${accounts} passkey.`];
/** What the first page says to whoever made their account here and is not in by it yet: the name is theirs, and their passkey signs them in. */
const YOURS = (name: string) => `@${name} is yours. Sign in with your passkey.`;
/** What the first window says to whoever pressed a link to a CYFR: it waits here for them, and has its place once they are signed in. */
const LINK_KEPT = "Sign in to add the CYFR from your link.";
/** What a page that signs in is called for whoever hears it: its title greets, or says what happened, and never what the key under it says. */
const SIGN_IN = "Sign in to CYFR";
/** What the first page says for a while to whoever signed out just now, as the host says once what came of it, and how long: it goes by itself, and takes no room from what stands there. */
const LEFT = { signed_out: "You’re signed out.", removed: "You’re signed out, and everything was removed from this computer." } as const;
export function signIn<Mine extends { no: FromSurface }>(by: Draws<Mine>, mine: Mine, form: FormDialog, page: Extract<HostPage, { page: "sign_in" }>): void {
  const { guard, sends, goes, aside } = by;
  type Act = Extract<Submission, { page: "sign_in" }>["act"];
  const act = (act: Act) => sends(mine, { page: "sign_in", act });
  // Whoever leaves a sign-in that is under way calls it off.
  if (page.step === "passkey" || page.step === "elsewhere" || page.step === "waiting" || page.step === "signing_in") mine.no = { t: "submit", submit: { page: "sign_in", act: { cancel: {} } } };
  const again = () => signIn(by, mine, form, page);
  /** A key of the page that is not its main one: across the column under that, or a word in a quiet line. */
  const key = (label: string, act: Act, look: string, pressed?: () => void) => {
    const made = goes(mine, form, label, { page: "sign_in", act }, pressed);
    made.setAttribute("class", look);
    return made;
  };
  /** What else there is to say or to do, under the page's keys. */
  const quiet = (...parts: (string | HTMLElement)[]) => el("p", { class: "quiet-line" }, ...parts);
  /** The other way, where the system asks for the passkey itself and its person's passkey is not this computer's to give: offered where that shows, in words that say that they come back. */
  const browser = () => quiet("Is your passkey in your browser? ", key("Sign in there", { browse: {} }, "plain", () => void (isNaming = false)), ", then you come back here.");
  /** What has everything that is kept here removed, where nobody can sign in with it: with the CYFRs of other accounts, where there are `others`. It is asked once more before it is done. */
  const removes = (others: true | undefined, look: string) => guard.button("Remove everything from this computer", () => aside(mine, form, again, "Remove everything from this computer?", `This app removes its key and its CYFRs${others ? ", those of other accounts too" : ""}. Nothing in the CYFRs changes.`, [], () => ({ page: "sign_in", act: { remove: {} } }), "Remove", "Keep"), { class: look });
  const above = [aqua()];
  if (page.step === "start" || page.step === "failed") isNaming = false;
  switch (page.step) {
    case "start": {
      const { offered, passkey, first, yours } = page;
      // Whoever has no account gets one: in the app where the system has a window for passkeys, by a key of its own, and else in the browser, by that key where the key that signs in opens none, and on the page that opens anyway where it does. That is said to whoever signed out too: the page is the same, and names nobody.
      // Whoever made their account here has their name already, and is told so in the place of what CYFR is: nobody is offered another.
      const newcomer = yours !== undefined ? [] : passkey ? [key("Get your @name", { new: {} }, "quiet wide")] : first ? [key("Get your @name", { browse: {} }, "quiet wide", () => void (isNaming = true))] : [quiet(`${OPENS(page.accounts)} ${NEWCOMER}`)];
      const link = offered ? [quiet(LINK_KEPT)] : [];
      // What came of signing out passes over the page, which is the first page besides and names nobody.
      const told = page.left ? [passing(LEFT[page.left])] : [];
      return void form.ask("Welcome to CYFR", yours === undefined ? TAGLINE : YOURS(yours), [], () => act({ start: {} }), { face: FACE, names: SIGN_IN, sends: "Sign in", closes: "Close", onward: true, above: [...told, ...above], below: [...newcomer, ...link] });
    }
    case "failed": {
      // Where what is kept can't be read, trying again helps only while that is of a moment: the key that leads on removes it, and is asked once more.
      if (page.why === "unread") return void form.ask(...UNREAD, [removes(page.others, "approve wide"), key("Try again", { start: {} }, "quiet wide")], undefined, { face: FACE, callsOff: true, above });
      // Whoever has no account gets one here as on the first page, where the system has a window for passkeys: whose passkey is of no account, and whoever has none, as where the system's window went wrong and nobody knows.
      const newcomer = page.passkey && page.yours === undefined ? [key("Get your @name", { new: {} }, "quiet wide")] : [];
      // What a passkey of no account is told names the ways that the page has.
      const says = page.why === "no_such_account" && newcomer.length > 0 ? NO_ACCOUNT.orNew : FAILED[page.why];
      return void form.ask("You aren’t signed in", says, [], () => act({ start: {} }), { face: FACE, names: SIGN_IN, sends: "Try again", closes: "Close", onward: true, above, below: [...(page.yours === undefined ? [] : [quiet(YOURS(page.yours))]), ...newcomer, ...(page.passkey ? [browser()] : []), ...(page.why === "key_unopened" ? [quiet(removes(page.others, "plain"))] : [])] });
    }
    // The system's own window lies over this page, and asks for a signature: it has no face, and stands at the top, where it is seen.
    case "passkey":
      return void form.ask(...TOUCH(page.accounts), [moving(), browser()], undefined, { face: FACE, closes: "Cancel", under: true });
    // The system had no passkey to give: where theirs is decides the way on.
    case "elsewhere":
      return void elsewhere(form, (label, way, look) => key(label, ({ phone: { phone: {} }, new: { new: {} }, browser: { browse: {} }, lost: { lost: {} }, back: { cancel: {} } } as const)[way], look));
    case "waiting":
      return void form.ask("Continue in your browser", THERE[isNaming ? "names" : "signs"](page.accounts), [moving(), quiet(NO_PAGE)], undefined, { face: FACE, closes: "Cancel", above });
    case "signing_in":
      return void form.ask("Signing you in…", "Your part is done.", [page.held_up ? trouble({ ...HELD(page.accounts), tries: true }) : moving()], undefined, { face: FACE, closes: "Cancel", above });
  }
}
