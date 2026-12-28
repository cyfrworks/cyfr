// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The asset broker: pieces at the home's door for a call and nowhere else,
// whole or nothing, and given out against a grant that ends with the right.

import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { test } from "node:test";

import { type Asset, Assets } from "../src/assets.ts";
import { Door, bridged } from "./bridged.ts";
import { FakeClock, type Json, settle, until } from "./fakes.ts";

const THREAD = "thr_01a09fee-045b-770b-b745-a62792bb8798";
const SHARED = "sth_01a09fee-045b-770b-b745-a62792bb8798";
const PIECE = 131_072;
const PNG = [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a];

const hashOf = (bytes: Uint8Array) => `sha256:${createHash("sha256").update(bytes).digest("hex")}`;
/** A picture of `size` bytes, no two of `seed` alike. */
function picture(size: number, seed = 0): Uint8Array<ArrayBuffer> {
  const bytes = Uint8Array.from({ length: size }, (_, at) => (at * 7 + seed) % 251);
  bytes.set(PNG.slice(0, size));
  return bytes;
}
/** The piece of `bytes` that begins at `from`, as a home answers it. */
function piece(bytes: Uint8Array, from = 0, more: Json = {}): Json {
  const part = bytes.subarray(from, from + PIECE);
  const next = from + part.length;
  return { piece: { media: "png", size: bytes.length, base64: Buffer.from(part).toString("base64"), ...(next < bytes.length ? { next } : {}), ...more } };
}
const rejection = (cls: string) => ({ class: cls, reason: "said", message: "Said.", stage: "handler" });

function broker(room = 1_000_000) {
  const [door, clock] = [new Door(), new FakeClock()];
  const assets = new Assets(door.post, clock, room);
  assets.connected(true);
  const never = () => new AbortController().signal;
  const asks = (blob: string, thread = THREAD, signal = never()) => {
    const asked: { came?: Asset | string } = {};
    void assets.ask(thread, blob, signal).then((came) => void (asked.came = came));
    return asked;
  };
  /** Answers every piece that is asked for of `bytes`, until none is. */
  const serves = async (bytes: Uint8Array) => {
    for (await settle(); door.asked.length > 0; await settle()) door.asked[0]?.answers(true, piece(bytes, door.asked[0].args.from));
  };
  return { door, clock, assets, asks, serves };
}
const cameOf = async (asked: { came?: Asset | string }) => (await until(() => asked.came !== undefined), asked.came as Asset | string);

test("an asset is read in pieces, four at once, and handed over whole", async () => {
  const { door, asks } = broker();
  const bytes = picture(PIECE * 6 + 5);
  const blob = hashOf(bytes);
  const asked = asks(blob);
  await settle();
  // Until the first piece says how long it is, no other is asked for.
  assert.deepEqual(door.asked.map(({ args }) => args), [{ thread: THREAD, blob }]);
  door.asked[0]?.answers(true, piece(bytes));
  await settle();
  assert.deepEqual(door.asked.map(({ args }) => args.from), [1, 2, 3, 4].map((nth) => nth * PIECE));
  // They come in any order, and as one comes the next is asked for.
  door.asked[2]?.answers(true, piece(bytes, 3 * PIECE));
  await settle();
  assert.deepEqual(door.asked.map(({ args }) => args.from), [1, 2, 4, 5].map((nth) => nth * PIECE));
  while (door.asked.length > 0) {
    door.asked.at(-1)?.answers(true, piece(bytes, door.asked.at(-1)?.args.from));
    await settle();
  }
  const came = (await cameOf(asked)) as Asset;
  assert.deepEqual([came.media, Buffer.compare(came.bytes, bytes), door.count], ["png", 0, 7]);
});

test("four pieces are asked for at once over every thread and asset, the oldest asset's first", async () => {
  const { door, asks, serves } = broker();
  const [one, two] = [picture(PIECE * 5, 1), picture(PIECE * 2, 2)];
  const [first, second] = [asks(hashOf(one)), asks(hashOf(two), SHARED)];
  await settle();
  assert.deepEqual(door.asked.map(({ args }) => args.thread), [THREAD, SHARED]);
  door.asked[1]?.answers(true, piece(two));
  door.asked[0]?.answers(true, piece(one));
  await settle();
  assert.equal(door.asked.length, 4);
  // There is room for one more only as one comes, and then for the asset that was asked for first.
  const later = door.asked.filter(({ args }) => args.blob === hashOf(two));
  assert.equal(later.length, 1);
  later[0]?.answers(true, piece(two, PIECE));
  await settle();
  assert.deepEqual(door.asked.map(({ args }) => [args.blob, args.from]), [1, 2, 3, 4].map((nth) => [hashOf(one), nth * PIECE]));
  await serves(one);
  assert.deepEqual([((await cameOf(first)) as Asset).bytes.length, ((await cameOf(second)) as Asset).bytes.length], [one.length, two.length]);
});

test("what is not what was asked for is handed over in no part", async () => {
  const bytes = picture(PIECE + 9);
  const blob = hashOf(bytes);
  const whole = piece(bytes).piece;
  const firsts: [string, unknown][] = [
    ["no piece", {}],
    ["another kind", { piece: { ...whole, media: "svg" } }],
    ["a kind every object has", { piece: { ...whole, media: "toString" } }],
    ["no size", { piece: { ...whole, size: 0 } }],
    ["a size past the most there is", { piece: { ...whole, size: 20_000_001 } }],
    ["fewer bytes than its place has", { piece: { ...whole, base64: Buffer.from(bytes.subarray(0, 9)).toString("base64") } }],
    ["more bytes than its place has", piece(bytes, 0, { base64: Buffer.from(bytes).toString("base64") })],
    ["no base64", { piece: { ...whole, base64: "%".repeat(whole.base64.length) } }],
    ["a space in place of required padding", { piece: { ...whole, base64: whole.base64.replace(/=/g, " ") } }],
    ["no next", { piece: { ...whole, next: undefined } }],
    ["another next", { piece: { ...whole, next: 9 } }],
  ];
  for (const [why, answer] of firsts) {
    const { door, asks } = broker();
    const asked = asks(blob);
    await settle();
    door.asked[0]?.answers(true, answer);
    assert.deepEqual([await cameOf(asked), door.asked.length], ["asset_corrupt", 0], why);
  }
  const lasts: [string, Json][] = [
    ["another kind than the first piece said", { media: "jpeg" }],
    ["another size", { size: bytes.length + 1, next: undefined, base64: Buffer.from(picture(10)).toString("base64") }],
    ["another next", { next: PIECE * 2 }],
    ["other bytes than its hash says", { base64: Buffer.from(picture(9, 3)).toString("base64") }],
  ];
  for (const [why, more] of lasts) {
    const { door, asks } = broker();
    const asked = asks(blob);
    await settle();
    door.asked[0]?.answers(true, piece(bytes));
    await settle();
    door.asked[0]?.answers(true, piece(bytes, PIECE, more));
    assert.equal(await cameOf(asked), "asset_corrupt", why);
  }
});

test("bytes that begin as another kind than their home says are handed over to nobody", async () => {
  const glb = new Uint8Array(20);
  glb.set(Buffer.from("glTF"));
  new DataView(glb.buffer).setUint32(4, 2, true);
  new DataView(glb.buffer).setUint32(8, 20, true);
  const text = (of: string) => Uint8Array.from(Buffer.from(of, "latin1"));
  const kinds: [media: string, bytes: Uint8Array, signs: boolean][] = [
    ["glb", glb, true],
    ["vrm", glb, true],
    ["glb", glb.map((byte, at) => (at === 4 ? 1 : byte)), false],
    ["glb", glb.map((byte, at) => (at === 8 ? 21 : byte)), false],
    ["glb", text("glTF"), false],
    ["png", Uint8Array.from(PNG), true],
    ["png", text("<svg>"), false],
    ["jpeg", text("\xff\xd8\xff\xe0"), true],
    ["jpeg", Uint8Array.from(PNG), false],
    ["webp", text("RIFF\0\0\0\0WEBPVP8 "), true],
    ["webp", text("RIFF\0\0\0\0WAVEfmt "), false],
    ["ktx2", text("\xabKTX 20\xbb\r\n\x1a\n"), true],
    ["ktx2", text("\xabKTX 11\xbb\r\n\x1a\n"), false],
  ];
  for (const [media, bytes, signs] of kinds) {
    const { door, asks } = broker();
    const asked = asks(hashOf(bytes));
    await settle();
    door.asked[0]?.answers(true, piece(bytes, 0, { media }));
    const came = await cameOf(asked);
    assert.equal(typeof came === "string" ? came : came.media, signs ? media : "asset_corrupt", `${media}: ${Buffer.from(bytes).toString("latin1")}`);
  }
});

test("a home with no room, or that is not reached, is asked for the piece again, later each time", async () => {
  const { door, clock, asks } = broker();
  const bytes = picture(100);
  const asked = asks(hashOf(bytes));
  const refusals: [ok: boolean, answer: unknown, wait: number][] = [[false, rejection("rate_limited"), 250], [false, rejection("unavailable"), 500], [false, rejection("timeout"), 1_000], [false, undefined, 2_000]];
  for (const [ok, answer, wait] of refusals) {
    await settle();
    assert.equal(door.asked.length, 1);
    door.asked[0]?.answers(ok, answer);
    await settle();
    clock.advance(wait - 1);
    await settle();
    assert.equal(door.asked.length, 0);
    clock.advance(1);
  }
  await settle();
  door.asked[0]?.answers(true, piece(bytes));
  assert.equal(((await cameOf(asked)) as Asset).bytes.length, 100);
});

test("a thread the home refuses is given out nothing of, and any other refusal ends the one asset", async () => {
  for (const cls of ["forbidden", "not_found"]) {
    const { door, asks } = broker();
    const [one, two, other] = [asks(hashOf(picture(1))), asks(hashOf(picture(2))), asks(hashOf(picture(3)), SHARED)];
    await settle();
    door.asked[0]?.answers(false, rejection(cls));
    assert.deepEqual([await cameOf(one), await cameOf(two), other.came, door.asked.length], ["not_granted", "not_granted", undefined, 1]);
  }
  const { door, asks } = broker();
  const [one, two] = [asks(hashOf(picture(1))), asks(hashOf(picture(2)))];
  await settle();
  door.asked[0]?.answers(false, rejection("internal"));
  assert.deepEqual([await cameOf(one), two.came], ["asset_corrupt", undefined]);
});

test("under a stream of its canvas one admission stands for as long as the stream does, for its thread alone", async () => {
  const { door, assets, asks, serves } = broker();
  const bytes = picture(PIECE + 1);
  const blob = hashOf(bytes);
  assets.covered(7, "canvas.changes", THREAD);
  const [one, two] = [asks(blob), asks(blob)];
  await serves(bytes);
  assert.deepEqual([((await cameOf(one)) as Asset).media, ((await cameOf(two)) as Asset).media, door.count], ["png", "png", 2]);
  const again = asks(blob);
  await settle();
  assert.deepEqual([typeof again.came, door.count], ["object", 2]);

  // The bytes are here, and another thread is asked for its own first piece all the same.
  const elsewhere = asks(blob, SHARED);
  await settle();
  assert.deepEqual([elsewhere.came, door.asked.map(({ args }) => args)], [undefined, [{ thread: SHARED, blob }]]);
  door.asked[0]?.answers(false, rejection("forbidden"));
  assert.equal(await cameOf(elsewhere), "not_granted");

  // Of two streams that cover a thread, the last to end ends the grant.
  assets.covered(8, "canvas.presence", THREAD);
  assets.uncovered(7);
  assert.equal(typeof (await cameOf(asks(blob))), "object");
  assert.equal(door.count, 3);
  assets.uncovered(8);
  const after = asks(blob);
  await settle();
  assert.deepEqual([after.came, door.asked.length], [undefined, 1]);
});

test("no other stream covers a thread, and none does over a socket that is lost", async () => {
  const { door, assets, asks, serves } = broker();
  const bytes = picture(9);
  assets.covered(1, "thread.events", THREAD);
  await Promise.all([serves(bytes), cameOf(asks(hashOf(bytes)))]);
  void asks(hashOf(bytes));
  await serves(bytes);
  assert.equal(door.count, 2);
  assets.covered(2, "canvas.changes", THREAD);
  void asks(hashOf(bytes));
  await serves(bytes);
  assert.equal(door.count, 3);
  assets.connected(false);
  const asked = asks(hashOf(bytes));
  await settle();
  // Nothing is asked of a home before it is there and agrees.
  assert.deepEqual([asked.came, door.asked.length], [undefined, 0]);
  assets.covered(3, "canvas.changes", THREAD);
  assets.connected(true);
  await settle();
  assert.deepEqual([asked.came, door.asked.length], [undefined, 1]);
});

test("with no stream over the thread, every handing over is asked again, one piece for one request", async () => {
  const { door, asks, serves } = broker();
  const bytes = picture(PIECE * 2);
  const blob = hashOf(bytes);
  const three = [asks(blob), asks(blob), asks(blob)];
  for (const asked of three) {
    await until(() => door.asked.length > 0 || asked.came !== undefined);
    await serves(bytes);
    assert.equal(((await cameOf(asked)) as Asset).bytes.length, bytes.length);
  }
  // The whole of it once, and one piece for each of the two others.
  assert.equal(door.count, 4);
  // What the home says of it by then is what counts.
  for (const [answer, came] of [[piece(bytes, 0, { media: "jpeg" }), "asset_corrupt"], [piece(picture(PIECE * 2, 9)), "asset_corrupt"]] as const) {
    const asked = asks(blob);
    await settle();
    door.asked[0]?.answers(true, answer);
    assert.equal(await cameOf(asked), came);
  }
});

test("a right that ends while an asset is read or hashed gives up the reading, and nothing is handed over", async () => {
  const ends: [string, (assets: Assets) => void][] = [
    ["its last stream ended", (assets) => assets.uncovered(1)],
    ["the socket was lost", (assets) => assets.connected(false)],
    ["the home refused something of the thread", (assets) => assets.ended(SHARED)],
    ["the seat in it is gone", (assets) => assets.seated(new Set([THREAD]))],
  ];
  const bytes = picture(PIECE * 3);
  for (const [why, end] of ends) {
    const { door, assets, asks } = broker();
    assets.covered(1, "canvas.changes", SHARED);
    const asked = asks(hashOf(bytes), SHARED);
    await settle();
    door.asked[0]?.answers(true, piece(bytes));
    await settle();
    const [signals, count] = [door.asked.map(({ signal }) => signal), door.count];
    end(assets);
    assert.deepEqual([await cameOf(asked), signals.map(({ aborted }) => aborted), door.asked.length], ["not_granted", [true, true], 0], why);
    assert.equal(door.count, count, why);

    // Its bytes are all here, and are being hashed as it ends.
    const hashed = broker();
    hashed.assets.covered(1, "canvas.changes", SHARED);
    const small = hashed.asks(hashOf(picture(9)), SHARED);
    await settle();
    hashed.door.asked[0]?.answers(true, piece(picture(9)));
    for (let tick = 0; tick < 6; tick++) await Promise.resolve();
    end(hashed.assets);
    assert.equal(await cameOf(small), "not_granted", why);
  }
});

test("one that is called off is asked for no more, unless another waits for it", async () => {
  const { door, asks } = broker();
  const bytes = picture(9);
  const [mine, theirs] = [new AbortController(), new AbortController()];
  void asks(hashOf(bytes), THREAD, mine.signal);
  const other = asks(hashOf(bytes), THREAD, theirs.signal);
  await settle();
  mine.abort();
  assert.deepEqual([door.asked.length, door.asked[0]?.signal.aborted], [1, false]);
  theirs.abort();
  assert.equal(door.asked.length, 0);
  assert.equal(await cameOf(other), "not_granted");
  // And there is room for as much as before.
  for (let nth = 0; nth < 5; nth++) void asks(hashOf(picture(20 + nth)));
  await settle();
  assert.equal(door.asked.length, 4);
});

test("disconnect drops queued pieces and backoff for a lost grant", async () => {
  const { assets, clock, door, asks } = broker();
  const bytes = picture(PIECE * 7);
  assets.covered(1, "canvas.changes", THREAD);
  const asked = asks(hashOf(bytes));
  await settle();
  door.asked[0]?.answers(true, piece(bytes));
  await settle();
  door.asked[0]?.answers(false, rejection("rate_limited"));
  await settle();
  const count = door.count;
  assets.connected(false);
  assert.equal(await cameOf(asked), "not_granted");
  assert.equal(door.asked.length, 0);
  assets.connected(true);
  clock.advance(8_000);
  await settle();
  assert.equal(door.count, count);
});

test("bytes are let go once there is no room: those nobody is granted first, and of each the ones used longest ago", async () => {
  const { door, assets, asks } = broker(250);
  const of = [1, 2, 3, 4].map((seed) => picture(100, seed));
  assets.covered(1, "canvas.changes", THREAD);
  const reads = async (nth: number, thread: string) => {
    const before = door.count;
    const asked = asks(hashOf(of[nth]!), thread);
    await settle();
    door.asked[0]?.answers(true, piece(of[nth]!));
    await cameOf(asked);
    return door.count - before;
  };
  // The first is granted, and the second is not: the third takes the second's place, and the fourth the third's.
  await reads(0, THREAD);
  await reads(1, SHARED);
  await reads(2, SHARED);
  assert.equal(await reads(0, THREAD), 0);
  await reads(3, SHARED);
  assert.equal(await reads(0, THREAD), 0);
});

test("the application is handed a copy, by the stream it reads and until its home refuses it", async () => {
  const { says, told, handed, door, home, sent } = bridged();
  const bytes = picture(12);
  const blob = hashOf(bytes);
  assert.equal(says({ t: "sub", id: 1, stream: "canvas.changes", args: { thread: SHARED }, credit: 8 }), undefined);
  // The home has not admitted the stream until it brings something.
  home.say({ t: "ev", id: sent().at(-1)?.id, seq: "1", data: {} });
  const asks = async (id: number) => {
    const before = [told.length, door.count];
    says({ t: "asset", id, thread: SHARED, blob });
    await settle();
    door.asked[0]?.answers(true, piece(bytes));
    await until(() => told.length > before[0]!);
    return door.count - before[1]!;
  };
  assert.equal(await asks(2), 1);
  assert.equal(await asks(3), 0);
  const [one, two] = [told.at(-2), told.at(-1)] as Json[];
  assert.deepEqual([one?.ok.size, Buffer.compare(Buffer.from(one?.ok.bytes), bytes), handed.at(-2), one?.ok.bytes === two?.ok.bytes], [12, 0, [one?.ok.bytes], false]);
  // A call about the thread that is refused, a seat that was taken away, and the end of the stream each end the grant.
  says({ t: "op", id: 4, op: "canvas.read", args: { thread: SHARED }, idem: "k4" });
  home.say({ t: "ret", id: sent().at(-1)?.id, refusal: rejection("not_found") });
  await settle();
  assert.equal(await asks(5), 1);
  home.say({ t: "ev", id: sent()[0]?.id, seq: "2", data: {} });
  assert.equal(await asks(6), 1);
  assert.equal(await asks(7), 0);
  for (const [id, after, threads, more] of [[8, undefined, [THREAD], true], [9, THREAD, [], false]] as const) {
    says({ t: "op", id, op: "shared_thread.list", args: after ? { after } : {}, idem: `k${id}` });
    home.say({ t: "ret", id: sent().at(-1)?.id, ok: { threads: { threads: threads.map((thread) => ({ thread })), more } } });
    await settle();
  }
  assert.equal(await asks(10), 1);
  home.say({ t: "ev", id: sent()[0]?.id, seq: "3", data: {} });
  assert.equal(await asks(11), 1);
  says({ t: "unsub", id: 1 });
  assert.equal(await asks(12), 1);
  // And of the socket nothing was asked that is the door's.
  assert.ok(sent().every(({ op }) => op !== "canvas.asset"));
});
