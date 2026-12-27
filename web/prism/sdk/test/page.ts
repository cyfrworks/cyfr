// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A frame's page for the SDK's tests: its window, a clock a test moves, and
// the kernel's end of its port, which says what a test has it say.

import { readFileSync } from "node:fs";

import { type Page, connect } from "../src/cyfr.ts";

export type Json = Record<string, any>;

export const FRAME = "frm_01a09fee-045b-770b-b745-a62792bb8798";
export const THREAD = { kind: "workspace", id: "thr_01a09fee-045b-770b-b745-a62792bb8798", title: "Move the blog" };
export const CANVAS = {
  prefs: { document: { widgets: { runs: { on: true } }, canvas: {} }, revision: 3 },
  appearance: { mode: "dark", accent: "#6366f1", locale: "en-GB", time_zone: "Europe/Lisbon", safe_areas: { top: 0, right: 0, bottom: 0, left: 0 } },
  person: { name: "Ada" },
};

/** A vector of the shipped wire, by its path from the root. */
export const fixture = (path: string): Json => JSON.parse(readFileSync(new URL(`../../../../${path}`, import.meta.url), "utf8"));

/** Lets everything that was posted be heard, and every promise that is ready run. */
export async function settle(): Promise<void> {
  for (let turns = 0; turns < 4; turns++) await new Promise((resolve) => setImmediate(resolve));
}

/** A page whose parent is `parent`, and what posts a message to it. `of` is what else its window has. */
export function page(of: Partial<Page> = {}) {
  const parent = {};
  let heard: (event: MessageEvent) => void = () => {};
  let timers: { at: number; run: () => void }[] = [];
  let now = 0;
  let listens = 0;
  const window: Page = {
    parent,
    addEventListener: (_type, listener) => void ((heard = listener), listens++),
    removeEventListener: (_type, listener) => void (listener === heard && listens--),
    ...of,
  };
  const cyfr = connect(window, (ms, run) => {
    const timer = { at: now + ms, run };
    timers.push(timer);
    return () => void (timers = timers.filter((held) => held !== timer));
  });
  const post = (source: unknown, data: unknown, ports: MessagePort[]) => heard({ source, data, ports } as unknown as MessageEvent);
  /** Moves the page's clock on, and runs what falls due. */
  const pass = (ms: number) => {
    now += ms;
    const due = timers.filter(({ at }) => at <= now);
    timers = timers.filter(({ at }) => at > now);
    for (const { run } of due) run();
  };
  return { cyfr, parent, post, pass, listens: () => listens };
}

/** A page with its port, and the kernel's end of it. */
export function framed(handshake: Json = {}, of: Partial<Page> = {}) {
  const { cyfr, parent, post, pass } = page(of);
  const { port1: kernel, port2 } = new MessageChannel();
  const sent: Json[] = [];
  kernel.onmessage = ({ data }) => void sent.push(data);
  post(parent, { cyfr: "port", frame: FRAME, canvas: null, thread: null, subject: null, ...handshake }, [port2]);
  // A test that failed before it closed its port keeps nothing waiting.
  for (const port of [kernel, port2]) (port as unknown as { unref(): void }).unref();
  const say = (message: Json) => (kernel.postMessage(message), settle());
  /** What the page sent since this was last asked. */
  const said = async () => (await settle(), sent.splice(0));
  return { cyfr, pass, kernel, say, said };
}

/** A canvas's page, in its person's sight. */
export async function canvas(handshake: Json = {}) {
  const made = framed({ canvas: CANVAS, thread: THREAD, ...handshake });
  await made.say({ t: "told", on: "state", value: "live" });
  return made;
}
