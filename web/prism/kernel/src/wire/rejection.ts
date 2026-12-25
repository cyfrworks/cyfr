// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a call over `/sync` is answered when it was not done, and how it is
// made again once its person has signed for it. `prima::GateRejection` is the
// home's side, and contracts/vectors/rejection.json holds both.

export const classes = [
  "unauthenticated",
  "forbidden",
  "confirmation_required",
  "setup_required",
  "invalid_argument",
  "not_found",
  "conflict",
  "stale",
  "rate_limited",
  "not_owner",
  "unavailable",
  "corrupt",
  "timeout",
  "cancelled",
  "uncertain",
  "internal",
] as const;

export const stages = [
  "surface",
  "known",
  "shaped",
  "who",
  "whose",
  "where",
  "may",
  "room",
  "fresh",
  "once",
  "recorded",
  "handler",
] as const;

export type Class = (typeof classes)[number];
export type Stage = (typeof stages)[number];

interface Said {
  reason: string;
  /** A sentence for a person. */
  message: string;
  stage: Stage;
}

/** The call is refused, and making it again changes nothing by itself. */
export interface Refused extends Said {
  class: Exclude<Class, "confirmation_required">;
}

/** Nothing was done yet: the person signs `card`, and `again` makes the call. */
export interface ConfirmationRequired extends Said {
  class: "confirmation_required";
  card: string;
}

export type Rejection = Refused | ConfirmationRequired;

/** One call of the kernel's. */
export interface Call {
  t: "call";
  id: number;
  op: string;
  args: object;
  idem?: string;
  /** The card its person signed. */
  confirmation?: string;
}

/** What the call of the same `id` is answered. */
export type Ret<Answer> =
  | { t: "ret"; id: number; ok: Answer }
  | { t: "ret"; id: number; refusal: Rejection };

const members = ["class", "reason", "message", "stage", "card"];
const uuid = "[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[0-9a-f]{4}-[0-9a-f]{12}";
const cardId = new RegExp(`^card_${uuid}$`);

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
  // A confirmation nobody could answer is none, and neither is a card that
  // answers nothing.
  const held =
    said.class === "confirmation_required"
      ? typeof said.card === "string" && cardId.test(said.card)
      : !("card" in said);
  return held ? (value as Rejection) : undefined;
}

/**
 * `call` made again as `id`, now that its person signed the card it was
 * answered with. Everything else of it is the same: another call would be
 * asked about anew.
 */
export function again(call: Call, id: number, asked: ConfirmationRequired): Call {
  return { ...call, id, confirmation: asked.card };
}
