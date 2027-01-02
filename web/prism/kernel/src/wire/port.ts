// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What the application and its host say to each other over their one port,
// the same here as in the CYFR app (contracts/vectors/host_bridge.json).
// Every message names the epoch of its home's session. The kernel takes
// shapes, never markup and never a name it does not know: what is no
// message is refused for what is wrong with it, and does nothing.

import { utf8 } from "../bytes.ts";
import { serviceOf } from "../../../shared/src/services.ts";
import { type Rejection, refused, uuidv7 } from "./rejection.ts";

/** The most there is of each: of a message, in bytes of its JSON, and of what one holds. */
export const LIMITS = {
  message_bytes: 256 * 1024,
  message_depth: 64,
  // The one message that may be larger: a call, of its arguments and of what is beside them.
  args_bytes: 1024 * 1024,
  beside_bytes: 4096,
  draft_bytes: 192 * 1024,
  address_chars: 2048,
  copy_chars: 65_536,
  path_chars: 1024,
  accept: 16,
  download_bytes: 64_000_000,
  asset_bytes: 20_000_000,
  picked: 16,
  picked_bytes: 20_000_000,
  picked_together_bytes: 64_000_000,
};

/** The application to its host. */
export type ToHost =
  | { t: "op"; id: number; op: string; args: Record<string, unknown>; idem: string }
  | { t: "sub"; id: number; stream: string; args: Record<string, unknown>; cursor?: string; credit: number }
  | { t: "unsub"; id: number }
  | { t: "credit"; id: number; n: number }
  | { t: "asset"; id: number; thread: string; blob: string }
  /** Of an `asset` or a `host` that waits. */
  | { t: "cancel"; id: number }
  /** What its person has not sent yet, for the host to hold. */
  | { t: "draft"; draft: string }
  /** Which of its pages its person is on, and in which thread, where that is one's page and not today's, for the host to hold. */
  | ({ t: "page" } & Place)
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

/** The application's pages, each by its name. A host holds the one its person is on, and never anything of what the page shows. */
export const PAGES = [
  "thread", "entries", "automation", "files",
  "settings.appearance", "settings.credentials", "settings.shares", "settings.chats", "settings.devices", "settings.aqua", "settings.programs", "settings.servers", "settings.registries", "settings.usage", "settings.people", "settings.home",
] as const;
export type Page = (typeof PAGES)[number];
/** Where in the application its person is: on which page, and in which thread. */
export type Place = { page: Page; thread?: string };

/** What a person saves: a file of their own, or one attached to a message. */
export type Saved = { kind: "file"; path: string } | { kind: "attachment"; thread: string; message: string; index: number };

export type ToApp =
  | { t: "ret"; id: number; ok: unknown }
  | { t: "ret"; id: number; refusal: Rejection }
  | { t: "ev"; id: number; seq: string; data: unknown }
  | { t: "end"; id: number; reason: string };

/** The one home of this page, as the application is told it. `epoch` counts its sessions here. */
export type Home = { origin: string; name: string; epoch: number; activation: string; state: "live" | "lost" };

/** A call of the application's own that its person signed for and the home then refused, and why in the home's words: handed back to it once, so that what was filled in for it need not be typed again. */
export type Refused = { op: string; args: Record<string, unknown>; why: string };

/** The host to the application. */
export type FromHost =
  | { epoch: number; msg: ToApp }
  /** Whenever anything of the home changes. A draft it held comes with the first alone, and so do the page its person was on and that this host has a bar of its own. */
  | { t: "home"; home: Home; bar?: true; draft?: string; page?: Page; thread?: string; entry?: string; signed?: true; refused?: Refused }
  /** That the host is asking, and how many cards wait: never what one says. */
  | { t: "sys_state"; open: boolean; waiting: number };

/** What a host refuses by itself: the class of each reason, and its words. */
const FAULTS = {
  kernel_only: ["forbidden", "Only CYFR itself does that."],
  use_asset: ["invalid_argument", "That picture or 3D model couldn’t be loaded."],
  malformed: ["invalid_argument", "That request isn’t valid."],
  unsendable: ["invalid_argument", "That can’t be sent."],
  number_reused: ["invalid_argument", "That request was sent twice."],
  epoch_over: ["stale", "This page has started over since that was asked. Try again."],
  too_large: ["invalid_argument", "That is too large to send."],
  busy: ["rate_limited", "Too much at once. Try again in a moment."],
  card_open: ["conflict", "Answer the card first."],
  form_open: ["conflict", "Finish the page that is open first."],
  question_open: ["conflict", "Answer the bar at the top first."],
  not_granted: ["forbidden", "You can’t see this right now."],
  asset_corrupt: ["corrupt", "This file arrived damaged."],
  catalog_mismatch: ["unavailable", "This page doesn’t match this CYFR. Reload it."],
  uncertain: ["uncertain", "This CYFR’s answer was lost, so this may or may not have been done."],
} as const;
export type Fault = keyof typeof FAULTS;
export const faults = () => Object.keys(FAULTS) as Fault[];
export const fault = (reason: Fault): Rejection => refused(FAULTS[reason][0], reason, FAULTS[reason][1]);

type Held = Record<string, unknown>;

export const isObject = (value: unknown): value is Held =>
  typeof value === "object" && value !== null && !Array.isArray(value);
export const count = (value: unknown): value is number => Number.isSafeInteger(value) && (value as number) >= 0;
const text = (value: unknown, most: number): value is string => typeof value === "string" && value !== "" && [...value].length <= most;
const only = (held: Held, ...names: string[]) => Object.keys(held).every((name) => names.includes(name));
const is = (kind: RegExp) => (value: unknown): value is string => typeof value === "string" && kind.test(value);

const isThread = is(new RegExp(`^(?:thr|sth)_${uuidv7}$`));
export const isEntry = is(new RegExp(`^ent_${uuidv7}$`));
const isMessage = is(new RegExp(`^msg_${uuidv7}$`));
const isBlob = is(/^sha256:[0-9a-f]{64}$/);
/** A call's key as the home takes one: visible ASCII with no space, no longer than a key is. */
export const KEY = /^[\x21-\x7e]{1,128}$/;
/** An operation's name: `family.action`, each lowercase words of letters and digits with one `_` between them. */
export const OPERATION = /^[a-z][a-z0-9]*(?:_[a-z0-9]+)*\.[a-z][a-z0-9]*(?:_[a-z0-9]+)*$/;
/** The most characters of a name in the catalog. */
const NAME = 64;
/** A place in a stream as text: the digits of a number the home counts in 64 bits, written the one way. */
export const place = (value: unknown): value is string => typeof value === "string" && /^(0|[1-9]\d{0,19})$/.test(value) && BigInt(value) < 2n ** 64n;
/** Credit as the home counts it. */
const credit = (value: unknown) => count(value) && value <= 0xffff_ffff;

/**
 * A page a person may be sent to: `https`, or `http` on this computer
 * itself, with nobody's name in it, in the characters an address has (RFC
 * 3986) and in no other, so that what is said of it is where a browser goes.
 */
const PAGE = /^(?:https:\/\/(?:[\w-]{1,63}(?:\.[\w-]{1,63})*|\[[\da-fA-F:.]+\])|http:\/\/(?:localhost|127\.0\.0\.1|\[::1\]))(?::\d{1,5})?(?:[/?#][\x21-\x7e]*)?$/;
const isPage = (value: unknown) => text(value, LIMITS.address_chars) && PAGE.test(value) && !/["<>\\^`{|}]/.test(value) && URL.canParse(value);

/**
 * Why `value` is no message as it stands. A port carries far more than JSON
 * does, and what JSON would change, leave out or never end writing is no
 * part of one: undefined, NaN, a date, a map, half of a surrogate pair, a
 * list with a name in it, and what holds itself.
 */
function unfit(value: unknown): Fault | undefined {
  // Each part and each letter is a byte of its JSON at the least: what is more than the largest message is read no further.
  let parts = 0;
  const why = (part: unknown, deep: number): Fault | undefined => {
    parts += typeof part === "string" ? part.length + 1 : 1;
    if (parts > LIMITS.args_bytes + LIMITS.beside_bytes) return "too_large";
    if (typeof part === "string") return /\p{Surrogate}/u.test(part) ? "malformed" : undefined;
    if (typeof part !== "object" || part === null) return part === null || typeof part === "boolean" || Number.isFinite(part) ? undefined : "malformed";
    if (deep === LIMITS.message_depth) return "unsendable";
    const isList = Array.isArray(part);
    // A list's length is read before what is in it: one with nothing in it may say it is of billions.
    if (isList ? Object.keys(part).length !== part.length : Object.getPrototypeOf(part) !== Object.prototype) return "malformed";
    for (const [name, item] of Object.entries(part)) {
      const wrong = (isList ? undefined : why(name, deep)) ?? why(item, deep + 1);
      if (wrong) return wrong;
    }
    return undefined;
  };
  return why(value, 0);
}

const bytesOf = (value: unknown) => utf8(JSON.stringify(value) ?? "").length;

/** One message of the application's in `epoch`, or why it is none. */
export function readToHost(data: unknown, epoch: number): ToHost | Fault {
  const wrong = unfit(data);
  if (wrong) return wrong;
  if (!isObject(data) || !only(data, "epoch", "msg") || !count(data.epoch) || !("msg" in data)) return "malformed";
  const msg = data.msg as Held;
  const size = bytesOf(data);
  if (size > LIMITS.message_bytes) {
    const args = isObject(msg) && msg.t === "op" ? bytesOf(msg.args) : 0;
    if (args > LIMITS.args_bytes || size - args > LIMITS.beside_bytes) return "too_large";
  }
  if (data.epoch !== epoch) return "epoch_over";
  if (!isObject(msg) || !isToHost(msg)) return "malformed";
  return msg.t === "draft" && utf8(msg.draft as string).length > LIMITS.draft_bytes ? "too_large" : (msg as ToHost);
}

/** Whether `held` is a place, and nothing else but what is named `besides`. */
export const isPlace = (held: Held, ...besides: string[]): boolean =>
  only(held, ...besides, "page", "thread") && (PAGES as readonly unknown[]).includes(held.page) && (held.thread === undefined || (held.page === "thread" && isThread(held.thread)));

function isToHost(m: Held): boolean {
  if (m.t === "draft") return only(m, "t", "draft") && typeof m.draft === "string";
  if (m.t === "page") return isPlace(m, "t");
  if (m.t === "unread") return only(m, "t", "unread") && typeof m.unread === "boolean";
  if (!count(m.id)) return false;
  switch (m.t) {
    case "op":
      return only(m, "t", "id", "op", "args", "idem") && text(m.op, NAME) && isObject(m.args) && typeof m.idem === "string" && KEY.test(m.idem);
    case "sub":
      return only(m, "t", "id", "stream", "args", "cursor", "credit") && text(m.stream, NAME) && isObject(m.args) && (!("cursor" in m) || place(m.cursor)) && credit(m.credit);
    case "unsub":
    case "cancel":
      return only(m, "t", "id");
    case "credit":
      return only(m, "t", "id", "n") && credit(m.n);
    case "asset":
      return only(m, "t", "id", "thread", "blob") && isThread(m.thread) && isBlob(m.blob);
    case "host":
      return only(m, "t", "id", "act", "arg") && isAct(m.act, m.arg);
    default:
      return false;
  }
}

/** Whether `arg` is what `act` takes: nothing, for one of the host's own pages, but for the credential a secret is typed for, or the service a key is, by the name the host knows it by. */
function isAct(act: unknown, arg: unknown): boolean {
  switch (act) {
    case "secret_form":
      return arg === undefined || isEntry(arg) || serviceOf(arg) !== undefined;
    case "pair_form":
    case "share_form":
    case "security":
    case "homes":
    case "cards":
      return arg === undefined;
    case "open_link":
      return isPage(arg);
    case "copy":
      // A clipboard ends a text at a zero.
      return text(arg, LIMITS.copy_chars) && !arg.includes("\0");
    case "download":
      if (!isObject(arg)) return false;
      if (arg.kind === "file") return only(arg, "kind", "path") && text(arg.path, LIMITS.path_chars);
      return arg.kind === "attachment" && only(arg, "kind", "thread", "message", "index") && isThread(arg.thread) && isMessage(arg.message) && count(arg.index);
    case "pick":
      return isObject(arg) && only(arg, "accept", "many") && typeof arg.many === "boolean" && Array.isArray(arg.accept) && arg.accept.length <= LIMITS.accept && arg.accept.every((kind) => text(kind, 255));
    default:
      return false;
  }
}

/** Whether files of `sizes` are handed over by one `pick`. */
export const isWithinAPick = (sizes: number[]): boolean =>
  sizes.length <= LIMITS.picked && sizes.every((size) => size <= LIMITS.picked_bytes) && sizes.reduce((sum, size) => sum + size, 0) <= LIMITS.picked_together_bytes;
