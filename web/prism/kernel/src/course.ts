// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What becomes of a card, from whatever is heard of it in whatever order: an
// answer that is given here, what the home says to that, what its stream
// tells, and that the stream begins again. From that alone follows whether it
// may still be answered here, what whoever pressed is told of that press, and
// the one line that says how it ended to whoever had it before them.

import { type Card, howEnded } from "./card.ts";
import type { Outcome } from "./outcome.ts";

/** What the home said to an answer, with its words where it did not take it: the card is over and nothing more is to be answered, it did nothing for now, it did nothing since the card had changed, or its word was lost and nobody here knows. */
type Came = { taken: true } | { over: string } | { refused: string } | { changed: string } | { lost: string };

export type Step =
  /** What the stream tells of it. */
  | { told: Card }
  /** Its person has it before them, or went on to something else. */
  | { seen: boolean }
  /** An answer is sent, by a number of its own, to the card as it is at `revision`, and what came of that one. */
  | { sent: number; revision: number }
  | { came: number; as: Came }
  /** It was signed for, and is settled by what was brought here. */
  | { signed: true }
  /** The stream ended, and begins again with what waits by then. */
  | { restarted: true };

export interface Course {
  /** What it asks, as its line says it. */
  readonly title: string;
  /** It as it was told last, for as long as it may be answered here. */
  readonly card?: Card | undefined;
  /** Its person had it before them, and did not leave it since. */
  readonly isSeen: boolean;
  /** The last revision it was told at as it still waited. */
  readonly revision: number;
  /** The answers that are on their way, each by its number, with the revision it is to. */
  readonly sent: ReadonlyMap<number, number>;
  /** The home took the answer that was given here. */
  readonly isOurs: boolean;
  /** How it ended, as the stream told it, or the home's own words to an answer for as long as the stream has not. */
  readonly end?: Card | string | undefined;
  /** The stream told of it since it began. */
  readonly isTold: boolean;
  /** Its line was said. */
  readonly isSaid: boolean;
}

/** One of which nothing was heard yet. */
export const begun = (title: string): Course => ({ title, isSeen: false, revision: 0, sent: new Map(), isOurs: false, isTold: false, isSaid: false });

/** What `outcome` says of the answer it is to. */
export function cameOf(outcome: Outcome): Came {
  if (!("refusal" in outcome)) return { taken: true };
  const { class: kind, reason, message } = outcome.refusal;
  if (reason === "card_settled" || kind === "not_found") return { over: message };
  if (reason === "card_changed") return { changed: message };
  return kind === "uncertain" ? { lost: message } : { refused: message };
}

export function after(is: Course, step: Step): Course {
  if ("told" in step) {
    const { told } = step;
    if (told.state !== "open" && told.state !== "left") return { ...is, card: undefined, end: told, isTold: true };
    // What was told as it still waited may come after the home's last word of it. And one that is told with nothing to answer, as where it changed again since, has not ended by that.
    const isOver = is.isOurs || is.end !== undefined;
    return { ...is, title: told.title, revision: told.revision, card: isOver || told.verdicts.length === 0 ? undefined : told, isTold: true };
  }
  // Whoever answered it waits to hear of it, whatever stands before them by then.
  if ("seen" in step) return { ...is, isSeen: step.seen || is.sent.size > 0 };
  if ("sent" in step) return { ...is, sent: new Map(is.sent).set(step.sent, step.revision) };
  if ("signed" in step) return { ...is, card: undefined, isOurs: true };
  if ("restarted" in step) return { ...is, card: undefined, isTold: false };
  if (!is.sent.has(step.came)) return is;
  const sent = new Map(is.sent);
  sent.delete(step.came);
  const { as } = step;
  if ("taken" in as) return { ...is, sent, card: undefined, isOurs: true };
  if ("over" in as) return { ...is, sent, card: undefined, end: is.end ?? as.over };
  return { ...is, sent };
}

/**
 * What whoever answered the card as it was at `revision` is told of that, where it did not settle it: nothing where the card
 * is over, since how it ended is said. Nor where the card changed, which comes again as it is now. Where the home's word was
 * lost nobody knows what came of it, until the card waits at a later revision: so it settled nothing.
 */
export function answerOf(is: Course | undefined, revision: number, as: Came): string | undefined {
  if (!is || is.isOurs || is.end !== undefined) return undefined;
  if ("changed" in as) return is.card?.revision === revision ? as.changed : undefined;
  if ("lost" in as) return is.revision > revision ? undefined : as.lost;
  return "refused" in as ? as.refused : undefined;
}

/** What is to be said now of how it ended: nothing before all that was answered here has its answer, nothing where the home said that this ended it, and nothing twice. Where nobody here knows whether it did, the home's record is said, by the place it names. What the home said to an answer stands in for the stream where that tells no more of it. */
export function lineOf({ title, isSeen, sent, isOurs, end, isTold, isSaid }: Course): string | undefined {
  if (!isSeen || isSaid || isOurs || sent.size > 0 || end === undefined) return undefined;
  if (typeof end === "string") return isTold ? undefined : `${title}: ${end}`;
  const [how, sentence] = howEnded(end);
  return `${title}: ${how}.${sentence && ` ${sentence}`}`;
}

/** What the home said of it as it called it over, while the stream is still to tell how it ended. */
export const wordsOf = ({ isSeen, end, isTold, isSaid }: Course): string | undefined => (isSeen && isTold && !isSaid && typeof end === "string" ? end : undefined);

/** Whether nothing more comes of it: the stream has told how it ended, and all that was answered here has its answer. Until then it is known to be over, whatever is told of it late. */
export const isThrough = ({ sent, end }: Course): boolean => sent.size === 0 && end !== undefined && typeof end !== "string";
