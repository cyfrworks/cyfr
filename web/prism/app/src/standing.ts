// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a page knows of a program that a person's Aqua may use, from whatever
// is heard of it in whatever order: which one the list has, what it said as it
// was asked, what was done with it here, and what came of that. From that
// alone follows how it stands, whether it is to be asked once more, and what
// its person does next. What is known is of a program at its revision, and
// whoever asks by this (`standings.ts`) forgets it with the session.

import type { Program, ProgramInstallAnswer, ProgramModelsAnswer, ProgramStatusAnswer, Unanswered } from "./gen/program.ts";
import type { Keyed } from "./keyed.ts";
import { knownOf } from "../../shared/src/setups.ts";
import { quoted } from "../../shared/src/names.ts";

export type Tone = "good" | "warn" | "bad" | "wait";
/** One way a program stands. */
interface Way {
  /** What it is called. */
  says: string;
  /** How that is coloured, which nothing is decided by. */
  tone?: Tone;
  /** It is installed, as far as it said: there is something to sign in to. */
  isThere?: true;
  /** Whether it answers whoever asks it: it does, it does not, or that is not known of one that stands so. */
  answers?: boolean;
  /** Its person has something to do about it, which they may have done elsewhere since: it is asked again soon. */
  isUndone?: true;
}
/** Every way a program stands, and all that follows from each. */
const WAYS = {
  asking: { says: "Checking…" },
  installing: { says: "Installing…", answers: false },
  missing: { says: "Not installed", answers: false, isUndone: true },
  blocked: { says: "Can’t run", tone: "bad", answers: false },
  outdated: { says: "Needs an update", tone: "warn", answers: false, isUndone: true },
  unversioned: { says: "Can’t tell its version", tone: "warn", isUndone: true },
  no_answer: { says: "No answer", tone: "warn", isUndone: true },
  unsaid: { says: "Not known yet", isThere: true, isUndone: true },
  signed_in: { says: "Ready", tone: "good", isThere: true, answers: true },
  key: { says: "Ready", tone: "good", isThere: true, answers: true },
  not_needed: { says: "Ready", tone: "good", isThere: true, answers: true },
  signed_out: { says: "Needs sign-in", tone: "warn", isThere: true, answers: false, isUndone: true },
  unknown: { says: "Sign-in unconfirmed", tone: "warn", isThere: true, isUndone: true },
  // It cannot say whether it is signed in, and answered one of the crew as whom it is signed in now.
  answered: { says: "Ready", tone: "good", isThere: true, answers: true },
  no_folder: { says: "Keeps no folder", tone: "warn", answers: false },
} as const satisfies Record<string, Way>;
export type State = keyof typeof WAYS;
const wayOf = (state: State): Way => WAYS[state];

/** How a program stands by its own word, or by the home's while it is installed. */
export interface Stands {
  state: State;
  version?: string | undefined;
  /** The plan it is signed in with, where it names one. */
  plan?: string | undefined;
  /** What stands in the way, in words. */
  why?: string | undefined;
  /** It can be installed or brought up to date from here. Where it cannot, its person does that at its terminal. */
  isInstallable?: boolean | undefined;
}

/** What an act came to, where it was not done or changed nothing. It is said beside how the program stands: that is as it was, or as it says by then. */
export interface Came {
  says: string;
  /** It was done: nothing stands in the way. */
  isDone?: true;
  /** What its person has to do first, where that is known: sign in to it, or do it by hand. */
  first?: "sign_in" | "by_hand" | undefined;
}

/** The models a program has, as it lists them. */
export type Models = Extract<ProgramModelsAnswer, { models: unknown }>["models"];

/** Each look and each act has a number as it begins, and no two have one. */
export type Step =
  /** The list has it, at this revision. */
  | { listed: number }
  /** It is to be asked how it stands: it was not for a while. */
  | { wanted: true }
  /** It is asked, and what came of that one: how it stood at a revision, or nothing where nobody could ask it. */
  | { looks: number }
  | { saw: number; as?: { revision: number; stands: Stands; at: number } | undefined }
  /** Something is done with it that takes a while, and what came of that one where nothing else tells it. */
  | { acts: number }
  | { did: number; came?: Came | undefined }
  /** It may stand in another way since, by what was done here: somebody was at its terminal, or asks anew. Where it `isBare`, its folder was emptied. */
  | { changed: true; isBare?: boolean }
  /** It is asked for its models, and what came of that one: those it lists, or why it lists none where its driver says that. */
  | { asks: number }
  | { named: number; models?: Models | undefined; why?: Stands | undefined }
  /** The home is asked whether it answered one of the crew since anybody may have signed in to it anew, and what came of that one: nothing, where that could not be read. */
  | { crew: number }
  | { heard: number; isAnswered?: boolean | undefined };

/** What is known of one program. */
export interface Course {
  readonly revision: number;
  /** How it stands, as far as anybody asked since it may have become another, and when that was. */
  readonly stands?: (Stands & { readonly at: number }) | undefined;
  readonly came?: Came | undefined;
  /** The look and the act that go on. What comes of any other counts for nothing. */
  readonly looks?: number | undefined;
  readonly acts?: number | undefined;
  /** It is to be asked once more, as soon as nothing goes on with it. */
  readonly isOwed: boolean;
  /** Of one that cannot say whether it is signed in, and of no other: whether it answered one of the crew, as far as the home said since it may have become another, and the asking for that which goes on. */
  readonly isAnswered?: boolean | undefined;
  readonly crew?: number | undefined;
  /** The models it listed, or none, once the asking of this number came back. They go with how it stood: where it was asked that again since, they are of before. */
  readonly models?: { readonly asked: number; readonly lists?: Models | "none" | undefined; readonly isOld?: boolean } | undefined;
}

/** One of which nothing is known but that it is there. */
export const listedAt = (revision: number): Course => ({ revision, isOwed: false });

/** Has it stand so from here on. What the crew said is of the state it was said of: it goes with that, and with the version. */
function standingAs(is: Course, stands: NonNullable<Course["stands"]>): Course {
  const isSame = is.stands?.state === stands.state && is.stands.version === stands.version;
  return { ...is, stands, ...(!(isSame && stands.state === "unknown") && { isAnswered: undefined, crew: undefined }) };
}

/** Nothing goes on with it, and nothing is to be asked of it: what is known of it is how it stands. */
export const isAtRest = ({ looks, acts, crew, isOwed }: Course): boolean => looks === undefined && acts === undefined && crew === undefined && !isOwed;

export function after(is: Course, step: Step): Course {
  // It may have become another: what was asked before counts for nothing, and it is asked anew.
  const anew = { looks: undefined, models: undefined, isAnswered: undefined, crew: undefined, isOwed: true };
  // A list that was read before the last one says nothing new. At a later revision it is another program, whatever is done with the one before.
  if ("listed" in step) return step.listed > is.revision ? { ...is, ...anew, revision: step.listed, stands: undefined, came: undefined } : is;
  // That it was up to date is of then.
  if ("wanted" in step) return { ...is, isOwed: true, came: is.came?.isDone ? undefined : is.came };
  if ("changed" in step) return { ...is, ...anew, came: undefined, ...(step.isBare && { stands: undefined }) };
  if ("looks" in step) return { ...is, looks: step.looks, isOwed: false };
  if ("acts" in step) return { ...is, ...anew, acts: step.acts, came: undefined };
  if ("did" in step) return step.did === is.acts ? { ...is, ...anew, acts: undefined, came: step.came } : is;
  if ("crew" in step) return is.stands?.state === "unknown" ? { ...is, crew: step.crew } : is;
  if ("heard" in step) return step.heard === is.crew ? { ...is, crew: undefined, isAnswered: step.isAnswered ?? is.isAnswered } : is;
  if ("asks" in step) return { ...is, models: { ...is.models, asked: step.asks, isOld: is.models?.lists !== undefined } };
  if ("named" in step) {
    if (step.named !== is.models?.asked) return is;
    const { models, why } = step;
    // Asked for its models it may say what it could not as it was asked whether it is signed in.
    const now = why && is.stands?.state === "unknown" ? standingAs(is, { ...is.stands, ...why }) : is;
    return { ...now, models: { asked: step.named, lists: models ?? "none" } };
  }
  if (step.saw !== is.looks) return is;
  const { as } = step;
  // Nobody could ask it: it is to be asked still.
  if (!as) return { ...is, looks: undefined, isOwed: true };
  const { stands, at, revision } = as;
  // It may be a later one than the list had: that is another program. Of an earlier one nothing is heard here any more, once the list has a later.
  const now = revision > is.revision ? after(is, { listed: revision }) : is;
  // What models it has was asked before this look, or after that began. Those it listed before are there until it lists others, as long as it stands the same.
  const { models } = now;
  const isSame = now.stands?.state === stands.state && now.stands.version === stands.version;
  const old = isSame && models?.lists !== undefined ? { ...models, isOld: true } : undefined;
  return { ...standingAs(now, { ...stands, at }), looks: undefined, isOwed: is.isOwed, models: models && models.asked > step.saw ? models : old };
}

/** How long what a program said is taken for how it stands: a sign-in may end at its maker's at any time. What its person has still to do for it they may have done elsewhere since. */
const KEPT_MS = 10 * 60_000;
const UNDONE_MS = 30_000;
/** Whether it is to be asked, as whoever looks at it at `now` would have it. */
export const isStale = ({ stands, isAnswered, looks, acts, isOwed }: Course, now: number): boolean =>
  looks === undefined && acts === undefined && !isOwed && (!stands || stands.state === "installing" || now - stands.at > (wayOf(stands.state).isUndone && !isAnswered ? UNDONE_MS : KEPT_MS));

/** How a program stands, as a page says it. */
export interface Standing extends Stands {
  /** It is asked once more: what stands here is how it stood before. */
  isAsked: boolean;
  came?: Came | undefined;
}
/** How `program` stands by what is known of it. */
export function standingOf(is: Course | undefined, { revision, folder }: Pick<Program, "revision" | "folder">): Standing {
  if (!("kept" in folder)) return { state: "no_folder", isAsked: false, why: "Nothing can be installed and no sign-in is kept. Give it a folder under Programs: open Settings in its row, then press Change." };
  // Of an older one than the page has nothing is known here.
  if (!is || is.revision < revision) return { state: "asking", isAsked: true };
  const { at: _, ...as } = is.stands ?? { at: 0, state: "asking" as const };
  if (is.acts !== undefined) return { ...as, state: "installing", why: undefined, isAsked: false };
  // Before the home said whether it answered anybody, nothing is unconfirmed.
  const isWaiting = as.state === "unknown" && is.isAnswered === undefined && is.crew !== undefined;
  const state = as.state === "unknown" && is.isAnswered ? "answered" : as.state;
  return { ...as, state, came: is.came, isAsked: state !== "installing" && (is.looks !== undefined || is.isOwed || isWaiting || state === "asking") };
}

const BY_HAND = "It can’t be installed or updated from here. Do it in its terminal, following its maker’s instructions.";
/** The same of one that is not there at all: its terminal has nothing to run, and only one that is set up anew is installed here. */
const NOT_HERE = "It can’t be installed from here. Remove it, then add it with Set up.";
const NOT_DONE: Record<Extract<ProgramInstallAnswer, { not_done: unknown }>["not_done"]["why"], Came> = {
  failed: { says: "The install or update failed. Check that it can connect to its maker’s hosts and that its folder has room, then try again." },
  signed_out: { says: "Sign in to it first, then try again.", first: "sign_in" },
  unsupported: { says: BY_HAND, first: "by_hand" },
};
/** What a program said, between marks as its own. */
const itSaid = (says: string) => says && `It said: ${quoted(says, says.length)}`;
/** What an install of the program called `title` came to, which stood as it `was` before. What it changed is seen by how the program stands. */
export function cameOf(answer: ProgramInstallAnswer, title: string, was?: State): Came | undefined {
  if ("done" in answer) return answer.done.did === "unchanged" ? { says: was === "outdated" ? `No newer version of ${title} was found.` : `${title} is up to date.`, isDone: true } : undefined;
  const { why, says } = answer.not_done;
  const not = NOT_DONE[why];
  return { ...not, says: [not.says, itSaid(says)].filter(Boolean).join(" ") };
}

/** How a program stands that did not answer, by why it did not: its driver says that apart from the program's words. */
const UNANSWERED: Record<Unanswered["why"], State> = { signed_out: "signed_out", missing: "missing", outdated: "outdated", blocked: "blocked", failed: "no_answer" };
export const unansweredBy = ({ why, says }: Unanswered): Stands => ({ state: UNANSWERED[why], why: itSaid(says) });
/** What a program says of itself, as one way of standing. */
export function standsBy({ is, version, account, installs, updates }: Extract<ProgramStatusAnswer, { status: unknown }>["status"]): Stands {
  const of = (isInstallable: boolean) => ({ version, isInstallable, ...(!isInstallable && { why: BY_HAND }) });
  switch (is) {
    case "installing":
      return { state: "installing", version };
    case "missing":
      return { state: "missing", ...of(installs), ...(!installs && { why: NOT_HERE }) };
    case "outdated":
      return { state: "outdated", ...of(updates) };
    case "blocked":
      return { state: "blocked", version, why: "Under Programs, open Settings in its row and empty its folder, then install it again." };
    case "unknown":
      return { state: "unversioned", version };
    case "available":
      return { state: account?.is ?? "unsaid", version, plan: account?.plan, isInstallable: updates };
  }
}

/** The way `standing` is said to stand: one that is asked is said to be, and one that cannot say whether it is signed in, and answers either way, is ready. */
const shownAs = ({ state, isAsked }: Pick<Standing, "state" | "isAsked">, { command }: Pick<Program, "command">): State =>
  isAsked ? "asking" : state === "unknown" && knownOf(command)?.isFree ? "not_needed" : state;
/** The word for how a program stands, and the plan where it names one. One that needs no sign-in says so. */
export function says(standing: Standing, program: Pick<Program, "command">): { word: string; tone?: Tone } {
  const { says: word, tone } = wayOf(shownAs(standing, program));
  const { state, plan, isAsked } = standing;
  const by = isAsked ? undefined : state === "signed_in" ? plan : state === "key" ? "your API key" : undefined;
  return { word: by ? `${word} · ${by}` : word, ...(tone && { tone }) };
}
/** Whether `program` answers as it stood when it was asked last: it does, it does not, or that is not known. */
const answers = (standing: Standing, program: Pick<Program, "command">): boolean | undefined => wayOf(shownAs({ ...standing, isAsked: false }, program)).answers;
/** Whether an Aqua is answered by a program that stands so, as far as the program said last. */
export const isReady = (standing: Standing | undefined, program: Pick<Program, "command">) => standing !== undefined && answers(standing, program) === true;
/** Whether a program that stands so is installed, as far as it said: there is something to sign in to. */
export const isThere = (state: State): boolean => wayOf(state).isThere === true;

/** What a person does next about a program: the one button of its row. */
export type Act = "install" | "update" | "sign_in" | "ask" | "aqua";
const ACTS: Record<Act, string> = { install: "Install", update: "Update", sign_in: "Sign in", ask: "Refresh", aqua: "Ask Aqua" };
/** What is to be done next about `program` as it stands. `isUsed` is whether the person's Aqua uses it: then one that cannot say whether it is signed in is asked something. */
export function nextOf({ state, isInstallable, came }: Standing, program: Pick<Program, "command">, isUsed: boolean): { act: Act; says: string } | undefined {
  const next = (act: Act, says: string | false | undefined = undefined) => ({ act, says: says || ACTS[act] });
  switch (state) {
    case "missing":
    case "outdated":
      if (came?.first === "sign_in") return next("sign_in");
      if (isInstallable === false || came?.first === "by_hand") return undefined;
      return state === "outdated" ? next("update") : next("install", came && !came.isDone && "Install again");
    case "signed_out":
      return next("sign_in");
    case "unknown":
      return knownOf(program.command)?.isFree ? undefined : next(isUsed ? "aqua" : "sign_in");
    case "no_answer":
    case "unsaid":
    case "unversioned":
      return next("ask");
    default:
      return undefined;
  }
}

/**
 * How an Aqua stands, which every page says in its own words:
 * - `unread`: what it uses was not read yet, and nothing is said of it.
 * - `unset`: nobody of the crew is it yet.
 * - `own`: its model is asked where nobody here knows, which its person set up themselves.
 * - `ready`: a key goes to its model, or its program said that it answers.
 * - `away`: no program runs on this CYFR now.
 * - `asking`: its program is asked how it stands, and nothing is known of it yet.
 * - `cannot`: what it uses answers nobody as it stands: its program, or a model that no key goes to.
 * - `unsure`: its program may answer, and cannot say.
 */
export type AquaIs = "unread" | "unset" | "own" | "ready" | "away" | "asking" | "cannot" | "unsure";
export interface AquaStands {
  is: AquaIs;
  /** How what it uses stands in a word, and its tone: its program's own where it uses one. */
  word: string;
  tone?: Tone;
}
/** Whether an Aqua that stands so has something to answer by, once that is known. */
export const isSet = (is: AquaIs): boolean | undefined => (is === "unread" ? undefined : is !== "unset");
/** Whether something may come of asking an Aqua that stands so. */
export const mayAnswer = (is: AquaIs): boolean => is === "ready" || is === "own" || is === "unsure";
/**
 * How an Aqua stands by what it `uses`, which is nothing before that was read: a model by a key, a model that is asked where
 * nobody here knows, which its person set up themselves (`undefined`), or a program, which is there and `stands` so.
 */
export function aquaStands(uses: { is: Keyed | undefined } | undefined, program: Program | undefined, stands: Standing | undefined): AquaStands {
  const no: AquaStands = { is: "unset", word: "Not set up" };
  if (!uses) return { is: "unread", word: "" };
  const { is } = uses;
  if (!is) return { is: "own", word: "" };
  if ("nobody" in is) return no;
  // Whoever is the Aqua has it set up, whether or not what they use answers now: a key that is gone, or a program that is.
  if (!("program" in is)) return is.fits ? { is: "ready", word: "Ready", tone: "good" } : { is: "cannot", word: "No key", tone: "warn" };
  if (!program) return { is: "cannot", word: "Program removed", tone: "warn" };
  if (!stands) return { is: "away", word: "Not ready", tone: "warn" };
  const can = answers(stands, program);
  const { word, tone } = says(stands, program);
  // That it is ready is said of the Aqua, whatever plan its program is signed in with.
  return { is: stands.state === "asking" ? "asking" : can === undefined ? "unsure" : can ? "ready" : "cannot", word: can && !stands.isAsked ? "Ready" : word, ...(tone && { tone }) };
}
