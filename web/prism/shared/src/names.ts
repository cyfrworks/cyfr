// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What people and the threads they share are called wherever one is chosen
// or named, for the kernel's forms and the application's alike: a person by
// the name they hold, a thread by who sits in it and its title, and two that
// read alike told apart. No id is said whole.

/** How soon a name is asked for again while the home has none of somebody: it asks a registry about whoever just came in. After the last of these it is `AGAIN_MS`. */
export const SOON_MS = [2_000, 10_000, 60_000];
/** How long after the names were read they are read again. */
export const AGAIN_MS = 5 * 60_000;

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
/** How many letters of an account's id a host's own line ends with. */
const LINE = 8;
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

/** The end of an account's id, by which people tell two apart. */
const idEnd = (person: string): string => `…${letters(person).slice(-LINE)}`;
/** An account as a host says who is signed in: by the name it holds, where it holds one, and always by the end of its id, which tells apart two that are called the same and two that are called nothing, unless their ids end alike. */
export const account = (person: string, name: string | undefined): string => `${name === undefined ? "" : `@${name} `}(${idEnd(person)})`;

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
const untitled = (thread: string): string => `Shared thread (…${thread.slice(-TAIL)})`;

/** `words` as they are read on a screen: a browser shows any space in an option as one, and a letter looks the same however its accent is spelled. */
export const asRead = (words: string): string => words.trim().replace(/\s+/g, " ").normalize("NFC");

/** What nobody sees in a text, or what turns it around: control and format characters, what a screen draws nothing for, and the blank of Braille. */
const UNSEEN = /[\p{Cc}\p{Cf}\p{Default_Ignorable_Code_Point}\u2800]/gu;
/** A title somebody wrote, as it is compared and shown everywhere: on one line, and nothing in it that nobody sees. None where nothing is left. */
export const titled = (title: string | undefined): string | undefined => (title === undefined ? undefined : asRead(title.replace(/[\s\u2028\u2029]/g, " ").replace(UNSEEN, "")) || undefined);

/** The most characters of what somebody wrote that are said between marks, and compared, with a sign where it goes on: a card of the home's has room for no more. */
const MOST_QUOTED = 120;
/** What reads as two marks, or more, wherever it stands: ours, those of other hands and scripts, and primes. */
const DOUBLE = String.raw`\u{22}\u{2ba}\u{2dd}\u{2ee}\u{2f5}-\u{2f6}\u{5f4}\u{1cd3}\u{201c}-\u{201f}\u{2033}-\u{2034}\u{2036}-\u{2037}\u{2057}\u{275d}-\u{275e}\u{2760}\u{2e42}\u{3003}\u{301d}-\u{301f}\u{ff02}\u{1f676}-\u{1f678}`;
/** What reads as one mark by itself, as an apostrophe is in a name, and as ours where it stands beside another. */
const SINGLE = String.raw`\u{27}\u{60}\u{b4}\u{2b9}\u{2bb}-\u{2bf}\u{2c8}\u{2ca}-\u{2cb}\u{2f4}\u{374}\u{384}\u{55a}-\u{55b}\u{55d}\u{5f3}\u{7f4}-\u{7f5}\u{1fbd}\u{1fbf}\u{1fef}\u{1ffd}-\u{1ffe}\u{2018}-\u{201b}\u{2032}\u{2035}\u{275b}-\u{275c}\u{275f}\u{2cff}\u{a78b}-\u{a78c}\u{ff07}\u{ff40}`;
const MARKS = new RegExp(`[${DOUBLE}${SINGLE}]+`, "gu");
const APOSTROPHE = new RegExp(`^[${SINGLE}]$`, "u");

/** `text` between marks, with nothing in it that reads as one of them and no more than `most` characters: whatever somebody wrote there is taken for no other words. None where nothing of it is seen. */
const withinMarks = (text: string | undefined, most = MOST_QUOTED): string | undefined => {
  const seen = titled(text);
  if (seen === undefined) return undefined;
  const all = [...seen];
  const said = all.length <= most ? seen : `${all.slice(0, most - 1).join("")}…`;
  return `“${said.replace(MARKS, (run) => (APOSTROPHE.test(run) ? run : "'"))}”`;
};

/** What somebody else wrote as it is said among other words, a name or up to `most` characters of what a program said: whatever it is, it is taken for none of them, and ends no sentence. By itself, in a field or a row, it stands as it is. */
export const quoted = (name: string, most?: number): string => withinMarks(name, most) ?? "No name";

/** When `id` was given, in milliseconds: it is a UUIDv7, whose first 48 bits are that time. */
export const givenAt = (id: string): number => parseInt(letters(id).slice(0, 12), 16);
/** When something was begun, as the id it was given then says. */
export const begun = (id: string): string => new Date(givenAt(id)).toLocaleString(undefined, { dateStyle: "medium", timeStyle: "medium" });

/** Adds what `more` says to each of `these` that reads as another does. */
export function told<One extends { words: string }>(these: One[], more: (one: One) => string): void {
  for (const one of these.filter(({ words }) => these.filter((other) => asRead(other.words) === asRead(words)).length > 1)) one.words += more(one);
}

/**
 * `threads` to choose among. Each says first what kind it is and who else sits
 * in it, as the home has them, and then its title, as a title: whatever
 * somebody wrote there is taken for no person. Those that read alike say when
 * they were begun, and are numbered where that is the same too: no two stand
 * anywhere in the same words.
 */
export function sharedThreads(threads: readonly Sits[], name: (person: string) => string): readonly Choice[] {
  const these = threads.map(({ thread, kind, title, others = [], seated = 1 }) => {
    const who = among(others, seated - 1, name);
    const sits = kind === "pair" ? `With ${who ?? "one person"} alone` : `Group with ${who ?? "nobody else"}`;
    const called = withinMarks(title);
    return { thread, words: called === undefined ? sits : `${sits}: ${called}` };
  });
  told(these, ({ thread }) => `, begun ${begun(thread)}`);
  return apart(these.map(({ thread, words }) => [thread, words]));
}

/** What something is called whose name shows nothing. */
const NAMELESS = "No name";
/**
 * What each of `choices` is called wherever it stands: as its name is seen, and
 * with a number where another's is seen the same, in an order that does not
 * change with the list's. No number is one that something else is called by, of
 * them or of what a picker says of itself, `own`. A row, an option, a button or
 * what is said aloud of one is made with that, and never with the name it was
 * given: so no two of them are told apart by something nobody sees. What a home
 * has spelled out already is `seen` as it is.
 */
export function apart(choices: readonly Choice[], own: readonly string[] = [], seen: (words: string) => string = (words) => titled(words) ?? NAMELESS): readonly Choice[] {
  const read = choices.map(([of, words]): Choice => [of, seen(words)]);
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

/** `credentials`, each by its id and its name, as they are called among other words: by their names between marks, with a number behind them where another reads alike. */
export const lendable = (credentials: readonly Choice[]): readonly Choice[] => apart(credentials.map(([entry, name]) => [entry, quoted(name)]));

/** What both rings say where the app is locked because this computer's keyring is, and not the computer. */
export const KEYRING_LOCKED = "This computer’s keyring is locked. Unlock it to continue.";
