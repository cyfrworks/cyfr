// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A kernel for the application's tests in plain Node: it answers each call
// as a test says, keeps the streams that are read, and holds what was asked
// of it.

import type { Follower, FrameBinding, Kernel, Placing, Saved, Subject } from "../src/kernel.ts";
import { Refused } from "../src/kernel.ts";

type Json = Record<string, any>;

export const refusal = (reason: string, message: string, cls = "conflict") => new Refused({ class: cls, reason, message, stage: "handler" });

export class FakeKernel {
  readonly calls: [op: string, args: Json][] = [];
  readonly hosted: [act: string, arg?: string][] = [];
  readonly frames: [what: string, ...with_: unknown[]][] = [];
  readonly reading = new Map<string, Follower<any>>();
  /** Whoever reads a stream without following it, by the stream's name. */
  readonly heard = new Map<string, { item(item: unknown, seq: string): void }>();
  /** What each operation answers, or how it does. One with no answer here is refused. */
  answers: Record<string, unknown>;
  /** What a link, a copy and a form come to. */
  comes: Json = { state: "done" };
  #frame = 0;

  constructor(answers: Record<string, unknown> = {}) {
    this.answers = answers;
  }

  /** The kernel as the application's parts are given one. */
  get as(): Kernel {
    return this as unknown as Kernel;
  }

  async call(op: string, args: Json): Promise<unknown> {
    this.calls.push([op, args]);
    const answer = this.answers[op];
    const said = await (typeof answer === "function" ? answer(args) : answer);
    if (said === undefined) throw refusal("not_offered_here", `There is no ${op} here.`, "not_found");
    if (said instanceof Error) throw said;
    return said;
  }

  /** The arguments `op` was called with, each time. */
  asked(op: string): Json[] {
    return this.calls.filter(([name]) => name === op).map(([, args]) => args);
  }

  follow(stream: string, subject: Json, on: Follower<any>): () => void {
    const key = subject.thread ?? subject.run ?? stream;
    this.reading.set(key, on);
    return () => void (this.reading.get(key) === on && this.reading.delete(key));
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

  async asset(): Promise<never> {
    throw refusal("not_found", "There is no such asset here.", "not_found");
  }

  /** Has the home say something on a stream, by its thread, its run or its name. */
  says(key: string, item: Json, seq: number): void {
    this.reading.get(key)?.item(item, String(seq));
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
  async form(act: string): Promise<Json> {
    this.hosted.push([act]);
    return this.comes;
  }

  async openFrame(entry: string, binding: FrameBinding, subject?: Subject): Promise<Json> {
    this.frames.push(["open", entry, binding, ...(subject ? [subject] : [])]);
    if (this.answers["frame.open"] instanceof Error) throw this.answers["frame.open"];
    return { frame_id: `frm_${++this.#frame}`, entry, title: `Title of ${entry}` };
  }
  closeFrame(frame: string): void {
    this.frames.push(["close", frame]);
  }
  placeFrame(frame: string, placing: Placing): void {
    this.frames.push(["place", frame, placing]);
  }
}
