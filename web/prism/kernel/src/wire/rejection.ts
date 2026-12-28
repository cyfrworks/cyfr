// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a call over `/sync` is answered when it was not done. `prima::GateRejection` is the
// home's side, and contracts/vectors/rejection.json holds both.

export const classes = [
  "unauthenticated", "forbidden", "confirmation_required", "setup_required", "invalid_argument", "not_found", "conflict", "stale",
  "rate_limited", "not_owner", "unavailable", "corrupt", "timeout", "cancelled", "uncertain", "internal",
] as const;

export const stages = ["surface", "known", "shaped", "who", "whose", "where", "may", "room", "fresh", "once", "recorded", "handler"] as const;

export type Class = (typeof classes)[number];
export type Stage = (typeof stages)[number];

/**
 * Why a call was not done: a reason, a sentence for a person, and where it
 * was refused. One of `confirmation_required` did nothing yet: its person
 * signs `card`, and the call is made again naming it.
 */
export type Rejection = { reason: string; message: string; stage: Stage } & (
  | { class: Exclude<Class, "confirmation_required"> }
  | { class: "confirmation_required"; card: string }
);

/** A refusal of the kernel's own, before the home was asked or in the place of an answer that did not come. */
export const refused = (cls: Exclude<Class, "confirmation_required">, reason: string, message: string): Rejection => ({ class: cls, reason, message, stage: "surface" });

/** One call of the kernel's, with the card its person signed where there is one. */
export type Call = { t: "call"; id: number; op: string; args: object; idem?: string; confirmation?: string };

const members = ["class", "reason", "message", "stage", "card"];
/** A UUIDv7 of RFC 9562's variant in lowercase, as every id of the home's ends. */
export const uuidv7 = "[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}";
const cardId = new RegExp(`^card_${uuidv7}$`);

/** Whether `value` is a card's id. A name of anything else is none, whatever holds it. */
export const isCardId = (value: unknown): value is string => typeof value === "string" && cardId.test(value);

/** `value` as a rejection, or nothing when it is none. */
export function readRejection(value: unknown): Rejection | undefined {
  if (typeof value !== "object" || value === null || Array.isArray(value)) return undefined;
  const said = value as Record<string, unknown>;
  const whole =
    Object.keys(said).every((name) => members.includes(name)) &&
    (classes as readonly unknown[]).includes(said.class) &&
    (stages as readonly unknown[]).includes(said.stage) &&
    typeof said.reason === "string" &&
    typeof said.message === "string";
  if (!whole) return undefined;
  // A confirmation nobody could answer is none, and neither is a card that answers nothing.
  return (said.class === "confirmation_required" ? isCardId(said.card) : !("card" in said)) ? (value as Rejection) : undefined;
}
