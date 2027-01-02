// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A kernel for the application's tests in plain Node: it answers each call
// as a test says, keeps the streams that are read, and holds what was asked
// of it.

import assert from "node:assert/strict";
import type { Follower, Kernel, PickedFile } from "../src/kernel.ts";
import type { Class, Saved } from "../../shared/src/port.ts";
import { Refused } from "../src/kernel.ts";
import { zone } from "../src/starting.ts";
import { checkedCall } from "../../test/checked-calls.ts";
import { painted } from "./page.ts";

type Json = Record<string, any>;

/** What `op` was called with. A message says by which clock it is sent, this screen's each time, which is held here and left out of the rest. */
export function given(op: string, args: Json): Json {
  if (op !== "message.send") return args;
  const { zone: by, ...rest } = args;
  assert.equal(by, zone());
  return rest;
}

export const refusal = (reason: string, message: string, cls: Class = "conflict") => {
  const said = { reason, message, stage: "handler" } as const;
  return new Refused(cls === "confirmation_required" ? { ...said, class: cls, card: "card_01a09fee-045b-770b-b745-a62792bb8703" } : { ...said, class: cls });
};

export class FakeKernel {
  readonly calls: [op: string, args: Json][] = [];
  readonly hosted: [act: string, arg?: string][] = [];
  readonly reading = new Map<string, Follower<any>>();
  /** Whoever reads a stream without following it, by the stream's name. */
  readonly heard = new Map<string, { item(item: unknown, seq: string): void }>();
  /** What each operation answers, or how it does. One with no answer here is refused. */
  answers: Record<string, unknown>;
  /** What a link, a copy and a form come to. */
  comes: Json = { state: "done" };
  picked: PickedFile[] = [];
  /** Whether the host asks its person something, and who hears that it is over. */
  asking = false;
  readonly over: (() => void)[] = [];
  asksNow(over: () => void): boolean {
    if (this.asking) this.over.push(over);
    return this.asking;
  }
  readonly picks: { accept: string[]; many: boolean }[] = [];
  /** What calls the last pick off. */
  picking: AbortSignal | undefined;
  draft(text: string): boolean {
    this.hosted.push(["draft", text]);
    return true;
  }
  async pick(arg: { accept: string[]; many: boolean }, called?: AbortSignal): Promise<PickedFile[]> {
    this.picks.push(arg);
    this.picking = called;
    return this.picked;
  }

  constructor(answers: Record<string, unknown> = {}) {
    this.answers = answers;
  }

  /** The kernel as the application's parts are given one. */
  get as(): Kernel {
    return this as unknown as Kernel;
  }

  /** The key each call was made under, where its caller gave one. */
  readonly keys: (string | undefined)[] = [];

  async call(op: string, args: Json, key?: string): Promise<unknown> {
    this.calls.push([op, args]);
    this.keys.push(key);
    const why = checkedCall(op, args);
    if (why) throw refusal("invalid_argument", why, "invalid_argument");
    const answer = this.answers[op];
    const said = await (typeof answer === "function" ? answer(args) : answer);
    if (said === undefined) throw refusal("not_offered_here", `There is no ${op} here.`, "not_found");
    if (said instanceof Error) throw said;
    return said;
  }

  /** The arguments `op` was called with, each time. */
  asked(op: string): Json[] {
    return this.calls.filter(([name]) => name === op).map(([, args]) => given(op, args));
  }

  follow(stream: string, subject: Json, on: Follower<any>): () => void {
    // A thread is followed for what is said in it, and for its tiles changing: the second by the stream's name before the thread.
    const key = stream === "tiles.changes" ? `${stream} ${subject.thread}` : (subject.thread ?? subject.run ?? stream);
    this.reading.set(key, on);
    return () => void (this.reading.get(key) === on && this.reading.delete(key));
  }

  /** What the host was told of whether something is unread. */
  readonly unreads: boolean[] = [];
  unread(unread: boolean): void {
    this.unreads.push(unread);
  }

  /** A stream that is read once and not followed: a canvas reads its own this way. */
  sub(stream: string, subject: Json, on: { item(item: unknown, seq: string): void }): () => void {
    this.calls.push([`sub ${stream}`, subject]);
    this.heard.set(stream, on);
    return () => {
      this.calls.push([`unsub ${stream}`, subject]);
      if (this.heard.get(stream) === on) this.heard.delete(stream);
    };
  }

  /** Has the home say something on a stream that is read so, by its name. */
  tells(stream: string, item: Json): void {
    this.heard.get(stream)?.item(item, "0");
  }

  async asset(thread: string, blob: string): Promise<never> {
    const why = checkedCall("canvas.asset", { thread, blob });
    if (why) throw refusal("invalid_argument", why, "invalid_argument");
    throw refusal("not_found", "There is no such asset here.", "not_found");
  }

  /** Has the home say something on a stream, by its thread, its run or its name, and the screen be drawn with it. */
  says(key: string, item: Json, seq: number): void {
    this.reading.get(key)?.item(item, String(seq));
    painted();
  }

  /** Has the home stop a stream, by the same: refused it says why. */
  stops(key: string, reason: string, message?: string): void {
    this.reading.get(key)?.end(reason, message);
    painted();
  }

  async openLink(url: string): Promise<boolean> {
    this.hosted.push(["open_link", url]);
    return true;
  }
  async copy(text: string): Promise<boolean> {
    this.hosted.push(["copy", text]);
    return true;
  }
  async download(file: Saved): Promise<boolean> {
    this.hosted.push(["download", file.kind === "file" ? file.path : `${file.thread} ${file.message} ${file.index}`]);
    return true;
  }
  async keyOf(service: string): Promise<Json> {
    this.hosted.push(["secret_form", service]);
    return this.comes;
  }
  async replace(entry: string): Promise<Json> {
    this.hosted.push(["secret_form", entry]);
    return this.comes;
  }

  async form(act: string): Promise<Json> {
    this.hosted.push([act]);
    return this.comes;
  }
}
