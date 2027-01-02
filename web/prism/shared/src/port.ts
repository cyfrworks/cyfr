// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What the application and its host say to each other over their one port,
// the same in a browser as in the CYFR app (contracts/vectors/host_bridge.json).
// Each says what these types have, and reads what the other says by checks of
// its own.

/** What a call is answered when it was not done: `prima::GateRejection` is the home's side, and contracts/vectors/rejection.json holds both. */
export const classes = [
  "unauthenticated", "forbidden", "confirmation_required", "setup_required", "invalid_argument", "not_found", "conflict", "stale",
  "rate_limited", "not_owner", "unavailable", "corrupt", "timeout", "cancelled", "uncertain", "internal",
] as const;

export const stages = ["surface", "known", "shaped", "who", "whose", "where", "may", "room", "fresh", "once", "recorded", "handler"] as const;

export type Class = (typeof classes)[number];
export type Stage = (typeof stages)[number];
/** Any but the one that names a card to be signed. */
export type Plain = Exclude<Class, "confirmation_required">;

/**
 * Why a call was not done: a reason, a sentence for a person, and where it
 * was refused. One of `confirmation_required` did nothing yet: its person
 * signs `card`, and the call is made again naming it.
 */
export type Rejection = { reason: string; message: string; stage: Stage } & (
  | { class: Plain }
  | { class: "confirmation_required"; card: string }
);

/** The parts of the settings, each by its name. */
export const SECTIONS = ["appearance", "credentials", "shares", "chats", "devices", "aqua", "programs", "servers", "registries", "usage", "people", "home"] as const;
export type Section = (typeof SECTIONS)[number];
/** The application's pages, each by its name. A host holds the one its person is on, and never anything of what the page shows. */
export const PAGES = ["thread", "entries", "automation", "files", ...SECTIONS.map((section) => `settings.${section}` as const)] as const;
export type Page = (typeof PAGES)[number];
/** Where in the application its person is: on which page, and in which thread. */
export type Whereabouts = { page: Page; thread?: string };

/** Nothing that gives anything to anybody, or throws anything away, is pressed this soon after it is shown. */
export const GUARD_MS = 400;

/** The most a draft is, as UTF-8: more than the longest message is, whatever it is written in. */
export const DRAFT_BYTES = 192 * 1024;

/** A file of a message's: the thread it is in, the message, and its place among that message's files. */
export type FileOf = { thread: string; message: string; index: number };
/** What a person saves: a file of their own, or one of a message's. */
export type Saved = { kind: "file"; path: string } | ({ kind: "attachment" } & FileOf);

/** The application to its host. `Args` is what each side holds a call's arguments to be. */
export type ToHost<Args extends object = object> =
  | { t: "op"; id: number; op: string; args: Args; idem: string }
  | { t: "sub"; id: number; stream: string; args: Args; cursor?: string; credit: number }
  | { t: "unsub"; id: number }
  | { t: "credit"; id: number; n: number }
  | { t: "asset"; id: number; thread: string; blob: string }
  /** Of an `asset` or a `host` that waits. */
  | { t: "cancel"; id: number }
  /** What its person has not sent yet, for the host to hold. */
  | { t: "draft"; draft: string }
  /** Which of its pages its person is on, and in which thread, where that is one's page and not today's, for the host to hold. */
  | ({ t: "page" } & Whereabouts)
  /** Whether something is there that its person has not seen, and never what: the tab says so in its title. */
  | { t: "unread"; unread: boolean }
  | { t: "host"; id: number; act: "secret_form"; arg?: string }
  | { t: "host"; id: number; act: "pair_form" | "share_form" | "security" | "homes" }
  /** To ask again the cards that were set aside. */
  | { t: "host"; id: number; act: "cards" }
  /** An address, or plain text. */
  | { t: "host"; id: number; act: "open_link" | "copy"; arg: string }
  | { t: "host"; id: number; act: "download"; arg: Saved }
  | { t: "host"; id: number; act: "pick"; arg: { accept: string[]; many: boolean } };

/** What an answer, a stream's item and a stream's end are. */
export type ToApp =
  | { t: "ret"; id: number; ok: unknown }
  | { t: "ret"; id: number; refusal: Rejection }
  | { t: "ev"; id: number; seq: string; data: unknown }
  | { t: "end"; id: number; reason: string };

/** The one home of the page, as its host tells the application of it. */
export interface Home<State extends string = "live" | "lost" | "locked" | "key_locked" | "mismatch" | "signed_out"> {
  /** The home's exact origin. */
  origin: string;
  /** As its person named it on the host's page. */
  name: string;
  /** Counts this home's sessions on this host. */
  epoch: number;
  /** The home's activation, as its last `ready` named it. */
  activation: string;
  state: State;
}

/** A call of the application's own that its person signed for and the home then refused, and why in the home's words: handed back to it once, so that what was filled in for it need not be typed again. */
export type Handed = { op: string; args: Record<string, unknown>; why: string };

/** The host to the application. `State` is how a home stands at that host. */
export type FromHost<State extends string = Home["state"]> =
  | { epoch: number; msg: ToApp }
  /**
   * Whenever anything of the home changes. What the first alone brings: a draft the host held, the page its person was on,
   * and that the host has a bar of its own. `led` is that a notice led them to the thread. `signed` is that something they
   * signed for is done, and `program` the program that one press added so.
   */
  | { t: "home"; home: Home<State>; bar?: true; draft?: string; page?: Page; thread?: string; led?: true; entry?: string; signed?: true; program?: string; refused?: Handed }
  /** That the host is asking, and how many cards wait: never what one says. */
  | { t: "sys_state"; open: boolean; waiting: number };
