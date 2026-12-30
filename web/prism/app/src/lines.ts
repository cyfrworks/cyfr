// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// How the lines of a text end. A field of several lines ends each of them its
// own way, so what was typed there gets the ends of the text it was begun with.

const ENDS = /\r\n?|\n/g;

/** `text` with each line ended as a field of several lines ends it. */
export const fielded = (text: string): string => text.replace(ENDS, "\n");

/** A line of the one text that is a line of the other, after those before it that are. */
interface Pair {
  before: number;
  after: number;
  last: Pair | undefined;
}

/** Lines of the one text and lines of the other, each from the first number to before the second. */
interface Stretch {
  before: [number, number];
  after: [number, number];
}
/** The most pairs of lines that read the same that are gone through at a time: about half a second's. */
const PAIRS = 10_000_000;

/** The longest run of lines that `before` and `after` both have in a stretch, or of those alone that each has there `once`. */
function run(before: string[], after: string[], { before: [from, to], after: [first, end] }: Stretch, once: boolean): Pair[] {
  /** Where each line stands in `after`, the last place first: of one line of `before` no run has two. */
  const places = new Map<string, number[]>();
  for (let at = end - 1; at >= first; at--) {
    const line = after[at] as string;
    const held = places.get(line);
    if (held) held.push(at);
    else places.set(line, [at]);
  }
  const counts = new Map<string, number>();
  for (let at = from; at < to; at++) counts.set(before[at] as string, (counts.get(before[at] as string) ?? 0) + 1);
  if (once) for (const [line, { length }] of places) if (length > 1 || counts.get(line) !== 1) places.delete(line);
  // Where that many read the same, each line stands for the one at its place.
  if ([...places].reduce((sum, [line, { length }]) => sum + length * (counts.get(line) ?? 0), 0) > PAIRS) return [];
  /** Of the runs of each length, the one that ends first. */
  const runs: Pair[] = [];
  for (let at = from; at < to; at++) {
    for (const place of places.get(before[at] as string) ?? []) {
      let [low, high] = [0, runs.length];
      while (low < high) {
        const middle = (low + high) >> 1;
        if ((runs[middle] as Pair).after < place) low = middle + 1;
        else high = middle;
      }
      if (runs[low]?.after !== place) runs[low] = { before: at, after: place, last: runs[low - 1] };
    }
  }
  const longest: Pair[] = [];
  for (let pair = runs.at(-1); pair; pair = pair.last) longest.push(pair);
  return longest.reverse();
}

/**
 * Which line of `before` each line of `after` is, or nothing where it is none of them, in the order of both. The lines
 * that both begin with and end with are each other's. What is between is told by the lines that each has there once,
 * and between two of those in the same way again, by all that are left.
 */
function same(before: string[], after: string[]): (number | undefined)[] {
  const found: (number | undefined)[] = after.map(() => undefined);
  /** Takes the lines that both begin with and end with in a stretch as each other's, and answers what is left between. */
  const between = ({ before: [from, to], after: [first, end] }: Stretch): Stretch => {
    while (from < to && first < end && before[from] === after[first]) found[first++] = from++;
    while (from < to && first < end && before[to - 1] === after[end - 1]) found[--end] = --to;
    return { before: [from, to], after: [first, end] };
  };
  const left = between({ before: [0, before.length], after: [0, after.length] });
  let [from, first] = [left.before[0], left.after[0]];
  for (const anchor of [...run(before, after, left, true), { before: left.before[1], after: left.after[1] }]) {
    const gap = between({ before: [from, anchor.before], after: [first, anchor.after] });
    for (const pair of run(before, after, gap, false)) found[pair.after] = pair.before;
    if (anchor.after < left.after[1]) found[anchor.after] = anchor.before;
    [from, first] = [anchor.before + 1, anchor.after + 1];
  }
  return found;
}

/**
 * `now`, which a field that held `text` says, with its lines ended as those of
 * `text` are. A line that nobody touched keeps its own end. One that is new or
 * changed has the end of the line it stands for, or else of the one before it.
 */
export function endedAs(text: string, now: string): string {
  const ends = text.match(ENDS) ?? [];
  const [first = "\n"] = ends;
  if (ends.every((end) => end === first)) return now.replaceAll("\n", first);
  const lines = now.split("\n");
  const was = same(fielded(text).split("\n"), lines);
  /** The first line of `text`, from each line on, that is there still: those before it are the ones that others stand for. */
  const still: number[] = [];
  for (let at = lines.length - 1, next = ends.length + 1; at >= 0; at--) still[at] = next = was[at] ?? next;
  let [stood, end, ended] = [-1, first, ""];
  lines.slice(0, -1).forEach((line, at) => {
    const before = end;
    const isLeft = was[at] === undefined && stood + 1 >= (still[at] as number);
    if (!isLeft) {
      stood = was[at] ?? stood + 1;
      // The last line of `text` has no end.
      end = ends[stood] ?? before;
    }
    // Two that come to stand together would read as one end, and a line be lost.
    if (at > 0 && line === "" && before === "\r" && end === "\n") end = "\r\n";
    ended += line + end;
  });
  return ended + lines.at(-1);
}
