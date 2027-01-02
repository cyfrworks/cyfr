// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The sign-in's pages on the desktop app's system surface: where it begins,
// what it waits for, and why it came to nothing. Each is the column that
// every page of the app's own is: Aqua's face, one heading, at most one line,
// the key that goes on across the column, and what else there is as a quiet
// line under it. What is needed only later is said on the page where it
// becomes so. The surface draws them with what it draws every page of its own
// with.

import { account } from "../../shared/src/names.ts";
import { TAGLINE } from "../../shared/src/tagline.ts";
import { el } from "./dom.ts";
import type { FormDialog } from "./form.ts";
import type { Guard } from "./guard.ts";
import type { Outcome } from "./outcome.ts";
import type { AccountFace, Failure, FromSurface, Holdup, HostPage, Submission, Taken, Touch } from "./wire/surface.ts";
import { aqua, behind, moving, trouble } from "./yours.ts";

/** What the surface draws a page of its own with, for the presentation `Mine` that the page is of. */
export interface Draws<Mine> {
  guard: Guard;
  /** Has the page send `submit`, and resolves to what the host says of it. */
  sends(mine: Mine, submit: Submission): Promise<Outcome>;
  /** A key of the page that sends `submit`, and says in its form why the host would not. Whoever made it hears that it was `pressed`, before it is sent. */
  goes(mine: Mine, form: FormDialog, label: string, submit: Submission, pressed?: () => void): HTMLElement;
  /** Asks its person for more before the page sends something, in that page's place. Where they keep it, `again` shows the page as it was. */
  aside(mine: Mine, form: FormDialog, again: () => void, title: string, sentence: string, fields: HTMLElement[], submit: () => Submission, yes: string, no: string): void;
}

/** How long a sign-in may take, as the host counts it (`native_sign_in.json`, `attempt_ms`). */
const SIGN_IN_LASTS = "ten minutes";
/** Why a sign-in came to nothing, and what to do about it. */
const FAILED: Record<Failure, string> = {
  not_answered: "You didn’t sign in in your browser. Try again when you’re ready.",
  expired: `That took longer than ${SIGN_IN_LASTS}. Try again.`,
  not_listed: "Your account doesn’t list this computer. Try again.",
  unknown_passkey: "Your account doesn’t list that passkey. You may have removed it. Try another, or use your browser.",
  held_up: "Your account didn’t add this computer in time. You did your part. Try again in a while.",
  not_trusted: "Your account’s record couldn’t be verified, so nobody was signed in.",
  account_newer: "Update this app to use this account here.",
  unreachable: "Your account’s record couldn’t be read. This app keeps trying.",
  no_key: "This computer has no keyring for this app to keep your key in, so nobody can sign in here. Use CYFR in your browser.",
  key_locked: "Your computer’s keyring is locked. Unlock it, then try again.",
  lock_unwatched: "This app can’t tell when this computer is locked, so it signs nothing here. Use CYFR in your browser.",
  other_account: "That was a different account. Try again with this one, or use another.",
  key_unopened: "This app’s key doesn’t open on this computer. You may have moved to a new one. Sign in again, and it gets a new key.",
  unread: "What this app kept on this computer couldn’t be read. Sign in again, then add your CYFRs again.",
  no_browser: "No browser opened. Set a default browser, then try again.",
};
/** What the waiting page says beside where to go on: how long there is, and what to do where the browser's page never came or was closed, of which nothing tells the app. */
const NO_PAGE = `Finish there within ${SIGN_IN_LASTS}. No page there? Press Cancel and try again.`;
/** What its person does in the browser, and that they are back here after it: they sign in there, or make their account, where that is what they pressed for. The app stays theirs to use. */
const THERE = {
  signs: (accounts: string) => `Sign in at ${accounts}, in your browser, then you come back here.`,
  names: (accounts: string) => `Make your account at ${accounts}, in your browser: an @name and a passkey. Then you come back here.`,
};
/** Whether the browser was opened by the key that gets a name, which the page that waits for it says: the host says of both ways only that it waits. It is so from that press until a page that begins anew. */
let isNaming = false;
/** What holds up the sign-in of whoever is back from `accounts` and has done their part. */
const HELD: Record<Holdup, (accounts: string) => { says: string; more: string }> = {
  unread: (accounts) => ({ says: "Your account’s record can’t be read yet.", more: `It is kept at ${accounts}. You are signed in here once it can be read.` }),
  untaken: (accounts) => ({ says: "Your account doesn’t list this computer yet.", more: `${accounts} hasn’t added it yet. It may be busy. You are signed in here once it has.` }),
};
/** Which of the desktop app's own pages these are, for how they are laid out: the column in the middle of the window, as every such page. */
const FACE = "signin";
/** Where the key that signs in opens the browser, that is said before it does, with where it opens: what to look for there. */
const OPENS = (accounts: string) => `Your browser opens at ${accounts}.`;
/** What the first window says besides to whoever has no account: it is got on the page that opens. */
const NEWCOMER = "New to CYFR? You get your @name there.";
/** What the system asks a passkey of `accounts` for, each time it does. Its own window names the site and no more. */
const TOUCHES: Record<Touch, (accounts: string) => [title: string, says: string]> = {
  first: (accounts) => ["First: who you are", `This computer asks for your ${accounts} passkey.`],
  only: (accounts) => ["Use your passkey", `This computer asks for your ${accounts} passkey.`],
  second: () => ["Once more, to add this computer to your account", "Use the same passkey again."],
};
/** What the first window says to whoever pressed a link to a CYFR: it waits here for them, and has its place once they are signed in. */
const LINK_KEPT = "Sign in to add the CYFR from your link.";
/** What a page that signs in is called for whoever hears it: its title greets, or says what happened, and never what the key under it says. */
const SIGN_IN = "Sign in to CYFR";
/** What the first page says for a while to whoever signed out, and how long: it goes by itself, and takes no room from what stands there. */
const SIGNED_OUT = "You’re signed out.";
const PASSES_MS = 6000;
/** A moment after the page is there, so that it is said to whoever hears the page and not lost in the page's own coming. */
const SAID_MS = 300;
/** How the account came to list this computer no more, by the title of the page that asks its person to sign in again. */
const TAKEN: Record<Taken["how"], string> = {
  replaced: "Your account’s keys were replaced",
  removed: "This computer was removed from your account",
};
/** What to do where that was somebody else, behind the question that asks so. Whoever replaced everything has all of the account, and nobody but who runs a CYFR can end that there. Whoever took one computer off has a key of it, which its recovery code ends. */
const NOT_YOU = "Wasn’t that you?";
const SOMEONE_ELSE: Record<Taken["how"], (accounts: string) => string> = {
  replaced: () => "Then someone else has your account. Tell an administrator of the CYFR you use to remove you there.",
  removed: (accounts) => `Then someone else can open your account. Use your recovery code at ${accounts} and press Replace everything.`,
};
/** When something was, as a line of its own: the year where it was another. */
const when = (at: number): string => {
  const day = new Date(at);
  const year = day.getFullYear() === new Date().getFullYear() ? {} : { year: "numeric" as const };
  return `On ${day.toLocaleDateString("en-GB", { day: "numeric", month: "long", ...year })} at ${day.toLocaleTimeString("en-GB", { hour: "2-digit", minute: "2-digit" })}`;
};
/** What passes: a line that says `says` once the page is there, and goes by itself after `ms`. It is said politely, and stands over the page, not in it. */
function passing(says: string, ms: number): HTMLElement {
  const line = el("p", { class: "passing", role: "status" });
  setTimeout(() => void (line.textContent = says), SAID_MS);
  setTimeout(() => void (line.textContent = ""), SAID_MS + ms);
  return line;
}

export function signIn<Mine extends { no: FromSurface }>(by: Draws<Mine>, mine: Mine, form: FormDialog, page: Extract<HostPage, { page: "sign_in" }>): void {
  const { guard, sends, goes, aside } = by;
  type Act = Extract<Submission, { page: "sign_in" }>["act"];
  const act = (act: Act) => sends(mine, { page: "sign_in", act });
  // Whoever leaves a sign-in that is under way calls it off.
  if (page.step === "passkey" || page.step === "waiting" || page.step === "signing_in") mine.no = { t: "submit", submit: { page: "sign_in", act: { cancel: {} } } };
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
  /** The account this app has, as a page names it over the key that signs in with it. */
  const chip = (its: AccountFace) => el("div", { class: "chip" },
    // Its first letter is drawn, and no word of the line.
    ...(its.name ? [el("span", { class: "tile who", "aria-hidden": "true", "data-letters": its.name.slice(0, 1).toUpperCase() })] : []),
    el("span", { class: "meta" }, ...(its.name ? [el("strong", {}, `@${its.name}`), " "] : []), el("small", { class: "host" }, account(its.id, undefined))));
  /** What begins with another account, and what has any of them forgotten here: each as it is needed, under the key that signs in. */
  const held = ({ account: its, others, passkey }: { account?: AccountFace; others?: true; passkey?: true }) => {
    const forget = its && `Remove ${account(its.id, its.name)} from this computer?`;
    return [
      ...(forget ? [quiet(
        key("Use another account", { another: {} }, "plain"),
        el("span", { "aria-hidden": "true" }, " · "),
        guard.button("Remove this account", () => aside(mine, form, again, forget, "This app removes its CYFRs and the key it signed in with. Nothing in them changes. Your CYFRs list this computer until you remove it there.", [], () => ({ page: "sign_in", act: { forget: {} } }), "Remove", "Keep"), { class: "plain" }))] : []),
      ...(passkey ? [browser()] : []),
      ...(others ? [quiet(
        "This computer also keeps the CYFRs of another account. ",
        guard.button("Remove them", () => aside(mine, form, again, "Remove the other accounts from this computer?", "This app removes their CYFRs. Nothing in them changes.", [], () => ({ page: "sign_in", act: { forget_others: {} } }), "Remove", "Keep"), { class: "plain" }))] : []),
    ];
  };
  const above = [aqua()];
  if (page.step === "start" || page.step === "failed") isNaming = false;
  switch (page.step) {
    case "start": {
      const { taken, offered, passkey } = page;
      // Whoever has no account gets one in the browser: by a key of its own where the system asks for the passkey itself, and on the page that opens anyway where it does not. That is said to whoever signed out too: the page is the same, and names nobody.
      const newcomer = passkey ? [key("Get your @name", { browse: {} }, "quiet wide", () => void (isNaming = true))] : [quiet(`${OPENS(page.accounts)} ${NEWCOMER}`)];
      const link = offered ? [quiet(LINK_KEPT)] : [];
      // What its person did not do themselves stays as the page's title, with when it was: the account that it became so of is theirs to sign in to again, or to have forgotten here.
      const was = taken && [...(passkey ? [] : [quiet(OPENS(page.accounts))]), behind(NOT_YOU, SOMEONE_ELSE[taken.how](page.accounts)), ...link, ...held(page)];
      // An app that has an account and nobody signed in says for a while that its person is signed out, and is the first page besides.
      const told = page.account && !taken ? [passing(SIGNED_OUT, PASSES_MS)] : [];
      const [title, lead] = taken ? [TAKEN[taken.how], `${when(taken.at)}.`] : ["Welcome to CYFR", TAGLINE];
      return void form.ask(title, lead, [], () => act({ start: {} }), { face: FACE, names: SIGN_IN, sends: "Sign in", closes: "Close", onward: true, above: [...told, ...above], below: was || [...newcomer, ...link] });
    }
    case "failed":
      return void form.ask("You aren’t signed in", FAILED[page.why], page.account ? [chip(page.account)] : [], () => act({ start: {} }), { face: FACE, names: SIGN_IN, sends: "Try again", closes: "Close", onward: true, above, below: held(page) });
    // The system's own window lies over this page, and asks for a signature: it has no face, and stands at the top, where it is seen.
    case "passkey":
      return void form.ask(...TOUCHES[page.touch](page.accounts), [moving(), browser()], undefined, { face: FACE, closes: "Cancel", under: true });
    case "waiting":
      return void form.ask("Continue in your browser", `${page.instead ? "This computer gave this app no passkey. " : ""}${THERE[isNaming && !page.instead ? "names" : "signs"](page.accounts)}`, [moving(), quiet(NO_PAGE)], undefined, { face: FACE, closes: "Cancel", above });
    case "signing_in":
      return void form.ask("Signing you in…", "Your part is done.", [page.waits ? trouble({ ...HELD[page.waits](page.accounts), tries: true }) : moving()], undefined, { face: FACE, closes: "Cancel", above });
  }
}
