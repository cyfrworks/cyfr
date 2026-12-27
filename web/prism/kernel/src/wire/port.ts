// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What the lower rings may say to the kernel over their one port each, and
// what they are told. A message that is none of these is dropped unread:
// the kernel takes shapes, never markup and never a name it does not know.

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
  | { t: "open_frame"; id: number; entry: string; binding: FrameBinding }
  | { t: "close_frame"; frame_id: string }
  | { t: "place_frame"; frame_id: string; rect: Rect; visible: boolean }
  | { t: "host"; id: number; act: "secret_form" | "pair_form" | "share_form" };

/** The kernel to the application. */
export type ToApp =
  | { t: "ret"; id: number; ok: unknown }
  | { t: "ret"; id: number; refusal: Rejection }
  | { t: "ev"; id: number; seq: string; data: unknown }
  | { t: "end"; id: number; reason: string }
  | { t: "sys_state"; open: boolean; waiting: number }
  | { t: "frame_verb"; frame_id: string; verb: "ready" | "title" | "close"; args: object };

/** A tincture's frame to the kernel. */
export type FromFrame =
  | { t: "verb"; verb: "ready" | "close"; args: Record<string, never> }
  | { t: "verb"; verb: "title"; args: { title: string } }
  | { t: "tell"; value: unknown }
  | { t: "invoke"; id: number; ref: string; fn: string; args: object }
  | { t: "request"; id: number; operation: string; args: object };

/** The home to a tincture's frame, through the kernel. */
export type ToFrame =
  | { t: "told"; value: unknown }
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

export const isFrameId = (value: unknown): value is string => typeof value === "string" && frameId.test(value);

function isBinding(value: unknown): value is FrameBinding {
  if (value === "tincture") return true;
  if (!isObject(value) || Object.keys(value).length !== 1) return false;
  return text(Object.hasOwn(value, "thread") ? value.thread : value.shared, 200);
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
/** What one side tells the other: a value alone, which nothing answers. */
const tells = (m: Held) => only(m, "t", "value") && m.value !== undefined;
const none = (args: unknown) => isObject(args) && Object.keys(args).length === 0;

/** `value` as a message of the application's, or nothing. */
export function readToKernel(value: unknown): ToKernel | undefined {
  return isObject(value) && fromApp(value) ? (value as ToKernel) : undefined;
}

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
      return only(m, "t", "id", "entry", "binding") && count(m.id) && text(m.entry, 200) && isBinding(m.binding);
    case "close_frame":
      return only(m, "t", "frame_id") && isFrameId(m.frame_id);
    case "place_frame":
      return only(m, "t", "frame_id", "rect", "visible") && isFrameId(m.frame_id) && isRect(m.rect) && typeof m.visible === "boolean";
    case "host":
      return only(m, "t", "id", "act") && count(m.id) && (m.act === "secret_form" || m.act === "pair_form" || m.act === "share_form");
    default:
      return false;
  }
}

/** `value` as a message of a frame's, or nothing. */
export function readFromFrame(value: unknown): FromFrame | undefined {
  return isObject(value) && fromFrame(value) ? (value as FromFrame) : undefined;
}

function fromFrame(m: Held): boolean {
  switch (m.t) {
    case "verb":
      if (!only(m, "t", "verb", "args")) return false;
      if (m.verb === "title") return isObject(m.args) && only(m.args, "title") && text(m.args.title, 200);
      return (m.verb === "ready" || m.verb === "close") && none(m.args);
    case "tell":
      return tells(m);
    case "invoke":
      return only(m, "t", "id", "ref", "fn", "args") && count(m.id) && text(m.ref, 200) && reagent.test(m.ref) && text(m.fn, 200) && isObject(m.args);
    case "request":
      return only(m, "t", "id", "operation", "args") && count(m.id) && text(m.operation, 200) && isObject(m.args);
    default:
      return false;
  }
}

/** `value` as what the home says to a frame, or nothing. */
export function readToFrame(value: unknown): ToFrame | undefined {
  return isObject(value) && toFrame(value) ? (value as ToFrame) : undefined;
}

function toFrame(m: Held): boolean {
  switch (m.t) {
    case "told":
      return tells(m);
    case "event":
      return only(m, "t", "id", "event") && count(m.id) && isObject(m.event);
    case "result":
      return only(m, "t", "id", "ok", "refusal") && count(m.id) && "ok" in m !== "refusal" in m;
    default:
      return false;
  }
}
