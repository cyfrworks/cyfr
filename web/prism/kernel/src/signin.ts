// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The sign-in's pages on the desktop app's system surface: where it begins,
// what it waits for, whose account it found, and why it came to nothing. The
// surface draws them with what it draws every page of its own with.

import { account, idEnd, quoted } from "../../shared/src/names.ts";
import { el } from "./dom.ts";
import type { FormDialog } from "./form.ts";
import type { Guard } from "./guard.ts";
import type { Outcome } from "./outcome.ts";
import type { AccountFace, Failure, FromSurface, HostPage, Submission } from "./wire/surface.ts";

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
  not_listed: "Your account does not list this computer. Try again, and confirm in your browser that both show the same code.",
  not_trusted: "The record of your account does not hold together, so this app does not go by it. Nobody was signed in.",
  unreachable: "Your account’s record could not be read. This app goes on trying.",
  no_key: "This computer has no keyring that this app can keep your key in, so nobody can sign in here. Use CYFR in your browser.",
  key_locked: "Your computer’s keyring is locked. Unlock it, then try again.",
  lock_unwatched: "This app cannot tell when this computer is locked, so it signs nothing here. Use CYFR in your browser.",
  other_account: "Your browser came back with another account than this one. Try again with this one, or use another.",
  key_unopened: "This app’s key does not open on this computer, as after you moved to a new one. Sign in again, and it gets a new key.",
  unread: "What this app kept on this computer could not be read. Sign in again, then add your CYFRs again.",
  no_browser: "No browser opened. Set a default browser, then try again.",
};
/** What the waiting page says beside the check: how long there is, and what to do where the sign-in was called off in the browser, of which nothing tells the app. */
const CALLED_OFF = `Finish there within ${SIGN_IN_LASTS}. Called it off in the browser? Press Cancel here too.`;
/** What the first window says to whoever has no account: it is got where one signs in. */
const NEWCOMER = "New to CYFR? You get your account there first: an @name of your own, and a passkey.";
/** What the letters behind an account's name are, where its person is asked whether it is theirs: so it is "this" account, which the account's pages call "your" to whoever has just made it. Of an account that holds no name, nothing is said of one. */
const idSaid = ({ id, name }: AccountFace): string => `${quoted(idEnd(id))} is the end of this account’s ID.${name === undefined ? "" : " Its @name can change, the ID never does."}`;
/** What begins a sign-in is called: with whose account, where this app has one that holds a name. */
const signsIn = (its?: AccountFace): string => (its?.name ? `Sign in as @${its.name}` : "Sign in");

export function signIn<Mine extends { no: FromSurface }>(by: Draws<Mine>, mine: Mine, form: FormDialog, page: Extract<HostPage, { page: "sign_in" }>): void {
  const { guard, sends, goes, aside } = by;
  const act = (act: Extract<Submission, { page: "sign_in" }>["act"]) => sends(mine, { page: "sign_in", act });
  // Whoever leaves a sign-in that is under way calls it off.
  if (page.step === "waiting" || page.step === "confirm_account") mine.no = { t: "submit", submit: { page: "sign_in", act: { cancel: {} } } };
  const again = () => signIn(by, mine, form, page);
  /** The account this app has, what begins with another, and what has any of them forgotten here. */
  const held = ({ account: its, others }: { account?: AccountFace; others?: true }) => {
    const forget = its && `Forget ${account(its.id, its.name)} on this computer?`;
    return [
      ...(forget ? [
        el("p", { class: "account" }, account(its.id, its.name)),
        el("div", { class: "beside" },
          goes(mine, form, "Use another account", { page: "sign_in", act: { another: {} } }),
          guard.button("Forget this account", () => aside(mine, form, again, forget, "This app forgets its CYFRs and the key it signed in with. Nothing in them changes. They and your account list this computer until you remove it there.", [], () => ({ page: "sign_in", act: { forget: {} } }), "Forget", "Keep"))),
      ] : []),
      ...(others ? [
        el("p", {}, "The CYFRs of another account are kept on this computer too."),
        guard.button("Forget them", () => aside(mine, form, again, "Forget the other accounts on this computer?", "This app forgets their CYFRs. Nothing in them changes.", [], () => ({ page: "sign_in", act: { forget_others: {} } }), "Forget", "Keep")),
      ] : []),
    ];
  };
  switch (page.step) {
    case "start":
      return void form.ask("Sign in to CYFR", `Your browser opens at ${page.accounts}. Sign in there with your passkey, and you come back here.`, page.account ? held(page) : [el("p", {}, NEWCOMER), ...held(page)], () => act({ start: {} }), { sends: signsIn(page.account), closes: "Close", onward: true });
    case "failed":
      return void form.ask("You are not signed in", FAILED[page.why], held(page), () => act({ start: {} }), { sends: "Try again", closes: "Close", onward: true });
    case "waiting":
      return void form.ask("Go on in your browser", `The page is in your browser, at ${page.accounts}, perhaps in front of this window. If the name or the code is not the same there, press Cancel.`, [el("dl", {}, el("dt", {}, "This computer"), el("dd", {}, page.name), el("dt", {}, "Code"), el("dd", { class: "code" }, page.code)), el("p", {}, CALLED_OFF)], undefined, { closes: "Cancel" });
    case "confirm_account":
      return void form.ask("Is this you?", "This computer is on the account below. If that is yours, this app uses it from now on.", [el("p", { class: "account" }, account(page.account.id, page.account.name)), el("p", {}, idSaid(page.account))], () => act({ confirm: {} }), { sends: "This is me", callsOff: true });
  }
}
