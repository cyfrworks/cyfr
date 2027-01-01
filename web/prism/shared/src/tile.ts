// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The tile a CYFR is told by at a glance, wherever it is listed or open: two
// letters of its name on a colour of its address's. Two whose names begin
// alike are still told apart.

/** The first letters of the first two words of `name`, or of its one word, each a whole one. An apostrophe ends no word: "Hana’s bakery" is HB. */
function letters(name: string): string {
  const words = name.replace(/['\u2019\u02BC]/g, "").split(/[^\p{L}\p{N}]+/u).filter((word) => word !== "");
  return words.slice(0, 2).map((word) => [...word][0]).join("").toUpperCase() || "?";
}

/** The tile of the CYFR at `address`, called `name`: what stands on it, and its ground, on which white is read. */
export function tile(name: string, address: string): { letters: string; ground: string } {
  let sum = 0;
  for (const letter of address) sum = (sum * 31 + (letter.codePointAt(0) as number)) >>> 0;
  return { letters: letters(name), ground: `hsl(${sum % 360} 38% 30%)` };
}
