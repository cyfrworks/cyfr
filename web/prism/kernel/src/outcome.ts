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
/** What a window says whose call another window of its person's carried out, under the one signature there was. */
export const DONE_ELSEWHERE = "done_elsewhere";

/** The reason of text that was not put on the clipboard. */
export const NOT_COPIED = "not_copied";
/** What it came to that a browser `writes` text to its clipboard. */
export const copied = (writes: Promise<void>): Promise<Outcome> => writes.then((): Outcome => ({ ok: { copied: {} } }), () => ({ refusal: refused("unavailable", NOT_COPIED, "This browser did not let that be copied.") }));

/** What is said of what was signed for and refused: what became of it, and why. One whose answer was lost may be done, or is. */
export const undone = ({ class: kind, reason, message }: Rejection): [title: string, why: string] =>
  reason === DONE_BEFORE ? ["That was done", "What your CYFR answered was lost on its way here, and it says that once."] : [kind === "uncertain" ? "That may have been done" : "That was not done", message];

/** The card that `outcome` waits for, if it waits for one. */
export const cardOf = (outcome: Outcome): string | undefined => ("refusal" in outcome && outcome.refusal.class === "confirmation_required" ? outcome.refusal.card : undefined);
