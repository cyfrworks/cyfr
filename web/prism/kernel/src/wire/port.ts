// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What the lower rings may say to the kernel over their one port each, and
// what they are told. A message that is none of these is dropped unread:
// the kernel takes shapes, never markup and never a name it does not know.

import type { Rejection } from "./rejection.ts";

export interface Rect {
  x: number;
  y: number;
  width: number;
  height: number;
}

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
  | { t: "host"; id: number; act: "secret_form" | "pair_form" }
  | { t: "host"; id: number; act: "share_form"; arg?: { subject: string } };

/** The kernel to the application. */
export type ToApp =
  | { t: "ret"; id: number; ok: unknown }
  | { t: "ret"; id: number; refusal: Rejection }
  | { t: "ev"; id: number; seq: string | number; data: unknown }
  | { t: "end"; id: number; reason: string }
  | { t: "sys_state"; open: boolean; waiting: number }
  | { t: "frame_verb"; frame_id: string; verb: "ready" | "title" | "close"; args: object };

/** A tincture's frame to the kernel. */
export type FromFrame =
  | { t: "verb"; verb: "ready" | "close"; args: Record<string, never> }
  | { t: "verb"; verb: "title"; args: { title: string } }
  | { t: "invoke"; id: number; ref: string; fn: string; args: object }
  | { t: "request"; id: number; operation: string; args: object };

/** The home to a tincture's frame, through the kernel. */
export type ToFrame =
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
const frameId = /^frm_[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const reagent = /^r:[a-z0-9][a-z0-9._-]*:[0-9A-Za-z][0-9A-Za-z.+-]*$/;

export const isFrameId = (value: unknown): value is string => typeof value === "string" && frameId.test(value);

function isBinding(value: unknown): value is FrameBinding {
  if (value === "tincture") return true;
  const [member, ...rest] = isObject(value) ? Object.keys(value) : [];
  return (member === "thread" || member === "shared") && rest.length === 0 && text((value as Held)[member], 200);
}

function isRect(value: unknown): value is Rect {
  return (
    isObject(value) &&
    only(value, "x", "y", "width", "height") &&
    [value.x, value.y, value.width, value.height].every((side) => typeof side === "number" && Number.isFinite(side))
  );
}

const fromApp: Record<string, (m: Held) => boolean> = {
  op: (m) => only(m, "t", "id", "op", "args", "idem") && count(m.id) && text(m.op, 200) && isObject(m.args) && text(m.idem, 200),
  sub: (m) =>
    only(m, "t", "id", "stream", "args", "cursor", "credit") &&
    count(m.id) &&
    text(m.stream, 200) &&
    isObject(m.args) &&
    (m.cursor === undefined || text(m.cursor, 200)) &&
    count(m.credit),
  unsub: (m) => only(m, "t", "id") && count(m.id),
  credit: (m) => only(m, "t", "id", "n") && count(m.id) && count(m.n),
  open_frame: (m) => only(m, "t", "id", "entry", "binding") && count(m.id) && text(m.entry, 200) && isBinding(m.binding),
  close_frame: (m) => only(m, "t", "frame_id") && isFrameId(m.frame_id),
  place_frame: (m) =>
    only(m, "t", "frame_id", "rect", "visible") && isFrameId(m.frame_id) && isRect(m.rect) && typeof m.visible === "boolean",
  host: (m) =>
    count(m.id) &&
    (m.act === "share_form"
      ? only(m, "t", "id", "act", "arg") && (m.arg === undefined || (isObject(m.arg) && only(m.arg, "subject") && text(m.arg.subject, 200)))
      : only(m, "t", "id", "act") && (m.act === "secret_form" || m.act === "pair_form")),
};

const none = (args: unknown) => isObject(args) && Object.keys(args).length === 0;
const fromFrame: Record<string, (m: Held) => boolean> = {
  verb: (m) =>
    only(m, "t", "verb", "args") &&
    (m.verb === "title"
      ? isObject(m.args) && only(m.args, "title") && text(m.args.title, 200)
      : (m.verb === "ready" || m.verb === "close") && none(m.args)),
  invoke: (m) =>
    only(m, "t", "id", "ref", "fn", "args") &&
    count(m.id) &&
    text(m.ref, 200) &&
    reagent.test(m.ref) &&
    text(m.fn, 200) &&
    isObject(m.args),
  request: (m) => only(m, "t", "id", "operation", "args") && count(m.id) && text(m.operation, 200) && isObject(m.args),
};

function read<Message>(shapes: Record<string, (m: Held) => boolean>, value: unknown): Message | undefined {
  if (!isObject(value) || typeof value.t !== "string" || !Object.hasOwn(shapes, value.t)) return undefined;
  return shapes[value.t]?.(value) ? (value as Message) : undefined;
}

/** `value` as a message of the application's, or nothing. */
export const readToKernel = (value: unknown) => read<ToKernel>(fromApp, value);

/** `value` as a message of a frame's, or nothing. */
export const readFromFrame = (value: unknown) => read<FromFrame>(fromFrame, value);

/** `value` as what the home says to a frame, or nothing. */
export function readToFrame(value: unknown): ToFrame | undefined {
  if (!isObject(value) || !count(value.id)) return undefined;
  const whole =
    value.t === "event"
      ? only(value, "t", "id", "event") && isObject(value.event)
      : value.t === "result" && only(value, "t", "id", "ok", "refusal") && "ok" in value !== "refusal" in value;
  return whole ? (value as ToFrame) : undefined;
}
