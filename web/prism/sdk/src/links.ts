// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The links of a text, for a page to draw each where it stands
// (tests/fixtures/prose_links.json). A word is a run of the text between
// Unicode's White_Space characters. It loses the punctuation that opens it,
// is cut at its first backslash, and loses the punctuation that ends it; it
// is a link when what is left begins `http://` or `https://`, names a host
// and names no user.

/** A link and its place: `text.slice(start, end)` is `url`. */
export interface Link {
  url: string;
  start: number;
  end: number;
}

const WORDS = /[^\t\n\v\f\r \u0085\u00A0\u1680\u2000-\u200A\u2028\u2029\u202F\u205F\u3000]+/g;
const OPENS = /^[([<"']+/;
const AFTER_BACKSLASH = /\\[\s\S]*$/;
const ENDS = /[.,;:!?)\]>"']+$/;
const LINK = /^https?:\/\/(?:\[[^\]/]*\]|[^:[\]/?#@]+)(?::[0-9]*)?(?:[/?#]|$)/i;

export function links(text: string): Link[] {
  if (typeof text !== "string" || /\p{Surrogate}/u.test(text)) return [];
  return [...text.matchAll(WORDS)].flatMap(({ 0: word, index }) => {
    const opens = OPENS.exec(word)?.[0].length ?? 0;
    const url = word.slice(opens).replace(AFTER_BACKSLASH, "").replace(ENDS, "");
    const start = index + opens;
    return LINK.test(url) ? [Object.freeze({ url, start, end: start + url.length })] : [];
  });
}
