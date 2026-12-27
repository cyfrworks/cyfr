// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What the lower rings may say to the kernel over their one port each, and
// what they are told. A message that is none of these is dropped unread:
// the kernel takes shapes, never markup and never a name it does not know.

import { utf8 } from "../bytes.ts";
import { type Rejection, uuidv7 } from "./rejection.ts";

export type Rect = { x: number; y: number; width: number; height: number };

/** What a frame's data is: the tincture's own, a thread of the person's, or a shared thread. */
export type FrameBinding = "tincture" | { thread: string } | { shared: string };

/** The application to the kernel. */
export type ToKernel =
  | { t: "op"; id: number; op: string; args: object; idem: string }
  | { t: "sub"; id: number; stream: string; args: object; cursor?: string; credit: number }
  | { t: "unsub"; id: number }
  | { t: "credit"; id: number; n: number }
  | { t: "open_frame"; id: number; entry: string; binding: FrameBinding; subject?: Subject }
  | { t: "close_frame"; frame_id: string }
  | { t: "place_frame"; frame_id: string; rect: Rect; visible: boolean; posture?: "desk" | "hand"; covered?: Rect[] }
  | { t: "host"; id: number; act: "secret_form" | "pair_form" | "share_form" }
  /** An address, or plain text. */
  | { t: "host"; id: number; act: "open_link" | "copy"; arg: string }
  | { t: "host"; id: number; act: "download"; arg: Saved };

/** What a person saves: a file of their own, or one attached to a message. */
export type Saved = { kind: "file"; path: string } | { kind: "attachment"; thread: string; message: string; index: number };

/** The kernel to the application. */
export type ToApp =
  | { t: "ret"; id: number; ok: unknown }
  | { t: "ret"; id: number; refusal: Rejection }
  | { t: "ev"; id: number; seq: string; data: unknown }
  | { t: "end"; id: number; reason: string }
  | { t: "sys_state"; open: boolean; waiting: number }
  | { t: "frame_verb"; frame_id: string; verb: "ready" | "title" | "close" | "open" | "settings" | "show"; args: object };

/** What a tincture is opened on. */
export type Subject = { kind: "run" | "thread" | "schedule" | "entry" | "file"; id: string };

/** A tincture's frame to the kernel. The first are the kernel's to answer, and those from `tell` on the home's. */
export type FromFrame =
  | { t: "verb"; verb: "ready" | "close"; args: Record<string, never> }
  | { t: "verb"; verb: "title"; args: { title: string } }
  | { t: "verb"; verb: "open"; id: number; args: { ref: string; subject?: Subject } }
  | { t: "verb"; verb: "settings"; args: { page: string; ref?: string } }
  | { t: "verb"; verb: "show"; args: { file: string } }
  | { t: "credential"; id: number; name: string }
  | { t: "tell"; value: unknown }
  | { t: "invoke"; id: number; ref: string; fn: string; args: object }
  | { t: "request"; id: number; operation: string; args: object }
  | { t: "sub"; id: number; stream: string; subject: string | null }
  | { t: "unsub"; id: number }
  | { t: "put"; id: number; key: string; value: unknown; base: number; send: boolean }
  | { t: "card"; id: number; acts: object[] }
  | { t: "prefs"; id: number; document: object; base: number }
  | { t: "open_link"; id: number; card: string; revision: number; url: string };

/** What a frame hears of the screen it is on: what is said of its place is the kernel's, and the rest the home's. */
export type Told = "installed" | "canvas" | "subject" | "posture" | "covered" | "state";

/** The home to a tincture's frame, through the kernel. */
export type ToFrame =
  | { t: "told"; on: Told; value: unknown }
  | { t: "told"; value: unknown; from?: string; at?: string; revision?: number }
  | { t: "event"; id: number; event: object }
  | { t: "result"; id: number; ok: unknown }
  | { t: "result"; id: number; refusal: Rejection };

type Held = Record<string, unknown>;

export const isObject = (value: unknown): value is Held =>
  typeof value === "object" && value !== null && !Array.isArray(value);
export const count = (value: unknown): value is number => Number.isSafeInteger(value) && (value as number) >= 0;
const text = (value: unknown, most: number): value is string =>
  typeof value === "string" && value.length > 0 && value.length <= most;
const only = (held: Held, ...names: string[]) => Object.keys(held).every((name) => names.includes(name));
const frameId = new RegExp(`^frm_${uuidv7}$`);
const reagent = /^r:[a-z0-9][a-z0-9._-]*:[0-9A-Za-z][0-9A-Za-z.+-]*$/;

const isId = (kind: RegExp, value: unknown): value is string => typeof value === "string" && kind.test(value);
export const isFrameId = (value: unknown): value is string => isId(frameId, value);

const thread = new RegExp(`^thr_${uuidv7}$`);
const shared = new RegExp(`^sth_${uuidv7}$`);
/** A thread named as the other kind is neither: whose it is decides who may read what is drawn of it. */
function isBinding(value: unknown): value is FrameBinding {
  if (value === "tincture") return true;
  return isObject(value) && Object.keys(value).length === 1 && (isId(thread, value.thread) || isId(shared, value.shared));
}

function isRect(value: unknown): value is Rect {
  return (
    isObject(value) &&
    only(value, "x", "y", "width", "height") &&
    [value.x, value.y, value.width, value.height].every((side) => typeof side === "number" && Number.isFinite(side))
  );
}

/** A place in a stream as text: the digits of a number the home counts in 64 bits, written the one way. */
export const place = (value: unknown): value is string => typeof value === "string" && /^(0|[1-9]\d{0,19})$/.test(value) && BigInt(value) < 2n ** 64n;
/** Credit as the home counts it. */
const credit = (value: unknown) => count(value) && value <= 0xffff_ffff;
/** A call's key as the home takes one: visible ASCII with no space, no longer than a key is. */
export const KEY = /^[\x21-\x7e]{1,128}$/;
/** Whether `args` is an object with nothing in it. */
export const none = (args: unknown) => isObject(args) && Object.keys(args).length === 0;

/** The most a value a frame keeps or tells is, in bytes of its JSON, which all of its message is. */
const VALUE_BYTES = 3072;
const isValue = (value: unknown) => value !== undefined && utf8(JSON.stringify(value)).length <= VALUE_BYTES;

/** The most a message is read of, in its parts and the letters of its text: each is a byte of its JSON at the least, and a frame of `/sync` holds no more. */
const PARTS = 256 * 1024;
/** How deep a message goes. */
const DEPTH = 64;
/**
 * Whether `value` is JSON as it stands. A port carries far more than JSON
 * does, and what JSON would change, leave out or never end writing is no
 * part of a message: undefined, NaN, a date, a map, half of a surrogate
 * pair, a list with a name in it, and what holds itself.
 */
function isJson(value: unknown): boolean {
  let parts = 0;
  const holds = (part: unknown, deep: number): boolean => {
    parts += typeof part === "string" ? part.length + 1 : 1;
    if (parts > PARTS || deep > DEPTH) return false;
    if (typeof part === "string") return !/\p{Surrogate}/u.test(part);
    if (typeof part === "number") return Number.isFinite(part);
    if (typeof part !== "object" || part === null) return typeof part === "boolean" || part === null;
    // Spread, a hole in a list is undefined. Its length is read first: one with nothing in it may say it is of billions.
    if (Array.isArray(part)) return part.length <= PARTS && Object.keys(part).length === part.length && [...part].every((item) => holds(item, deep + 1));
    return Object.getPrototypeOf(part) === Object.prototype && Object.entries(part).every(([name, item]) => holds(name, deep) && holds(item, deep + 1));
  };
  return holds(value, 0);
}

const item = (value: unknown): value is string => typeof value === "string" && /^[A-Za-z0-9][A-Za-z0-9_.:@/-]{0,255}$/.test(value);
/** An operation's name: `family.action`, each lowercase words of letters and digits with one `_` between them. */
export const OPERATION = /^[a-z][a-z0-9]*(?:_[a-z0-9]+)*\.[a-z][a-z0-9]*(?:_[a-z0-9]+)*$/;
const SUBJECTS: readonly unknown[] = ["run", "thread", "schedule", "entry", "file"];
const isSubject = (value: unknown) => isObject(value) && only(value, "kind", "id") && SUBJECTS.includes(value.kind) && item(value.id);

/** `value` as an address a person may be sent to: a web page's, with no one's name in it. */
function isLink(value: unknown): boolean {
  const url = text(value, 4096) && /^https?:\/\//i.test(value) && URL.canParse(value) ? new URL(value) : null;
  return url !== null && url.username === "" && url.password === "";
}

const isSaved = (arg: Held) => arg.kind === "file" ? only(arg, "kind", "path") && text(arg.path, 1024) : arg.kind === "attachment" && only(arg, "kind", "thread", "message", "index") && (isId(thread, arg.thread) || isId(shared, arg.thread)) && item(arg.message) && count(arg.index);

/** What a change of a card sets. A card's parameters are whatever its canvas keeps there. */
const isEdit = (set: Held) => only(set, "title", "text", "params") && [set.title, set.text].every((words) => words === undefined || typeof words === "string");

/** One act on one card of a thread. What it says is the home's to judge. */
function isAct(value: unknown): value is { card: string } {
  if (!isObject(value) || !item(value.card)) return false;
  const { picked, words, set } = value;
  switch (value.act) {
    case "answer":
      return (
        only(value, "card", "act", "question", "picked", "words") &&
        text(value.question, 200) &&
        (picked !== undefined || words !== undefined) &&
        (picked === undefined || (Array.isArray(picked) && picked.length <= 8 && picked.every((nth) => count(nth) && nth < 8))) &&
        (words === undefined || (typeof words === "string" && [...words].length <= 4096))
      );
    case "dismiss":
      return only(value, "card", "act");
    case "change":
      return only(value, "card", "act", "set", "base") && isObject(set) && !none(set) && isEdit(set) && count(value.base);
    default:
      return false;
  }
}

/** Acts that stand or fall together: one or more, and no card twice. */
const isActs = (value: unknown) => Array.isArray(value) && value.length > 0 && value.every(isAct) && new Set(value.map(({ card }) => card)).size === value.length;

/** Reads a value as the message `is` knows, or as nothing. */
const reader = <Message>(is: (m: Held) => boolean) => (value: unknown): Message | undefined => (isObject(value) && is(value) ? (value as Message) : undefined);

/** `value` as a message of the application's, or nothing. */
export const readToKernel = reader<ToKernel>(fromApp);

function fromApp(m: Held): boolean {
  switch (m.t) {
    case "op":
      return only(m, "t", "id", "op", "args", "idem") && count(m.id) && text(m.op, 200) && isObject(m.args) && typeof m.idem === "string" && KEY.test(m.idem);
    case "sub":
      return (
        only(m, "t", "id", "stream", "args", "cursor", "credit") &&
        count(m.id) &&
        text(m.stream, 200) &&
        isObject(m.args) &&
        (m.cursor === undefined || place(m.cursor)) &&
        credit(m.credit)
      );
    case "unsub":
      return only(m, "t", "id") && count(m.id);
    case "credit":
      return only(m, "t", "id", "n") && count(m.id) && credit(m.n);
    case "open_frame":
      return only(m, "t", "id", "entry", "binding", "subject") && count(m.id) && text(m.entry, 200) && isBinding(m.binding) && (m.subject === undefined || isSubject(m.subject));
    case "close_frame":
      return only(m, "t", "frame_id") && isFrameId(m.frame_id);
    case "place_frame":
      return (
        only(m, "t", "frame_id", "rect", "visible", "posture", "covered") &&
        isFrameId(m.frame_id) &&
        isRect(m.rect) &&
        typeof m.visible === "boolean" &&
        (m.posture === undefined || m.posture === "desk" || m.posture === "hand") &&
        (m.covered === undefined || (Array.isArray(m.covered) && m.covered.length <= 64 && m.covered.every(isRect)))
      );
    case "host":
      if (!count(m.id)) return false;
      if (m.act === "secret_form" || m.act === "pair_form" || m.act === "share_form") return only(m, "t", "id", "act");
      if (!only(m, "t", "id", "act", "arg")) return false;
      return m.act === "open_link" ? isLink(m.arg) : m.act === "download" ? isObject(m.arg) && isSaved(m.arg) : m.act === "copy" && text(m.arg, 65_536);
    default:
      return false;
  }
}

/** `value` as a message of a frame's, or nothing. */
export const readFromFrame = reader<FromFrame>((m) => isJson(m) && fromFrame(m));

function fromFrame(m: Held): boolean {
  switch (m.t) {
    case "verb":
      return only(m, "t", "verb", "args", ...(m.verb === "open" ? ["id"] : [])) && isObject(m.args) && isVerb(m, m.args);
    case "credential":
      return only(m, "t", "id", "name") && count(m.id) && text(m.name, 80);
    case "tell":
      return only(m, "t", "value") && isValue(m.value);
    case "invoke":
      return only(m, "t", "id", "ref", "fn", "args") && count(m.id) && text(m.ref, 200) && reagent.test(m.ref) && text(m.fn, 512) && isObject(m.args);
    case "request":
      return only(m, "t", "id", "operation", "args") && count(m.id) && text(m.operation, 127) && OPERATION.test(m.operation) && isObject(m.args);
    case "sub":
      return only(m, "t", "id", "stream", "subject") && count(m.id) && text(m.stream, 200) && (m.subject === null || text(m.subject, 256));
    case "unsub":
      return only(m, "t", "id") && count(m.id);
    case "put":
      return (
        only(m, "t", "id", "key", "value", "base", "send") &&
        count(m.id) &&
        typeof m.key === "string" &&
        /^[A-Za-z0-9_.:/-]{1,128}$/.test(m.key) &&
        isValue(m.value) &&
        count(m.base) &&
        typeof m.send === "boolean"
      );
    case "card":
      return only(m, "t", "id", "acts") && count(m.id) && isActs(m.acts);
    case "prefs":
      return only(m, "t", "id", "document", "base") && count(m.id) && isObject(m.document) && count(m.base);
    case "open_link":
      return only(m, "t", "id", "card", "revision", "url") && count(m.id) && item(m.card) && count(m.revision) && isLink(m.url);
    default:
      return false;
  }
}

function isVerb(m: Held, args: Held): boolean {
  switch (m.verb) {
    case "ready":
    case "close":
      return none(args);
    case "title":
      return only(args, "title") && text(args.title, 200);
    case "open":
      return count(m.id) && only(args, "ref", "subject") && text(args.ref, 200) && /^t:\S+$/.test(args.ref) && (args.subject === undefined || isSubject(args.subject));
    case "settings":
      return only(args, "page", "ref") && text(args.page, 32) && /^[a-z][a-z0-9_]*$/.test(args.page) && (args.ref === undefined || item(args.ref));
    case "show":
      return only(args, "file") && typeof args.file === "string" && args.file !== "" && [...args.file].length <= 512;
    default:
      return false;
  }
}

/** `value` as what the home says to a frame, or nothing. */
export const readToFrame = reader<ToFrame>(toFrame);

function toFrame(m: Held): boolean {
  switch (m.t) {
    case "told":
      if (m.value === undefined) return false;
      if (m.on !== undefined) return only(m, "t", "on", "value") && (m.on === "installed" || m.on === "canvas" || m.on === "subject");
      return only(m, "t", "value", "from", "at", "revision") && [m.from, m.at].every((said) => said === undefined || typeof said === "string") && (m.revision === undefined || count(m.revision));
    case "event":
      return only(m, "t", "id", "event") && count(m.id) && isObject(m.event);
    case "result":
      return only(m, "t", "id", "ok", "refusal") && count(m.id) && "ok" in m !== "refusal" in m;
    default:
      return false;
  }
}
