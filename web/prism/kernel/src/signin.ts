// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The sign-in's pages on the desktop app's system surface: where it begins,
// what it waits for, and why it came to nothing. The
// surface draws them with what it draws every page of its own with.

import { account } from "../../shared/src/names.ts";
import { el } from "./dom.ts";
import type { FormDialog } from "./form.ts";
import type { Guard } from "./guard.ts";
import type { Outcome } from "./outcome.ts";
import type { AccountFace, Failure, FromSurface, Holdup, HostPage, Submission, Taken, Touch } from "./wire/surface.ts";
import { moving, trouble } from "./yours.ts";

/** What the surface draws a page of its own with, for the presentation `Mine` that the page is of. */
export interface Draws<Mine> {
  guard: Guard;
  /** Has the page send `submit`, and resolves to what the host says of it. */
  sends(mine: Mine, submit: Submission): Promise<Outcome>;
  /** A key of the page that sends `submit`, and says in its form why the host would not. */
  goes(mine: Mine, form: FormDialog, label: string, submit: Submission): HTMLElement;
  /** Asks its person for more before the page sends something, in that page's place. Where they keep it, `again` shows the page as it was. */
  aside(mine: Mine, form: FormDialog, again: () => void, title: string, sentence: string, fields: HTMLElement[], submit: () => Submission, yes: string, no: string): void;
}

/** How long a sign-in may take, as the host counts it (`native_sign_in.json`, `attempt_ms`). */
const SIGN_IN_LASTS = "ten minutes";
/** Why a sign-in came to nothing, and what to do about it. */
const FAILED: Record<Failure, string> = {
  not_answered: "You did not sign in in your browser. Try again when you are ready.",
  expired: `That took longer than ${SIGN_IN_LASTS}. Try again.`,
  not_listed: "Your account does not list this computer. Try again.",
  unknown_passkey: "Your account does not list that passkey, as after you removed it there. Try again with another, or use your browser.",
  held_up: "Your account did not take this computer in within the time, though you did your part. Try again in a while.",
  not_trusted: "The record of your account does not hold together, so this app does not go by it. Nobody was signed in.",
  account_newer: "This app has to be updated before this account can be used here.",
  unreachable: "Your account’s record could not be read. This app goes on trying.",
  no_key: "This computer has no keyring that this app can keep your key in, so nobody can sign in here. Use CYFR in your browser.",
  key_locked: "Your computer’s keyring is locked. Unlock it, then try again.",
  lock_unwatched: "This app cannot tell when this computer is locked, so it signs nothing here. Use CYFR in your browser.",
  other_account: "That was another account than this one. Try again with this one, or use another.",
  key_unopened: "This app’s key does not open on this computer, as after you moved to a new one. Sign in again, and it gets a new key.",
  unread: "What this app kept on this computer could not be read. Sign in again, then add your CYFRs again.",
  no_browser: "No browser opened. Set a default browser, then try again.",
};
/** What the waiting page says beside where to go on: how long there is, and what to do where the browser's page never came or was closed, of which nothing tells the app. */
const NO_PAGE = `Finish there within ${SIGN_IN_LASTS}. No page there? Press Cancel and sign in again.`;
/** What holds up the sign-in of whoever is back from `accounts` and has done their part. */
const HELD: Record<Holdup, (accounts: string) => { says: string; more: string }> = {
  unread: (accounts) => ({ says: "Your account’s record cannot be read yet.", more: `It is kept at ${accounts}. You are signed in here once it can be read.` }),
  untaken: (accounts) => ({ says: "Your account does not list this computer yet.", more: `${accounts} has not taken it in, as where too much is asked of it at once. You are signed in here once it has.` }),
};
/** What the first window says to whoever has no account: it is got where one signs in. */
const NEWCOMER = "New to CYFR? You get your account there first: an @name of your own, and a passkey.";
/** The same where the system asks for the passkey itself. */
const NEWCOMER_HERE = "New to CYFR? Use your browser: you get your account there first, an @name of your own and a passkey.";
/** What the system asks a passkey of `accounts` for, each time it does. Its own window names the site and no more. */
const TOUCHES: Record<Touch, (accounts: string) => [title: string, says: string]> = {
  first: (accounts) => ["First: who you are", `This computer asks for your ${accounts} passkey.`],
  only: (accounts) => ["Use your passkey", `This computer asks for your ${accounts} passkey.`],
  second: () => ["Once more: this lets this computer into your account", "Use the same passkey again."],
};
/** What it says to them of the link that brought them: it has its place once they are signed in. */
const LINK_LATER = "Were you sent a link? Sign in first. You paste it on the next page.";
/** The same where they pressed it, and it waits here for them. */
const LINK_KEPT = "Your link is waiting. Sign in first, then you can add that CYFR.";
/** How the account came to list this computer no more, by the title of the page that asks its person to sign in again. */
const TAKEN: Record<Taken["how"], string> = {
  replaced: "Your account’s keys were replaced",
  removed: "This computer was taken off your account",
};
/** What to do where that was somebody else. Whoever replaced everything has all of the account, and nobody but who runs a CYFR can end that there. Whoever took one computer off has a key of it, which its recovery code ends. */
const NOT_YOU: Record<Taken["how"], (accounts: string) => string> = {
  replaced: () => "Was that not you? Then somebody else has your account. Tell whoever runs your CYFR to remove you there.",
  removed: (accounts) => `Was that not you? Then somebody else can open your account. Use your recovery code at ${accounts} and press Replace everything.`,
};
/** When something was, as a sentence goes on with it: the year where it was another. */
const when = (at: number): string => {
  const day = new Date(at);
  const year = day.getFullYear() === new Date().getFullYear() ? {} : { year: "numeric" as const };
  return `on ${day.toLocaleDateString("en-GB", { day: "numeric", month: "long", ...year })} at ${day.toLocaleTimeString("en-GB", { hour: "2-digit", minute: "2-digit" })}`;
};
/** What begins a sign-in is called: with whose account, where this app has one that holds a name. */
const signsIn = (its?: AccountFace): string => (its?.name ? `Sign in as @${its.name}` : "Sign in");

export function signIn<Mine extends { no: FromSurface }>(by: Draws<Mine>, mine: Mine, form: FormDialog, page: Extract<HostPage, { page: "sign_in" }>): void {
  const { guard, sends, goes, aside } = by;
  const act = (act: Extract<Submission, { page: "sign_in" }>["act"]) => sends(mine, { page: "sign_in", act });
  // Whoever leaves a sign-in that is under way calls it off.
  if (page.step === "passkey" || page.step === "waiting" || page.step === "signing_in") mine.no = { t: "submit", submit: { page: "sign_in", act: { cancel: {} } } };
  const again = () => signIn(by, mine, form, page);
  /** The account this app has, what begins with another, and what has any of them forgotten here. */
  const held = ({ account: its, others }: { account?: AccountFace; others?: true }) => {
    const forget = its && `Forget ${account(its.id, its.name)} on this computer?`;
    return [
      ...(forget ? [
        el("p", { class: "account" }, account(its.id, its.name)),
        el("div", { class: "beside" },
          goes(mine, form, "Use another account", { page: "sign_in", act: { another: {} } }),
          guard.button("Forget this account", () => aside(mine, form, again, forget, "This app forgets its CYFRs and the key it signed in with. Nothing in them changes. Your CYFRs list this computer until you remove it there.", [], () => ({ page: "sign_in", act: { forget: {} } }), "Forget", "Keep"))),
      ] : []),
      ...(others ? [
        el("p", {}, "The CYFRs of another account are kept on this computer too."),
        guard.button("Forget them", () => aside(mine, form, again, "Forget the other accounts on this computer?", "This app forgets their CYFRs. Nothing in them changes.", [], () => ({ page: "sign_in", act: { forget_others: {} } }), "Forget", "Keep")),
      ] : []),
    ];
  };
  /** The other way, where the system asks for the passkey itself. */
  const browser = () => goes(mine, form, "Use your browser instead", { page: "sign_in", act: { browse: {} } });
  switch (page.step) {
    case "start": {
      const begins = page.passkey ? `This computer asks for your ${page.accounts} passkey. If it is new to your account, it asks twice.` : `Your browser opens at ${page.accounts}. Sign in there with your passkey, and you come back here.`;
      const newcomer = page.passkey ? NEWCOMER_HERE : NEWCOMER;
      const [title, sentence, tells] = page.taken
        ? ["Sign in again", `${TAKEN[page.taken.how]} ${when(page.taken.at)}. Sign in again on this computer.`, [NOT_YOU[page.taken.how](page.accounts)]] as const
        : ["Sign in to CYFR", begins, page.account ? [] : page.offered ? [newcomer] : [newcomer, LINK_LATER]] as const;
      const says = [...tells, ...(page.offered ? [LINK_KEPT] : [])].map((says) => el("p", {}, says));
      return void form.ask(title, sentence, [...says, ...(page.passkey ? [browser()] : []), ...held(page)], () => act({ start: {} }), { sends: signsIn(page.account), closes: "Close", onward: true });
    }
    case "failed":
      return void form.ask("You are not signed in", FAILED[page.why], [...(page.passkey ? [browser()] : []), ...held(page)], () => act({ start: {} }), { sends: "Try again", closes: "Close", onward: true });
    case "passkey":
      return void form.ask(...TOUCHES[page.touch](page.accounts), [browser()], undefined, { closes: "Cancel", under: true });
    case "waiting":
      return void form.ask("Go on in your browser", `${page.instead ? "This computer gave this app no passkey, so the page" : "The page"} is in your browser, at ${page.accounts}, perhaps in front of this window.`, [el("p", {}, NO_PAGE)], undefined, { closes: "Cancel" });
    case "signing_in":
      return void form.ask("Signing you in…", "Your part is done.", [page.waits ? trouble({ ...HELD[page.waits](page.accounts), tries: true }) : moving()], undefined, { closes: "Cancel" });
  }
}
