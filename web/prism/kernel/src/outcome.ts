// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a call to the home came to, as the kernel's cards and forms read it,
// whichever way it was made.

import { type Rejection, refused } from "./wire/rejection.ts";

export type Outcome = { ok: unknown } | { refusal: Rejection };

/** A call the kernel makes for itself. */
export type Asked = { op: string; args: Record<string, unknown>; idem: string };

/** What is said of an answer that is none. */
export const unreadable = () => refused("corrupt", "unreadable_answer", "The answer could not be read.");

/** The reason of a call whose card is raised and that could not be kept: it is not made again. */
export const NOT_KEPT = "not_kept";
/** Why the home answers nothing yet to a call that is made again: the first is still at work. */
export const AT_WORK = "call_in_progress";
/** Why the home takes no answer for a card that is over, however it ended: its words say how. */
export const OVER = "card_settled";
/** Why the home answers nothing more to a call it did already, whose answer it gives once: that was lost on its way here. */
export const DONE_BEFORE = "already_answered";
/** Why the desktop app shows no more what the home gave to be shown once: the computer was locked since. */
export const SHOWN_NO_MORE = "shown_no_more";
/** What a window says whose call another window of its person's carried out, under the one signature there was. */
export const DONE_ELSEWHERE = "done_elsewhere";

/** What is said where a provider's account may be connected and the home's answer was lost. */
export const NOT_CONFIRMED = ["That account was not confirmed", "Look under Settings, Credentials before you try again."] as const;

/** The reason of text that was not put on the clipboard. */
export const NOT_COPIED = "not_copied";
/** What it came to that a browser `writes` text to its clipboard. */
export const copied = (writes: Promise<void>): Promise<Outcome> => writes.then((): Outcome => ({ ok: { copied: {} } }), () => ({ refusal: refused("unavailable", NOT_COPIED, "This browser did not let that be copied.") }));

/** What a publication came to that is no yes and no no: the version may be public all the same. The home's words beside it say the rest. */
export const PUBLISHED: Readonly<Record<string, string>> = {
  signature_not_published: "Published, without its signature",
  signatures_full: "Published, without this signature",
  signature_unknown: "Published, signature not known",
  release_not_taken: "The registry took this version down",
  release_not_there: "The registry has this version no more",
};
/** The same of any call, with what there is to say of it in the place of the home's words. */
const ANSWERED: Readonly<Record<string, [title: string, why: string]>> = {
  [DONE_BEFORE]: ["That was done", "What your CYFR answered was lost on its way here, and it says that once."],
  // Whoever does it again would have it twice.
  [AT_WORK]: ["Your CYFR is still doing this", "How it ends is not said here. In a moment, open the page again and look whether it is there, before you do it again."],
};
/** What is said of a call that was signed for and refused: what became of it, and why. One whose answer was lost may be done. */
export const undone = ({ class: kind, reason, message }: Rejection): [title: string, why: string] =>
  (Object.hasOwn(ANSWERED, reason) && ANSWERED[reason]) || [(Object.hasOwn(PUBLISHED, reason) && PUBLISHED[reason]) || (kind === "uncertain" ? "That may have been done" : "That was not done"), message];

/** The card that `outcome` waits for, if it waits for one. */
export const cardOf = (outcome: Outcome): string | undefined => ("refusal" in outcome && outcome.refusal.class === "confirmation_required" ? outcome.refusal.card : undefined);
