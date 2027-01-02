// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import { Bridge } from "../src/app.ts";
import { Assets } from "../src/assets.ts";
import { Bar } from "../src/bar.ts";
import { Guard } from "../src/guard.ts";
import { Confirmations } from "../src/confirm.ts";
import { Forms } from "../src/forms.ts";
import type { Posted } from "../src/sync.ts";
import type { ToApp } from "../../shared/src/port.ts";
import type { FromHost } from "../src/wire/port.ts";
import { checkedCall } from "../../test/checked-calls.ts";
import { type FakeDocument, type FakeElement, FakeStore, type Json, SESSION, fakeDocument, settle, wiredWithMalformedCalls, known } from "./fakes.ts";
import "./gathered.ts";

/** A door for a call that answers each piece it is asked for as a test says. */
export class Door {
  /** Every piece that was asked for and not answered yet, in the order asked. */
  asked: { args: Json; signal: AbortSignal; answers(ok: boolean, answer: unknown): void }[] = [];
  /** How many were ever asked for. */
  count = 0;
  readonly post = (body: string, signal: AbortSignal) =>
    new Promise<Posted | undefined>((resolve) => {
      this.count++;
      const args = JSON.parse(body) as Json;
      const why = checkedCall("canvas.asset", args);
      if (why) return resolve({ ok: false, json: async () => ({ class: "invalid_argument", reason: "malformed_arguments", message: why, stage: "shaped" }) });
      const piece = { args, signal, answers: (ok: boolean, answer: unknown) => (this.asked.splice(this.asked.indexOf(piece), 1), resolve({ ok, json: async () => answer })) };
      this.asked.push(piece);
      // As a browser gives up a request that is called off.
      signal.addEventListener("abort", () => (this.asked = this.asked.filter((held) => held !== piece), resolve(undefined)));
    });
}

/** The application's bridge over a fake home in its first session, with everything the application was told. */
export function bridged({ agreed = true, malformedCalls = [] as string[] } = {}) {
  const document: FakeDocument = fakeDocument();
  const { sync, home, clock } = wiredWithMalformedCalls(...malformedCalls);
  sync.start();
  home.greet();
  /** What the application was told under an epoch, and what it was told of its host. */
  const told: ToApp[] = [];
  const said: FromHost[] = [];
  /** The bytes that were handed over, by the message they went with. */
  const handed: ArrayBuffer[][] = [];
  const drafts: string[] = [];
  const store = new FakeStore();
  const guard = known(new Guard(() => performance.now()));
  const card = { waits: false };
  const confirmations = new Confirmations(sync, store, "https://accounts.example", () => {}, () => {});
  confirmations.session(SESSION);
  const forms = new Forms(confirmations, () => card.waits, guard, { alone() {}, shown() {}, copy: async () => ({ ok: {} }), changed() {} });
  const bar = new Bar(guard, () => card.waits || forms.dialog.open, () => {});
  const door = new Door();
  const assets = new Assets(door.post, clock, 1_000_000);
  const aside = { asked: 0 };
  const copied: string[] = [];
  const saved: [name: string, bytes: Blob][] = [];
  const host = { refuses: false, copy: async (text: string) => (host.refuses ? Promise.reject(new Error("NotAllowedError")) : void copied.push(text)), save: (name: string, bytes: Blob) => void saved.push([name, bytes]) };
  const bridge = new Bridge({
    app: "app1",
    sync,
    calls: confirmations,
    forms,
    bar,
    assets,
    host,
    tell(message, bytes = []) {
      said.push(message);
      handed.push(bytes);
      if ("epoch" in message) told.push(message.msg);
    },
    draft: (draft) => void drafts.push(draft),
    page() {},
    cards: () => void aside.asked++,
    unread() {},
  });
  if (agreed) {
    bridge.raise(1);
    bridge.enable();
    assets.connected(true);
  }
  /** Says one message of the application's, in the epoch there is. */
  const says = (msg: unknown, epoch = 1) => bridge.heard({ epoch, msg });
  const sent = () => home.sent.slice(1);
  /** Answers the last thing that was asked of the home. */
  const answer = async (outcome: Json) => (home.say({ t: "ret", id: home.sent.at(-1)?.id, ...outcome }), await settle());
  return { bridge, says, assets, door, sync, home, told, said, handed, drafts, sent, document, forms, card, confirmations, store, clock, guard, aside, copied, saved, host, answer, bar: bar.element as unknown as FakeElement };
}
