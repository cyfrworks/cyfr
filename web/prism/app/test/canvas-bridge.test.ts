// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The application's bridge to its host: every message under the epoch of
// its one home, on a browser's port and on a native channel alike, and
// bytes inside the answer that carries them.

import assert from "node:assert/strict";
import { test } from "node:test";

import { DRAFT_BYTES, type Home, HostBridge, type Transport, portTransport } from "../src/bridge.ts";
import { type Native, carried, nativeTransport } from "../src/host/tauri.ts";
import { Kernel, Refused } from "../src/kernel.ts";

const home = (more: Partial<Home> = {}): Home => ({ origin: "https://home.example", name: "Home", epoch: 3, activation: "act_1", state: "live", ...more });

function bridged() {
  const posted: any[] = [];
  let hear: (message: unknown) => void = () => {};
  const transport: Transport = { post: (message) => void posted.push(message), listen: (heard) => (hear = heard) };
  const homes: [Home, object][] = [];
  const states: [boolean, number][] = [];
  const bridge: HostBridge = new HostBridge(transport, { home: (told, more) => void homes.push([told, more]), heard: (message) => kernel.heard(message) });
  const kernel = new Kernel((message) => bridge.post(message as never), { sysState: (open, waiting) => void states.push([open, waiting]), frameVerb: () => {} });
  return { bridge, kernel, posted, homes, states, host: (message: unknown) => hear(message) };
}

test("every message names the epoch of this realm's one home, and what is posted before the host names one waits for it", async () => {
  const { bridge, kernel, posted, homes, host } = bridged();
  const asked = kernel.call("thread.list", {});
  assert.deepEqual(posted, []);
  host({ t: "home", home: home(), draft: "half a sentence" });
  assert.deepEqual(homes, [[home(), { draft: "half a sentence", restarted: false }]]);
  assert.equal(posted.length, 1);
  const { epoch, msg } = posted.at(-1) as unknown as { epoch: number; msg: { t: string; id: number; op: string } };
  assert.deepEqual([epoch, msg.t, msg.op, bridge.home?.epoch], [3, "op", "thread.list", 3]);
  host({ epoch: 3, msg: { t: "ret", id: msg.id, ok: { threads: { threads: [] } } } });
  assert.deepEqual(await asked, { threads: { threads: [] } });
});

test("nothing is delivered under an epoch that is over, and a new session's messages go out under its own", async () => {
  const { kernel, posted, host } = bridged();
  host({ t: "home", home: home() });
  const items: unknown[] = [];
  kernel.sub("thread.events", { thread: "thr_1" } as never, { item: (item) => void items.push(item), end: (reason) => void items.push(reason) });
  const { msg } = posted[0] as { msg: { id: number } };
  host({ epoch: 3, msg: { t: "ev", id: msg.id, seq: "1", data: "of this epoch" } });
  host({ epoch: 2, msg: { t: "ev", id: msg.id, seq: "2", data: "of one that is over" } });
  host({ epoch: 4, msg: { t: "ev", id: msg.id, seq: "3", data: "of one that has not begun" } });
  assert.deepEqual(items, ["of this epoch"]);

  host({ epoch: 3, msg: { t: "end", id: msg.id, reason: "session" } });
  host({ t: "home", home: home({ epoch: 4 }) });
  void kernel.call("thread.list", {}).catch(() => {});
  assert.deepEqual([items, (posted.at(-1) as { epoch: number }).epoch], [["of this epoch", "session"], 4]);
  // An earlier home's word, come late, does not take the realm back.
  host({ t: "home", home: home({ epoch: 3 }) });
  void kernel.call("thread.list", {}).catch(() => {});
  assert.equal((posted.at(-1) as { epoch: number }).epoch, 4);
});

test("a home that restarted is told as such, its draft comes with the first word of it alone, and what the host asks is counted and never said", () => {
  const { homes, states, host } = bridged();
  host({ t: "home", home: home(), draft: "kept" });
  host({ t: "home", home: home({ state: "lost" }), draft: "not the first" });
  host({ t: "home", home: home({ activation: "act_2" }) });
  assert.deepEqual(homes.map(([{ state, activation }, more]) => [state, activation, more]), [["live", "act_1", { draft: "kept", restarted: false }], ["lost", "act_1", { restarted: false }], ["live", "act_2", { restarted: true }]]);
  host({ t: "sys_state", open: true, waiting: 2 });
  assert.deepEqual(states, [[true, 2]]);
});

test("a draft is handed to the host as it is, the newest replacing the one before, and one over 64 KiB is not handed over", () => {
  const { bridge, posted, host } = bridged();
  host({ t: "home", home: home() });
  assert.equal(bridge.draft("half a sentence"), true);
  assert.deepEqual(posted.at(-1), { epoch: 3, msg: { t: "draft", draft: "half a sentence" } });
  assert.equal(bridge.draft("é".repeat(DRAFT_BYTES / 2)), true);
  assert.equal(bridge.draft(`${"é".repeat(DRAFT_BYTES / 2)}x`), false);
  assert.equal(posted.length, 2);
});

test("an asset is asked for by thread and hash, and its bytes come inside the answer that carries its number", async () => {
  const { kernel, posted, host } = bridged();
  host({ t: "home", home: home() });
  const blob = `sha256:${"ab".repeat(32)}`;
  const asked = kernel.asset("thr_1", blob);
  const { msg } = posted[0] as { msg: { t: string; id: number; thread: string; blob: string } };
  assert.deepEqual([msg.t, msg.thread, msg.blob], ["asset", "thr_1", blob]);
  const bytes = Uint8Array.from([1, 2, 3]).buffer;
  host({ epoch: 3, msg: { t: "ret", id: msg.id, ok: { media: "glb", size: 3, bytes } } });
  assert.deepEqual(await asked, { media: "glb", size: 3, bytes });

  const refused = kernel.asset("thr_1", blob);
  host({ epoch: 3, msg: { t: "ret", id: (posted[1] as { msg: { id: number } }).msg.id, refusal: { class: "integrity", reason: "asset_corrupt", message: "That file did not arrive whole.", stage: "host" } } });
  await assert.rejects(refused, (error) => error instanceof Refused && error.refusal.reason === "asset_corrupt");
});

test("a browser's port and a native channel carry the same messages", async () => {
  const sent: unknown[] = [];
  const port = { postMessage: (message: unknown) => void sent.push(message), start: () => void sent.push("started"), onmessage: null as ((event: MessageEvent) => void) | null };
  const browser = portTransport(port);
  const heard: unknown[] = [];
  browser.listen((message) => heard.push(message));
  browser.post({ epoch: 1, msg: { t: "unsub", id: 4 } });
  port.onmessage?.({ data: { t: "sys_state", open: false, waiting: 0 } } as MessageEvent);
  assert.deepEqual([sent, heard], [["started", { epoch: 1, msg: { t: "unsub", id: 4 } }], [{ t: "sys_state", open: false, waiting: 0 }]]);

  const invoked: [string, Record<string, unknown>][] = [];
  const channels: { onmessage: (message: unknown) => void }[] = [];
  const native: Native = {
    invoke: async (command, args) => void invoked.push([command, args]),
    Channel: class {
      onmessage: (message: unknown) => void = () => {};
      constructor() {
        channels.push(this);
      }
    },
  };
  const app = nativeTransport(native);
  const told: unknown[] = [];
  app.listen((message) => told.push(message));
  app.post({ epoch: 1, msg: { t: "unsub", id: 4 } });
  assert.deepEqual(invoked, [["bridge_listen", { channel: channels[0] }], ["bridge_post", { message: { epoch: 1, msg: { t: "unsub", id: 4 } } }]]);
  channels[0]?.onmessage({ epoch: 1, msg: { t: "end", id: 4, reason: "session" } });
  assert.deepEqual(told, [{ epoch: 1, msg: { t: "end", id: 4, reason: "session" } }]);
});

/** A native answer as one binary message: a four-byte big-endian length, the envelope, then the bytes. */
function binary(envelope: unknown, bytes: number[]): Uint8Array {
  const text = new TextEncoder().encode(JSON.stringify(envelope));
  const whole = new Uint8Array(4 + text.length + bytes.length);
  new DataView(whole.buffer).setUint32(0, text.length);
  whole.set(text, 4);
  whole.set(bytes, 4 + text.length);
  return whole;
}

test("a native answer that carries bytes is one binary message, with the bytes put back where the envelope names them", () => {
  const envelope = { epoch: 3, msg: { t: "ret", id: 7, ok: { media: "png", size: 4, bytes: { $bytes: [2, 4] } } } };
  const read = carried(binary(envelope, [9, 9, 1, 2, 3, 4, 9])) as { msg: { ok: { bytes: ArrayBuffer; size: number } } };
  assert.deepEqual([[...new Uint8Array(read.msg.ok.bytes)], read.msg.ok.size], [[1, 2, 3, 4], 4]);
  // One that names bytes it does not carry, or is cut short, is nothing at all.
  assert.equal(carried(binary({ ok: { bytes: { $bytes: [5, 4] } } }, [1, 2, 3, 4])), undefined);
  assert.equal(carried(binary({ ok: { bytes: { $bytes: [0, 1], more: 1 } } }, [1])), undefined);
  assert.equal(carried(Uint8Array.from([0, 0, 0, 99, 123])), undefined);

  const channels: { onmessage: (message: unknown) => void }[] = [];
  const told: unknown[] = [];
  nativeTransport({ invoke: async () => undefined, Channel: class { onmessage: (message: unknown) => void = () => {}; constructor() { channels.push(this); } } }).listen((message) => told.push(message));
  channels[0]?.onmessage(binary(envelope, [9, 9, 1, 2, 3, 4, 9]).buffer);
  assert.deepEqual([...new Uint8Array((told[0] as typeof read).msg.ok.bytes)], [1, 2, 3, 4]);
});

test("what was asked before the host named an epoch goes out first, in the order it was asked, so every number rises", () => {
  const posted: { msg: { id: number; op?: string } }[] = [];
  let hear: (message: unknown) => void = () => {};
  const transport: Transport = { post: (message) => void posted.push(message as never), listen: (heard) => (hear = heard) };
  // Hearing of its home, the application asks for something at once.
  const bridge: HostBridge = new HostBridge(transport, { home: () => void kernel.call("athanor.get", {}).catch(() => {}), heard: (message) => kernel.heard(message) });
  const kernel = new Kernel((message) => bridge.post(message as never), { sysState: () => {}, frameVerb: () => {} });
  void kernel.call("thread.list", {}).catch(() => {});
  void kernel.call("card.list", {} as never).catch(() => {});
  hear({ t: "home", home: home() });
  assert.deepEqual(posted.map(({ msg }) => [msg.id, msg.op]), [[1, "thread.list"], [2, "card.list"], [3, "athanor.get"]]);
});

test("an asking that is called off while it waits tells the host to cancel it by its number, and is refused here", async () => {
  const { kernel, posted, host } = bridged();
  host({ t: "home", home: home() });
  const called = new AbortController();
  const asked = kernel.asset("thr_1", `sha256:${"ab".repeat(32)}`, called.signal);
  const { id } = posted[0].msg;
  called.abort();
  assert.deepEqual(posted[1], { epoch: 3, msg: { t: "cancel", id } });
  await assert.rejects(asked, (error) => error instanceof Refused && error.refusal.reason === "cancelled");
  // Nothing answers a cancel, and an answer that was already on its way is nobody's.
  host({ epoch: 3, msg: { t: "ret", id, ok: { media: "glb", size: 0, bytes: new ArrayBuffer(0) } } });
  // One that was answered is not cancelled afterwards, and one called off beforehand is never asked.
  const done = new AbortController();
  const answered = kernel.asset("thr_1", `sha256:${"cd".repeat(32)}`, done.signal);
  host({ epoch: 3, msg: { t: "ret", id: posted[2].msg.id, ok: { media: "glb", size: 0, bytes: new ArrayBuffer(0) } } });
  await answered;
  done.abort();
  await assert.rejects(kernel.asset("thr_1", `sha256:${"ef".repeat(32)}`, done.signal));
  assert.equal(posted.length, 3);
});
