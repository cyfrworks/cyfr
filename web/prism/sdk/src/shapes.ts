// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a page may ask, by its form: a call outside it is refused in the
// page, and nothing is sent.

export type Held = Record<string, unknown>;

/** What an entry is opened on. */
export interface Subject {
  kind: "run" | "thread" | "schedule" | "entry" | "file";
  id: string;
}

/** One act on one card of the thread a canvas draws. */
export type Act =
  | { card: string; act: "answer"; question: string; picked?: number[]; words?: string }
  | { card: string; act: "dismiss" }
  | { card: string; act: "change"; set: { title?: string; text?: string; params?: unknown }; base: number };

export const isObject = (value: unknown): value is Held => typeof value === "object" && value !== null && !Array.isArray(value);
export const count = (value: unknown): value is number => Number.isSafeInteger(value) && (value as number) >= 0;
const only = (held: Held, ...names: string[]) => Object.keys(held).every((name) => names.includes(name));

/** The id of a card, a thread or what else a stream names. */
export const isItem = (value: unknown): value is string => typeof value === "string" && /^[A-Za-z0-9][A-Za-z0-9_.:@/-]{0,255}$/.test(value);

const KINDS: readonly unknown[] = ["run", "thread", "schedule", "entry", "file"];
export const isSubject = (value: unknown): value is Subject => isObject(value) && only(value, "kind", "id") && KINDS.includes(value.kind) && isItem(value.id);

export const isEntry = (value: unknown, kind: "r" | "t"): value is string => typeof value === "string" && value.startsWith(`${kind}:`) && /^..\S+$/.test(value);

// A function's name in WIT's own grammar: an interface's, plain (`api`) or
// qualified (`model:chat/chat@1.0.0`), `#`, and the function's; or that of
// a function the world exports itself, alone.
const LABEL = "(?:[a-z][a-z0-9]*|[A-Z][A-Z0-9]*)(?:-(?:[a-z][a-z0-9]*|[A-Z][A-Z0-9]*))*";
const VERSION = "[0-9]+\\.[0-9]+\\.[0-9]+(?:-[0-9A-Za-z.-]+)?(?:\\+[0-9A-Za-z.-]+)?";
const FUNCTION = new RegExp(`^(?:(?:${LABEL}(?::${LABEL})+/${LABEL}(?:@${VERSION})?|${LABEL})#)?${LABEL}$`);
export const isFunction = (value: unknown): value is string => typeof value === "string" && value.length <= 512 && FUNCTION.test(value);

const OPERATION = /^[a-z][a-z0-9]*(?:_[a-z0-9]+)*\.[a-z][a-z0-9]*(?:_[a-z0-9]+)*$/;
/** An operation's name, `tool.action`, each part of at most 63 characters. */
export const isOperation = (value: unknown): value is string => typeof value === "string" && OPERATION.test(value) && value.split(".").every((part) => part.length <= 63);

function isAct(value: unknown): value is Act {
  if (!isObject(value) || !isItem(value.card)) return false;
  const { picked, words, set } = value;
  switch (value.act) {
    case "answer":
      return (
        only(value, "card", "act", "question", "picked", "words") &&
        typeof value.question === "string" &&
        value.question !== "" &&
        ("picked" in value || "words" in value) &&
        (!("picked" in value) || (Array.isArray(picked) && picked.length <= 8 && [...picked].every((nth) => count(nth) && nth < 8))) &&
        (!("words" in value) || (typeof words === "string" && [...words].length <= 4096))
      );
    case "dismiss":
      return only(value, "card", "act");
    case "change":
      return only(value, "card", "act", "set", "base") && isObject(set) && Object.keys(set).length > 0 && only(set, "title", "text", "params") && count(value.base);
    default:
      return false;
  }
}

/** Acts that stand or fall together: one or more, and no card twice. */
export const isActs = (value: unknown): value is Act[] =>
  Array.isArray(value) && value.length > 0 && [...value].every(isAct) && new Set(value.map(({ card }) => card)).size === value.length;

/** A key of what a frame keeps. */
export const isKey = (value: string): boolean => /^[A-Za-z0-9_.:/-]{1,128}$/.test(value);
/** The most a value a frame keeps or tells is, in bytes of its JSON. */
export const VALUE_BYTES = 3072;
export const bytesOf = (text: string): number => new TextEncoder().encode(text).length;

const isPlain = (value: object) => {
  const prototype: unknown = Object.getPrototypeOf(value);
  return prototype === null || Object.getPrototypeOf(prototype) === null;
};
const isCarried = (value: unknown) =>
  value === null ||
  typeof value === "string" ||
  typeof value === "boolean" ||
  (typeof value === "number" && Number.isFinite(value)) ||
  (typeof value === "object" && (Array.isArray(value) || isPlain(value)));
// JSON writes half of a surrogate pair as an escape of its own, and the home reads no such text.
const HALF = /(?:^|[^\\])(?:\\\\)*\\ud[89a-f]/;

/** A copy of `value` as JSON carries it, or nothing where it carries none: what is sent is what stood at the call. */
export function copyOf<Value>(value: Value): Value | undefined {
  try {
    return JSON.parse(JSON.stringify(value));
  } catch {
    return undefined;
  }
}

/**
 * `value` as its JSON, written once, or null where JSON does not carry it
 * as it is given: NaN, an infinity, undefined, a function, a symbol, a
 * bigint, a cycle, a hole, a `toJSON` or half of a surrogate pair.
 */
export function jsonOf(value: unknown): string | null {
  let whole = true;
  try {
    const text = JSON.stringify(value, function (this: Held, name: string, written: unknown) {
      if (written !== this[name] || !isCarried(written)) whole = false;
      return written;
    });
    return whole && !HALF.test(text) ? text : null;
  } catch {
    return null;
  }
}
