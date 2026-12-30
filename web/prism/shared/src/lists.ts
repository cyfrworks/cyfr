// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A list as a person types it into one field, for the kernel's forms and the
// application's alike. This folder is the one place both read from. It
// imports nothing.

/** How a list stands in a field, and how what is typed there is read again. */
export interface Typed {
  /** `kept` as the field shows it. */
  shown(kept: readonly string[]): string;
  /** What `typed` names. A field that still says what it showed of `kept` names exactly that, whatever is in it. */
  read(typed: string, kept?: readonly string[]): string[];
}

const typed = (between: string, split: (text: string) => string[]): Typed => ({
  shown: (kept) => kept.join(between),
  read: (text, kept) => (kept && text === kept.join(between) ? [...kept] : split(text).filter(Boolean)),
});

/** Words between spaces or commas, for what holds neither: a host, a method. */
export const byWords = typed(", ", (text) => text.split(/[\s,]+/));
/** Words between spaces, for what may hold a comma: a scope. */
export const bySpaces = typed(" ", (text) => text.split(/\s+/));
/** One on each line, whatever else is in it: a comma belongs to a path. */
export const byLines = typed("\n", (text) => text.split("\n").map((line) => line.trim()));
