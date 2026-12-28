// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The application starts on its transferred port while its home is still
// on the way: a subscription and a call wait for that home and keep their
// order when its epoch arrives.

import assert from "node:assert/strict";
import { test } from "node:test";

import { type FromApp, portTransport } from "../app/src/bridge.ts";
import { Kernel } from "../app/src/kernel.ts";
import { mount } from "../kernel/src/app.ts";
import { fakeDocument, settle, until } from "../kernel/test/fakes.ts";

test("the mounted application waits for its home before sending requests", { timeout: 5000 }, async (t) => {
  const stage = fakeDocument().createElement("main");
  const posted: FromApp[] = [];
  const mounted = mount(stage as unknown as HTMLElement, "app1", (message) => void posted.push(message as FromApp));
  t.after(() => mounted.unmount());
  const frame = stage.elements[0];
  assert.ok(frame);
  frame.dispatch("load");
  const port = frame.posted[0]?.ports[0];
  assert.ok(port);
  t.after(() => port.close());

  const app = new Kernel(portTransport(port));
  const thread = "thr_01a09fee-045b-770b-b745-a62792bb8798";
  const items: [unknown, string][] = [];
  const stop = app.sub("thread.events", { thread }, { item: (item, seq) => void items.push([item, seq]), end() {} });
  const threads = app.call("thread.list", {});
  await settle();
  assert.equal(posted.length, 0);

  mounted.tell({ t: "home", home: { origin: "https://home.example", name: "Home", epoch: 3, activation: "act_1", state: "live" } });
  await until(() => posted.length === 2);
  assert.deepEqual(posted.map(({ epoch, msg }) => [epoch, msg.t, "id" in msg && msg.id]), [[3, "sub", 1], [3, "op", 2]]);
  const turn = { turn: { state: "answered" } };
  mounted.tell({ epoch: 3, msg: { t: "ev", id: 1, seq: "12", data: turn } });
  mounted.tell({ epoch: 3, msg: { t: "ret", id: 2, ok: { threads: { threads: [] } } } });
  assert.deepEqual(await threads, { threads: { threads: [] } });
  assert.deepEqual(items, [[turn, "12"]]);
  stop();
  await until(() => posted.length === 3);
  assert.deepEqual(posted[2], { epoch: 3, msg: { t: "unsub", id: 1 } });
});
