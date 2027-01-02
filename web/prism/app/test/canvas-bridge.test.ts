// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The application's bridge to its host: every message under the epoch of
// its one home, on a browser's port and on a native channel alike, and
// bytes inside the answer that carries them.

import assert from "node:assert/strict";
import { test } from "node:test";

import { assetInterrupted } from "../src/canvas/port.ts";
import { HostBridge, type Transport, portTransport } from "../src/bridge.ts";
import { DRAFT_BYTES, type Home } from "../../shared/src/port.ts";
import { type Native, native } from "../../shared/src/native.ts";
import { carried, nativeTransport } from "../src/host/tauri.ts";
import { Kernel, Refused } from "../src/kernel.ts";

const home = (more: Partial<Home> = {}): Home => ({ origin: "https://home.example", name: "Home", epoch: 3, activation: "act_1", state: "live", ...more });

function bridged() {
  const posted: any[] = [];
  let hear: (message: unknown) => void = () => {};
  const transport: Transport = { post: (message) => void posted.push(message), listen: (heard) => { hear = heard; } };
  const homes: [Home, object][] = [];
  const states: [boolean, number][] = [];
  const kernel = new Kernel(transport, { home: (told, more) => void homes.push([told, more]), sysState: (open, waiting) => void states.push([open, waiting]) });
  return { kernel, posted, homes, states, host: (message: unknown) => hear(message) };
}

test("every message names the epoch of this realm's one home, and what is posted before the host names one waits for it", async () => {
  const { kernel, posted, homes, host } = bridged();
  const asked = kernel.call("thread.list", {});
  assert.deepEqual(posted, []);
  host({ t: "home", home: home(), draft: "half a sentence" });
  assert.deepEqual(homes, [[home(), { bar: false, draft: "half a sentence", restarted: false }]]);
  assert.equal(posted.length, 1);
  const { epoch, msg } = posted.at(-1) as unknown as { epoch: number; msg: { t: string; id: number; op: string } };
  assert.deepEqual([epoch, msg.t, msg.op], [3, "op", "thread.list"]);
  host({ epoch: 3, msg: { t: "ret", id: msg.id, ok: { threads: { threads: [] } } } });
  assert.deepEqual(await asked, { threads: { threads: [] } });
});

test("what is unread is said again in a new session, and once in one", () => {
  const { kernel, posted, host } = bridged();
  host({ t: "home", home: home() });
  kernel.unread(true);
  host({ t: "home", home: home({ name: "Renamed" }) });
  assert.deepEqual(posted, [{ epoch: 3, msg: { t: "unread", unread: true } }]);
  host({ t: "home", home: home({ epoch: 4 }) });
  assert.deepEqual(posted.slice(1), [{ epoch: 4, msg: { t: "unread", unread: true } }]);
  kernel.unread(false);
  host({ t: "home", home: home({ epoch: 5 }) });
  assert.deepEqual(posted.slice(2), [{ epoch: 4, msg: { t: "unread", unread: false } }]);
});

test("startup requests wait for a live home and cancelled requests never leave the queue", async () => {
  const { kernel, posted, host } = bridged();
  const asked = kernel.call("thread.list", {});
  const off = new AbortController();
  const asset = assert.rejects(kernel.asset("thr_1", "blob", off.signal), { name: "Refused" });
  host({ t: "home", home: home({ state: "lost", epoch: 0 }) });
  off.abort();
  await asset;
  const stop = kernel.sub("thread.events", { thread: "thr_1" } as never, { item() {}, end() {} });
  stop();
  host({ t: "home", home: home({ state: "locked", epoch: 0 }) });
  assert.equal(posted.length, 0);
  host({ t: "home", home: home() });
  assert.equal(posted.length, 1);
  const [message] = posted;
  assert.ok(message);
  assert.equal(message.epoch, 3);
  host({ epoch: 3, msg: { t: "ret", id: message.msg.id, ok: { threads: { threads: [] } } } });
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
  host({ epoch: 4, msg: { t: "ev", id: msg.id, seq: "3", data: "of one that hasn’t begun" } });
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

test("a home that restarted is told as such, its draft and whether its host has a bar come with the first word of it alone, and what the host asks is counted and never said", () => {
  const { homes, states, host } = bridged();
  host({ t: "home", home: home(), bar: true, draft: "kept" });
  host({ t: "home", home: home({ state: "lost" }), draft: "not the first" });
  host({ t: "home", home: home({ activation: "act_2" }) });
  assert.deepEqual(homes.map(([{ state, activation }, more]) => [state, activation, more]), [["live", "act_1", { bar: true, draft: "kept", restarted: false }], ["lost", "act_1", { restarted: false }], ["live", "act_2", { restarted: true }]]);
  host({ t: "sys_state", open: true, waiting: 2 });
  assert.deepEqual(states, [[true, 2]]);
});

test("a draft is handed to the host as it is, the newest replacing the one before, and one over 192 KiB is not handed over", () => {
  const posted: unknown[] = [];
  const bridge = new HostBridge({ post: (message) => void posted.push(message), listen: (hear) => hear({ t: "home", home: home() }) }, { home() {}, heard() {}, closed: () => assert.fail("bridge closed") });
  assert.equal(bridge.draft("half a sentence"), true);
  assert.deepEqual(posted.at(-1), { epoch: 3, msg: { t: "draft", draft: "half a sentence" } });
  assert.equal(bridge.draft("é".repeat(DRAFT_BYTES / 2)), true);
  assert.equal(bridge.draft(`${"é".repeat(DRAFT_BYTES / 2)}x`), false);
  assert.equal(posted.length, 2);
  // The longest message there is (`message.yaml`) is held whole as a draft, whatever it is written in, with one of another thread beside it.
  const longest = JSON.stringify([["thr_01a09fee-045b-770b-b745-a62792bb8798", "水".repeat(32_768), false], ["thr_01a09fee-045b-770b-b745-a62792bb8799", "Eleven more", false]]);
  assert.equal(bridge.draft(longest), true);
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
  host({ epoch: 3, msg: { t: "ret", id: (posted[1] as { msg: { id: number } }).msg.id, refusal: { class: "integrity", reason: "asset_corrupt", message: "That file didn’t arrive whole.", stage: "host" } } });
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
  let says: (message: unknown) => void = () => {};
  const host: Native = {
    invoke: async (command, args) => void invoked.push([command, args]),
    channel: (heard) => ((says = heard), "__CHANNEL__:7"),
  };
  const app = nativeTransport(host);
  const told: unknown[] = [];
  app.listen((message) => told.push(message));
  app.post({ epoch: 1, msg: { t: "unsub", id: 4 } });
  await new Promise<void>((resolve) => setImmediate(resolve));
  assert.deepEqual(invoked, [["bridge_listen", { channel: "__CHANNEL__:7" }], ["bridge_post", { message: JSON.stringify({ epoch: 1, msg: { t: "unsub", id: 4 } }) }]]);
  says({ epoch: 1, msg: { t: "end", id: 4, reason: "session" } });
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

  let says: (message: unknown) => void = () => {};
  const told: unknown[] = [];
  nativeTransport({ invoke: async () => undefined, channel: (heard) => ((says = heard), "") }).listen((message) => told.push(message));
  says(binary(envelope, [9, 9, 1, 2, 3, 4, 9]).buffer);
  assert.deepEqual([...new Uint8Array((told[0] as typeof read).msg.ok.bytes)], [1, 2, 3, 4]);
});

/** The host as the framework puts it in a page, which runs each command by `invoke` and says what a test has it `say`. */
function framed(invoke: (command: string, args: Record<string, unknown>) => Promise<unknown>) {
  const page = globalThis as { __TAURI_INTERNALS__?: unknown };
  let [heard, index]: [(said: object) => void, number] = [() => {}, 0];
  page.__TAURI_INTERNALS__ = { invoke, transformCallback: (runs: typeof heard) => ((heard = runs), 7), unregisterCallback() {} };
  const host = native() as Native;
  delete page.__TAURI_INTERNALS__;
  return { host, say: (message: unknown) => heard({ index: index++, message }) };
}

test("a command is run once the host has answered the one before, also where it refused that", async () => {
  const ran: string[] = [];
  let runs = 0;
  const { host } = framed(async (command) => {
    // One that is run later is done sooner.
    await new Promise((resolve) => setTimeout(resolve, 9 - 4 * runs++));
    ran.push(command);
    if (command === "second") throw new Error("refused");
  });
  const all = await Promise.allSettled(["first", "second", "third"].map((command) => host.invoke(command, {})));
  assert.deepEqual([ran, all.map(({ status }) => status)], [["first", "second", "third"], ["fulfilled", "rejected", "fulfilled"]]);
});

test("a channel tells each message once and in the order the host said them, whichever comes first, and is let go of at its end", async () => {
  const page = globalThis as { __TAURI_INTERNALS__?: unknown };
  assert.equal(native(), undefined, "a browser's page has no such host");
  let runs: (said: object) => void = () => {};
  const [ran, gone, told]: [unknown[], number[], unknown[]] = [[], [], []];
  page.__TAURI_INTERNALS__ = {
    invoke: async (...command: unknown[]) => void ran.push(command),
    transformCallback: (heard: typeof runs) => ((runs = heard), 7),
    unregisterCallback: (number: number) => void gone.push(number),
  };
  try {
    const host = native() as Native;
    assert.equal(host.channel((message) => told.push(message)), "__CHANNEL__:7");
    await host.invoke("system_listen", { channel: "__CHANNEL__:7" });
    assert.deepEqual(ran, [["system_listen", { channel: "__CHANNEL__:7" }]]);
    const comes = async (...said: object[]) => {
      for (const one of said) runs(one);
      await Promise.resolve();
      return [[...told], [...gone]];
    };
    assert.deepEqual(await comes({ index: 1, message: "small" }), [[], []]);
    assert.deepEqual(await comes({ index: 0, message: "large" }, { index: 3, end: true }), [["large", "small"], []]);
    assert.deepEqual(await comes({ index: 2, message: "last" }), [["large", "small", "last"], [7]]);
  } finally {
    delete page.__TAURI_INTERNALS__;
  }
});

test("what was asked before the host named an epoch goes out first, in the order it was asked, so every number rises", () => {
  const posted: { msg: { id: number; op?: string } }[] = [];
  let hear: (message: unknown) => void = () => {};
  const transport: Transport = { post: (message) => void posted.push(message as never), listen: (heard) => { hear = heard; } };
  // Hearing of its home, the application asks for something at once.
  const kernel = new Kernel(transport, { home: () => void kernel.call("athanor.get", {}).catch(() => {}) });
  void kernel.call("thread.list", {}).catch(() => {});
  void kernel.call("tile.list", {} as never).catch(() => {});
  hear({ t: "home", home: home() });
  assert.deepEqual(posted.map(({ msg }) => [msg.id, msg.op]), [[1, "thread.list"], [2, "tile.list"], [3, "athanor.get"]]);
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

test("a browser MessagePort delivers asset bytes in the numbered HostBridge answer", async () => {
  const { port1, port2 } = new MessageChannel();
  try {
    const kernel = new Kernel(portTransport(port1));
    const blob = `sha256:${"cd".repeat(32)}`;
    const asset = kernel.asset("thr_1", blob);
    port2.postMessage({ t: "home", home: home() });
    const envelope = new Promise((resolve) => (port2.onmessage = (event) => resolve(event.data)));
    const asked = await envelope;
    assert.deepEqual(asked, { epoch: 3, msg: { id: 1, t: "asset", thread: "thr_1", blob } });
    const bytes = new Uint8Array([0xab, 0x4b, 0x54, 0x58]).buffer;
    port2.postMessage({ epoch: 3, msg: { t: "ret", id: 1, ok: { media: "ktx2", size: 4, bytes } } }, [bytes]);
    assert.equal(bytes.byteLength, 0);
    const received = await asset;
    assert.deepEqual([received.media, received.size, [...new Uint8Array(received.bytes)]], ["ktx2", 4, [0xab, 0x4b, 0x54, 0x58]]);
  } finally {
    port1.close();
    port2.close();
  }
});

test("native posts preserve command refusals, and a transport failure is uncertain", { timeout: 1000 }, async () => {
  const malformed = { class: "invalid_argument", reason: "malformed", message: "That request isn’t valid.", stage: "surface" };
  const tooLarge = { class: "invalid_argument", reason: "too_large", message: "That is too large to send.", stage: "surface" };
  const failures = [malformed, tooLarge, new Error("IPC disconnected")];
  let receive: (message: unknown) => void = () => {};
  const seen: number[] = [];
  const kernel = new Kernel(nativeTransport({
    channel: (heard) => ((receive = heard), ""),
    async invoke(command, args) {
      if (command === "bridge_listen") return;
      const { epoch, msg: { id } } = JSON.parse(args.message as string);
      seen.push(id);
      if (id <= failures.length) throw failures[id - 1];
      receive({ epoch, msg: { t: "ret", id, ok: { threads: { threads: [] } } } });
    },
  }));
  receive({ t: "home", home: home() });
  const refused = [malformed, tooLarge].map((expected) => assert.rejects(kernel.call("thread.list", {}), (error) => {
    assert.ok(error instanceof Refused);
    assert.deepEqual(error.refusal, expected);
    return true;
  }));
  const uncertain = assert.rejects(kernel.call("thread.list", {}), (error) => error instanceof Refused && error.refusal.class === "uncertain" && error.refusal.reason === "uncertain");
  const accepted = kernel.call("thread.list", {});
  await Promise.all([...refused, uncertain]);
  assert.deepEqual(await accepted, { threads: { threads: [] } });
  assert.deepEqual(seen, [1, 2, 3, 4]);
});

test("a rejected native listener ends queued requests and later requests", { timeout: 1000 }, async () => {
  const kernel = new Kernel(nativeTransport({
    channel: () => "",
    async invoke() { throw new Error("window closed"); },
  }));
  const closed = (error: unknown) => error instanceof Refused && error.refusal.reason === "bridge_closed";
  await assert.rejects(kernel.call("thread.list", {}), closed);
  await assert.rejects(kernel.call("thread.list", {}), closed);
});

test("the native bridge posts in request order and delivers a binary answer to Kernel", async () => {
  const messages: unknown[] = [];
  let admitFirst: () => void = () => {};
  const held = new Promise<void>((resolve) => (admitFirst = resolve));
  const { host, say: receive } = framed(async (command, args) => {
    if (command === "bridge_listen") return;
    assert.equal(command, "bridge_post");
    messages.push(JSON.parse(args.message as string));
    if (messages.length === 1) await held;
  });
  const kernel = new Kernel(nativeTransport(host));
  receive({ t: "home", home: home() });
  const blob = `sha256:${"ab".repeat(32)}`;
  const a = kernel.asset("thr_1", blob);
  const b = kernel.asset("thr_2", blob);
  await new Promise<void>((resolve) => setImmediate(resolve));
  const request = (id: number) => ({ epoch: 3, msg: { t: "asset", id, thread: `thr_${id}`, blob } });
  assert.deepEqual(messages, [request(1)]);
  admitFirst();
  await new Promise<void>((resolve) => setImmediate(resolve));
  assert.deepEqual(messages, [request(1), request(2)]);
  for (const id of [2, 1]) {
    const envelope = { epoch: 3, msg: { t: "ret", id, ok: { media: "glb", size: 1, bytes: { $bytes: [0, 1] } } } };
    receive(binary(envelope, [id]).buffer);
  }
  assert.deepEqual((await Promise.all([a, b])).map(({ bytes }) => [...new Uint8Array(bytes)]), [[1], [2]]);
});

test("a picture's reading is tried again for the reasons a host gives where it had no reach, no leave or no room, and for none that no host says", () => {
  const refused = (reason: string) => new Refused({ class: "unavailable", reason, message: "", stage: "surface" });
  assert.deepEqual(["not_granted", "uncertain", "epoch_over", "busy"].map((reason) => assetInterrupted(refused(reason))), [true, true, true, true]);
  // Once the page has no host there is nobody to ask again, and what was never a host's word is none.
  assert.deepEqual(["bridge_closed", "too_large", "offline", "aborted", "disconnected"].map((reason) => assetInterrupted(refused(reason))), [false, false, false, false, false]);
  assert.equal(assetInterrupted(Object.assign(new Error("stopped"), { name: "AbortError" })), true);
});
