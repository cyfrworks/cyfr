// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a call over `/sync` is answered when it was not done, as the kernel makes one and reads one.

import { type Plain, type Rejection, classes, stages } from "../../../shared/src/port.ts";

/** A refusal of the kernel's own, before the home was asked or in the place of an answer that did not come. */
export const refused = (cls: Plain, reason: string, message: string): Rejection => ({ class: cls, reason, message, stage: "surface" });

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
