// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import { Bridge } from "../src/app.ts";
import { Bar } from "../src/bar.ts";
import { Guard } from "../src/cards.ts";
import { Confirmations } from "../src/confirm.ts";
import { Forms } from "../src/forms.ts";
import { Frames } from "../src/frames.ts";
import type { ToApp } from "../src/wire/port.ts";
import { type FakeDocument, type FakeElement, FakeStore, type Json, fakeDocument, settle, wired } from "./fakes.ts";
import "./gathered.ts";

/** The application's bridge over a fake home, with everything the application was told. */
export function bridged() {
  const document: FakeDocument = fakeDocument();
  const { sync, home, clock } = wired();
  sync.start();
  home.greet();
  const told: ToApp[] = [];
  const stage = document.createElement("main");
  Object.assign(stage, { clientWidth: 1000, clientHeight: 700 });
  const store = new FakeStore();
  const guard = new Guard(() => performance.now());
  const card = { waits: false };
  const confirmations = new Confirmations(sync, store, "https://accounts.example", () => {});
  const forms = new Forms(confirmations, () => card.waits, guard);
  const frames = new Frames(stage as unknown as HTMLElement, { send: (frameId, msg) => sync.frame(frameId, msg), tell: (message) => void told.push(message), credential: async () => false }, new Bar(guard, () => card.waits || forms.dialog.open));
  const copied: string[] = [];
  const saved: [name: string, bytes: Blob][] = [];
  const host = { refuses: false, copy: async (text: string) => (host.refuses ? Promise.reject(new Error("NotAllowedError")) : void copied.push(text)), save: (name: string, bytes: Blob) => void saved.push([name, bytes]) };
  const bridge = new Bridge({ sync, calls: confirmations, frames, forms, host, tell: (message) => void told.push(message) });
  const sent = () => home.sent.slice(1);
  /** Answers the last thing that was asked of the home. */
  const answer = async (outcome: Json) => (home.say({ t: "ret", id: home.sent.at(-1)?.id, ...outcome }), await settle());
  const bar = frames.bar.element as unknown as FakeElement;
  return { bridge, frames, home, told, sent, stage, forms, card, confirmations, store, clock, guard, copied, saved, host, answer, bar };
}
