// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What people and the threads they share are called wherever one is chosen
// or named, for the kernel's forms and the application's alike: a person by
// the name they hold, a thread by its title, and two that read alike told
// apart. No id is said whole.

/** Everyone of a home by their id, each with the name they hold, or with none. */
export type Names = ReadonlyMap<string, string | undefined>;
/** One of the things to choose from: the value that is sent for it, and what it is called. */
export type Choice = [value: string, words: string];
/** A shared thread as its home lists it: `others` are the first of whoever else sits there, of the `seated`. */
export interface Sits {
  thread: string;
  kind?: "group" | "pair" | undefined;
  title?: string | undefined;
  others?: readonly string[] | undefined;
  seated?: number | undefined;
}

/** The fewest letters of an id that tell apart two people nothing else does. */
const TAIL = 4;
/** How many of those who sit somewhere one line names before it counts the rest. */
const FEW = 3;

const letters = (id: string) => id.replace(/^[a-z]+_/, "").replaceAll("-", "");
/** The end of `id` that none of `others` ends with, of `TAIL` letters at the least and never the whole of it. */
function tail(id: string, others: string[]): string {
  const [its, theirs] = [letters(id), others.map(letters)];
  for (let length = TAIL; length < its.length; length++) {
    const end = its.slice(-length);
    if (!theirs.some((other) => other.endsWith(end))) return end;
  }
  return its.slice(1);
}

/** What `person` is called among everyone `names` has. Whoever reads it is `mine`, and is taken for nobody else. */
export function called(person: string, names: Names, mine?: string): string {
  const name = names.get(person);
  const alike = [...names].filter(([other, theirs]) => other !== person && other !== mine && theirs === name).map(([other]) => other);
  const said = name === undefined ? "Someone" : `@${name}`;
  return name !== undefined && alike.length === 0 ? said : `${said} (…${tail(person, alike)})`;
}

/** Of the `all` others who sit somewhere, the first few of `some` and how many more there are, as one line: none where nobody else does. */
export function among(some: readonly string[], all: number, name: (person: string) => string): string | undefined {
  if (some.length === 0) return undefined;
  const few = some.slice(0, FEW);
  const named = few.map(name).join(", ");
  return all > few.length ? `${named} and ${all - few.length} more` : named;
}

/** What a shared thread is called that has no title, and whose others are not known. */
export const untitled = (thread: string): string => `Shared thread (…${thread.slice(-TAIL)})`;

/** `words` as they are read on a screen: a browser shows any space in an option as one, and a letter looks the same however its accent is spelled. */
export const asRead = (words: string): string => words.trim().replace(/\s+/g, " ").normalize("NFC");

/** When something was begun, as the id it was given then says: an id is a UUIDv7, whose first 48 bits are that time. */
export const begun = (id: string): string => new Date(parseInt(letters(id).slice(0, 12), 16)).toLocaleString(undefined, { dateStyle: "medium", timeStyle: "medium" });

/** Adds what `more` says to each of `these` that reads as another does. */
export function told<One extends { words: string }>(these: One[], more: (one: One) => string): void {
  for (const one of these.filter(({ words }) => these.filter((other) => asRead(other.words) === asRead(words)).length > 1)) one.words += more(one);
}

/** `threads` to choose among: each by its title, and two people's with whom. Those that read alike each say who else sits there, and where that is alike too, when they were begun. */
export function sharedThreads(threads: readonly Sits[], name: (person: string) => string): Choice[] {
  const these = threads.map(({ thread, kind, title, others = [], seated = 1 }) => {
    const [other] = kind === "pair" ? others : [];
    const seat = other === undefined ? undefined : name(other);
    return { thread, some: among(others, seated - 1, name), words: title === undefined ? (seat ?? untitled(thread)) : seat === undefined ? title : `${title}, with ${seat}` };
  });
  told(these, ({ some }) => (some === undefined ? "" : `, with ${some}`));
  told(these, ({ thread }) => `, begun ${begun(thread)}`);
  return these.map(({ thread, words }) => [thread, words]);
}

/** `choices` as they are shown beside what a picker says of itself, `own`, of which no two read alike: what still would is numbered, in an order that does not change with the list's. */
export function apart(choices: readonly Choice[], own: readonly string[]): readonly Choice[] {
  const read = choices.map(([of, words]): Choice => [of, asRead(words)]);
  const alike = new Map<string, string[]>();
  for (const [of, words] of read) alike.set(words, [...(alike.get(words) ?? []), of].sort());
  /** Every label there is: a number is given only where nobody else is called just that. */
  const taken = new Set([...own, ...alike.keys()]);
  const shown = new Map<string, string>();
  for (const [words, all] of [...alike].sort(([one], [other]) => (one < other ? -1 : 1))) {
    if (all.length === 1 && !own.includes(words)) continue;
    all.forEach((of, nth) => {
      const numbered = `${words} (${nth + 1} of ${all.length})`;
      let label = numbered;
      for (let more = 2; taken.has(label); more++) label = `${numbered} (${more})`;
      taken.add(label);
      shown.set(of, label);
    });
  }
  return read.map(([of, words]) => [of, shown.get(of) ?? words]);
}
