// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// KTX2 textures as they are transcoded: the worker's own text is run in a
// realm that holds nothing of this one, with the pinned module, over the
// files every home shares. What starts it picks a format from what a device
// samples, works through what it is asked in order, and holds nothing of
// what is called off.

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { type TestContext, test } from "node:test";
import { createContext, runInContext } from "node:vm";

import { RGBAFormat, RGBA_ASTC_4x4_Format, RGBA_BPTC_Format, RGBA_ETC2_EAC_Format, RGBA_S3TC_DXT5_Format } from "three";

import { type Answer, type Ask, type Begin, work } from "../src/canvas/basis.worker.ts";
import { inspectGlb, picture } from "../src/canvas/glb.ts";
import { DESK, HAND } from "../src/canvas/preflight.ts";
import { Transcoder } from "../src/canvas/transcoder.ts";
import { ETC1_ADDS, ktx2, painted, settle } from "./canvas.ts";

const file = (name: string) => new Uint8Array(readFileSync(new URL(`../../../../tests/fixtures/canvas_assets/${name}`, import.meta.url)));
const BASIS = new Uint8Array(readFileSync(new URL("../../node_modules/three/examples/jsm/libs/basis/basis_transcoder.wasm", import.meta.url)));
const PLAIN = 13;
const [ORANGE, GREY] = [[0xd9, 0x77, 0x57, 255], [124, 124, 124, 255]];

/**
 * The worker as an engine runs it: from its text alone, in a realm of its
 * own that compiles modules and no text, as the application's policy has it.
 * It is given what a worker has and it names; anything else it named would
 * not be there.
 */
function realm(posted: (answer: Answer) => void) {
  return running({ postMessage: (answer, { transfer }) => posted(structuredClone(answer, { transfer })), reportError: (why) => assert.fail(String(why)) }).tell;
}
interface Realm {
  postMessage(answer: Answer, with_: { transfer: ArrayBuffer[] }): void;
  reportError(why: unknown): void;
}
/** It hears only what it listens for: a property that is set on it is nothing to the engine, as `onmessageerror` is in Chrome. */
function running(realm: Realm) {
  const self = Object.assign(new EventTarget(), realm);
  const within = createContext({ self, TextDecoder }, { codeGeneration: { strings: false, wasm: true } });
  runInContext(`(${work})()`, within);
  return {
    tell: (data: Begin | Ask) => void self.dispatchEvent(new MessageEvent("message", { data: structuredClone(data) })),
    /** Something that was sent to it does not arrive. */
    loses: () => void self.dispatchEvent(new MessageEvent("messageerror")),
  };
}

/** Has one worker transcode each of `asks` in turn. */
async function answers(asks: Ask[]): Promise<Answer[]> {
  const came: Answer[] = [];
  let more = () => {};
  const tell = realm((answer) => {
    came.push(answer);
    more();
  });
  tell({ basis: BASIS });
  for (const ask of asks) {
    const next = new Promise<void>((resolve) => (more = resolve));
    tell(ask);
    await next;
  }
  return came;
}

/** The colours of a level of plain pixels, each once. */
const colours = (data: Uint8Array) => [...new Set(Array.from({ length: data.length / 4 }, (_, nth) => data.subarray(nth * 4, nth * 4 + 4).join()))];

test("each encoding is transcoded to the pixels its file holds, a level at a time, with nothing made out of text and nothing of a network", async () => {
  const made = await answers(["uastc.ktx2", "uastc_zstd.ktx2", "basis.ktx2"].map((name) => ({ file: file(name), format: PLAIN, from: 0 })));
  const levels = [[16, 8], [8, 4], [4, 2], [2, 1], [1, 1]];
  for (const [nth, sizes, colour] of [[0, levels, ORANGE], [1, levels, ORANGE], [2, [[4, 4]], GREY]] as const) {
    const answer = made[nth]?.levels ?? [];
    assert.deepEqual(answer.map(({ width, height }) => [width, height]), sizes);
    assert.deepEqual(answer.map(({ data }) => data.length), sizes.map(([width = 0, height = 0]) => width * height * 4));
    assert.deepEqual(answer.flatMap(({ data }) => colours(data)), sizes.map(() => colour.join()));
  }
});

test("a texture is transcoded from the level that is asked for, to blocks of 16 bytes in each compressed format", async () => {
  const [plain, ...blocks] = await answers([PLAIN, 10, 6, 1, 3].map((format) => ({ file: file("uastc_zstd.ktx2"), format, from: 1 })));
  assert.deepEqual(plain?.levels?.map(({ width, height, data }) => [width, height, data.length]), [[8, 4, 128], [4, 2, 32], [2, 1, 8], [1, 1, 4]]);
  for (const { levels } of blocks) assert.deepEqual(levels?.map(({ data }) => data.length), [32, 16, 16, 16]);
  // Each format says the same picture in its own way.
  assert.equal(new Set(blocks.map(({ levels }) => levels?.[0]?.data.join())).size, 4);
});

test("a block of one colour becomes that colour in ETC2 as well: an encoder writes the ETC1 block beside it, and one that is left out is black", async () => {
  /** The one colour of a level's first block of ETC2, by its base and what its selectors add. Both halves of the block are alike. */
  const colour = (block: Uint8Array) => {
    const [r = 0, g = 0, b = 0, how = 0, , high = 0, , low = 0] = block.subarray(8, 16);
    // A selector's two bits are kept apart, and count from the least that is added, then the most, then what is taken away.
    const add = ETC1_ADDS[how >> 5]?.[[2, 3, 1, 0][((high & 1) << 1) | (low & 1)] ?? 0] ?? 0;
    return [r, g, b].map((base) => Math.min(255, Math.max(0, ((base >> 3) << 3) + (base >> 5) + add)));
  };
  // The shared file's blocks are the ones an encoder writes. In the last, all that follows the colour is left out.
  const [shared, bare] = [file("uastc.ktx2"), painted(4, 4, () => [0xd9, 0x77, 0x57, 255])];
  assert.deepEqual(shared.slice(-16), bare.slice(-16));
  bare.fill(0, bare.length - 11);
  bare[bare.length - 12] = (bare.at(-12) as number) & 0x1f;
  const [whole, one, black] = await answers([shared, file("uastc_zstd.ktx2"), bare].map((bytes) => ({ file: bytes, format: 1, from: 0 })));
  for (const made of [whole, one]) {
    const near = colour(made?.levels?.[0]?.data as Uint8Array);
    assert.ok(near.every((is, nth) => Math.abs(is - (ORANGE[nth] as number)) <= 2), `${near}`);
  }
  assert.ok(colour(black?.levels?.[0]?.data as Uint8Array).every((is) => is < 10));
});

test("the largest texture there is fits: the module is given the memory it asks for", async () => {
  // A shared file's header, with one level of 4,096 pixels an edge, and that file's block over and over.
  const [head, block, edge] = [file("uastc.ktx2").slice(0, 304), file("uastc.ktx2").subarray(-16), 4096];
  const large = new Uint8Array(head.length + edge * edge);
  large.set(head);
  for (let at = head.length; at < large.length; at += 16) large.set(block, at);
  const view = new DataView(large.buffer);
  for (const [at, value] of [[20, edge], [24, edge], [40, 1]] as const) view.setUint32(at, value, true);
  for (const [at, value] of [[80, head.length], [88, edge * edge], [96, edge * edge]] as const) view.setBigUint64(at, BigInt(value), true);
  assert.equal(picture(large, DESK, 16).charge, edge * edge);
  const [made] = await answers([{ file: large, format: PLAIN, from: 0 }]);
  const [level] = made?.levels ?? [];
  assert.deepEqual([made?.levels?.length, level?.data.length], [1, 4096 * 4096 * 4]);
  const pixels = new Uint32Array(level?.data.buffer as ArrayBuffer);
  assert.ok(pixels.every((pixel) => pixel === pixels[0]));
  assert.deepEqual([...(level?.data.subarray(0, 4) ?? [])], ORANGE);
});

test("a texture whose levels are not what it says they are is refused, and answers no pixel", async () => {
  const at = (name: string, change: (bytes: Uint8Array, view: DataView) => void) => {
    const bytes = file(name);
    change(bytes, new DataView(bytes.buffer));
    return { file: bytes, format: PLAIN, from: 0 };
  };
  const level = (view: DataView) => Number(view.getBigUint64(80, true));
  const refused = await answers([
    // Zstandard that is no frame, that unpacks to less than its level, and that unpacks to more.
    at("uastc_zstd.ktx2", (bytes, view) => bytes.fill(0xff, level(view), level(view) + 8)),
    at("uastc_zstd.ktx2", (_, view) => {
      view.setBigUint64(80, view.getBigUint64(104, true), true);
      view.setBigUint64(88, view.getBigUint64(112, true), true);
    }),
    at("uastc_zstd.ktx2", (_, view) => {
      view.setBigUint64(104, view.getBigUint64(80, true), true);
      view.setBigUint64(112, view.getBigUint64(88, true), true);
    }),
    // What the levels of BasisLZ share, broken.
    at("basis.ktx2", (bytes) => bytes.fill(0xff, 0xc8, 0xc8 + 40)),
    { file: new Uint8Array(400), format: PLAIN, from: 0 },
  ]);
  assert.deepEqual(refused, [{}, {}, {}, {}, {}]);
});

// ── what starts it ────────────────────────────────────────

test("a worker that is sent what does not arrive says so, and so does one whose levels cannot be sent; one that can say nothing fails aloud", async () => {
  const [said, aloud]: [Answer[], unknown[]] = [[], []];
  let refuses = (_: Answer) => false;
  const { tell, loses } = running({
    postMessage: (answer) => {
      if (refuses(answer)) throw new Error("not sent");
      said.push(structuredClone(answer));
    },
    reportError: (why) => void aloud.push(why),
  });
  const says = async (ask: Ask) => {
    const before = said.length + aloud.length;
    tell(ask);
    while (said.length + aloud.length === before) await settle(1);
  };
  loses();
  assert.deepEqual([said, aloud.length], [[{}], 0]);
  tell({ basis: BASIS });
  const asked = { file: file("basis.ktx2"), format: PLAIN, from: 0 };
  refuses = (answer) => answer.levels !== undefined;
  await says(asked);
  assert.deepEqual([said, aloud.length], [[{}, {}], 0]);
  refuses = () => true;
  await says(asked);
  await says({ ...asked, file: new Uint8Array(8) });
  assert.deepEqual([said.length, aloud.map(String)], [2, ["Error: not sent", "Error: not sent"]]);
});

/** Workers as a page starts them, each kept, and each run by a realm of its own unless a test answers for it. */
function workers(t: TestContext, runs = true, refuses: (data: Begin | Ask) => boolean = () => false) {
  const made: FakeWorker[] = [];
  class FakeWorker extends EventTarget {
    ended = false;
    readonly asked: Ask[] = [];
    readonly begun: Begin[] = [];
    readonly #tell = realm((data) => this.says(data));
    constructor() {
      super();
      made.push(this);
    }
    postMessage(data: Begin | Ask): void {
      if (refuses(data)) throw new Error("not sent");
      if ("basis" in data) this.begun.push(data);
      else this.asked.push(data);
      if (runs) this.#tell(data);
    }
    terminate(): void {
      this.ended = true;
    }
    /** What its starter hears of it, by listening alone. */
    says(data: Answer): void {
      this.dispatchEvent(new MessageEvent("message", { data }));
    }
    fails(how: "error" | "messageerror"): void {
      this.dispatchEvent(new Event(how));
    }
  }
  const was = globalThis.Worker;
  globalThis.Worker = FakeWorker as never;
  t.after(() => void (globalThis.Worker = was));
  return made;
}
/** A texture that is never answered is what these look for: it is not waited for without end. */
const SETTLES = { timeout: 5000 };
/** A context that samples what `names` names. */
const samples = (...names: string[]) => ({ getExtension: (name: string) => (names.includes(name) ? {} : null) }) as Pick<WebGL2RenderingContext, "getExtension">;
const goes = () => new AbortController().signal;
const [astc, bc7, etc, s3tc, s3tcSrgb] = ["WEBGL_compressed_texture_astc", "EXT_texture_compression_bptc", "WEBGL_compressed_texture_etc", "WEBGL_compressed_texture_s3tc", "WEBGL_compressed_texture_s3tc_srgb"] as const;

test("a texture becomes the best format its device samples, in linear light and as sRGB, and plain pixels where it samples none", async (t) => {
  workers(t);
  for (const [device, uastc, etc1s, block] of [
    [[astc, bc7, etc, s3tc, s3tcSrgb], RGBA_ASTC_4x4_Format, RGBA_ETC2_EAC_Format, 16],
    [[bc7, s3tc, s3tcSrgb], RGBA_BPTC_Format, RGBA_BPTC_Format, 16],
    [[etc], RGBA_ETC2_EAC_Format, RGBA_ETC2_EAC_Format, 16],
    [[s3tc, s3tcSrgb], RGBA_S3TC_DXT5_Format, RGBA_S3TC_DXT5_Format, 16],
    [[s3tc], RGBAFormat, RGBAFormat, 64],
    [[], RGBAFormat, RGBAFormat, 64],
  ] as const) {
    const transcoder = new Transcoder(samples(...device), BASIS);
    assert.equal(transcoder.block, block);
    for (const [name, format] of [["uastc.ktx2", uastc], ["uastc_zstd.ktx2", uastc], ["basis.ktx2", etc1s]] as const) {
      const read = picture(file(name), DESK, transcoder.block);
      const made = await transcoder.transcode(read, goes());
      assert.deepEqual([made.format, made.width, made.height], [format, read.width, read.height], `${name} by ${device}`);
      // The ledger was charged what is put on the graphics card, to the byte.
      assert.equal(made.levels.reduce((sum, { data }) => sum + data.length, 0), read.charge);
    }
    transcoder.dispose();
  }
});

test("a hand draws from the first level that fits it, and as plain pixels where that level's edges are not multiples of four", () => {
  const drawn = (width: number, height: number, block: 16 | 64 = 16) => {
    const { shrink, ktx2: read, charge } = picture(ktx2({ width, height, levels: 3 }), HAND, block);
    return [shrink, read?.from, read?.block, charge];
  };
  assert.deepEqual(drawn(4096, 4096), [2, 1, 16, (512 * 512 + 256 * 256) * 16]);
  assert.deepEqual(drawn(4096, 4096, 64), [2, 1, 64, (2048 * 2048 + 1024 * 1024) * 4]);
  assert.deepEqual(drawn(4096, 20), [2, 1, 64, (2048 * 10 + 1024 * 5) * 4]);
  assert.deepEqual(drawn(2048, 20), [1, 0, 16, (512 * 5 + 256 * 3 + 128 * 2) * 16]);
});

test("a texture inside a model is found in its file and transcoded from it, and the file keeps its bytes", async (t) => {
  workers(t);
  const read = inspectGlb(file("textured.glb"), DESK, 64);
  assert.ok("ok" in read);
  const [inside] = read.ok.pictures.filter(({ media }) => media === "ktx2");
  assert.ok(inside);
  const was = inside.bytes.slice();
  const transcoder = new Transcoder(samples(), BASIS);
  const made = await transcoder.transcode(inside, goes());
  assert.deepEqual([made.width, made.height, made.levels.length, colours(made.levels[0]?.data as Uint8Array)], [8, 4, 4, [ORANGE.join()]]);
  assert.deepEqual(inside.bytes, was);
  transcoder.dispose();
});

test("one worker is started for the first texture and takes them in turn; a texture that fails ends it, and the next begins with a new one", SETTLES, async (t) => {
  const made = workers(t, false);
  const transcoder = new Transcoder(samples(), BASIS);
  assert.equal(made.length, 0);
  const read = picture(file("basis.ktx2"), DESK, 64);
  const [first, second, third, fourth] = [1, 2, 3, 4].map(() => transcoder.transcode(read, goes()));
  const level = { data: new Uint8Array(64), width: 4, height: 4 };
  assert.deepEqual([made.length, made[0]?.begun.length, made[0]?.asked.length], [1, 1, 1]);
  made[0]?.says({ levels: [level] });
  assert.deepEqual(await first, { format: RGBAFormat, width: 4, height: 4, levels: [level] });
  assert.deepEqual([made.length, made[0]?.asked.length], [1, 2]);
  made[0]?.says({});
  await assert.rejects(second as Promise<unknown>);
  assert.deepEqual([made.length, made[0]?.ended, made[1]?.begun.length, made[1]?.asked.length], [2, true, 1, 1]);
  // So does a worker that ends by itself.
  made[1]?.fails("error");
  await assert.rejects(third as Promise<unknown>);
  made[2]?.says({ levels: [level] });
  assert.equal((await fourth)?.levels.length, 1);
  assert.deepEqual(made.map(({ ended }) => ended), [true, true, false]);
  transcoder.dispose();
  assert.deepEqual(made.map(({ ended }) => ended), [true, true, true]);
});

test("what is called off is let go of at once: a texture that waits is never asked for, and one that is worked on ends its worker, whose late answer is nobody's", SETTLES, async (t) => {
  const made = workers(t, false);
  const transcoder = new Transcoder(samples(), BASIS);
  const read = picture(file("basis.ktx2"), DESK, 64);
  const [working, waiting, ended] = [new AbortController(), new AbortController(), new AbortController()];
  const asked = [transcoder.transcode(read, working.signal), transcoder.transcode(read, waiting.signal), transcoder.transcode(read, goes())];
  ended.abort();
  await assert.rejects(transcoder.transcode(read, ended.signal));

  waiting.abort();
  await assert.rejects(asked[1] as Promise<unknown>);
  assert.deepEqual([made.length, made[0]?.ended, made[0]?.asked.length], [1, false, 1]);

  working.abort();
  await assert.rejects(asked[0] as Promise<unknown>);
  assert.deepEqual([made.length, made[0]?.ended, made[1]?.asked.length], [2, true, 1]);
  let done = false;
  void asked[2]?.then(() => (done = true));
  const level = { data: new Uint8Array(64), width: 4, height: 4 };
  made[0]?.says({ levels: [level] });
  await settle();
  assert.equal(done, false);
  made[1]?.says({ levels: [level] });
  await settle();
  assert.equal(done, true);
  // One that was made is not called off any more.
  working.abort();

  // The end of the stage is the end of its worker and of all that waited, and nothing begins after it.
  const last = [transcoder.transcode(read, goes()), transcoder.transcode(read, goes())];
  transcoder.dispose();
  for (const one of last) await assert.rejects(one);
  await assert.rejects(transcoder.transcode(read, goes()));
  assert.deepEqual([made.length, made[1]?.ended], [2, true]);
});

test("an answer that does not arrive is one that failed: its texture is answered, and what waits begins with a new worker", SETTLES, async (t) => {
  const made = workers(t, false);
  const transcoder = new Transcoder(samples(), BASIS);
  const read = picture(file("basis.ktx2"), DESK, 64);
  const [first, second] = [transcoder.transcode(read, goes()), transcoder.transcode(read, goes())];
  made[0]?.fails("messageerror");
  await assert.rejects(first);
  assert.deepEqual([made.length, made[0]?.ended, made[1]?.asked.length], [2, true, 1]);
  // The one that ended is nobody's any more, whatever it still says.
  made[0]?.fails("messageerror");
  made[0]?.fails("error");
  made[1]?.says({ levels: [{ data: new Uint8Array(64), width: 4, height: 4 }] });
  assert.equal((await second).levels.length, 1);
  transcoder.dispose();
});

test("one signal that calls off several textures starts no worker for any of them, and what is left begins with one", SETTLES, async (t) => {
  const made = workers(t, false);
  const transcoder = new Transcoder(samples(), BASIS);
  const read = picture(file("basis.ktx2"), DESK, 64);
  const several = new AbortController();
  const off = [1, 2, 3].map(() => transcoder.transcode(read, several.signal));
  const stays = transcoder.transcode(read, goes());
  several.abort();
  for (const one of off) await assert.rejects(one);
  assert.deepEqual(made.map(({ ended, asked }) => [ended, asked.length]), [[true, 1], [false, 1]]);
  made[1]?.says({ levels: [{ data: new Uint8Array(64), width: 4, height: 4 }] });
  assert.equal((await stays).levels.length, 1);
  transcoder.dispose();
});

test("a worker that cannot be sent its module, or a texture, is ended", SETTLES, async (t) => {
  for (const refuses of [(data: Begin | Ask) => "basis" in data, (data: Begin | Ask) => "file" in data]) {
    const made = workers(t, false, refuses);
    const transcoder = new Transcoder(samples(), BASIS);
    const read = picture(file("basis.ktx2"), DESK, 64);
    for (const one of await Promise.allSettled([transcoder.transcode(read, goes()), transcoder.transcode(read, goes())])) assert.equal(one.status, "rejected");
    assert.deepEqual(made.map(({ ended }) => ended), [true, true]);
    transcoder.dispose();
  }
});

test("where no worker can be started, every texture is answered: it could not be made", async (t) => {
  const was = globalThis.Worker;
  t.after(() => void (globalThis.Worker = was));
  globalThis.Worker = class {
    constructor() {
      throw new Error("not here");
    }
  } as never;
  const transcoder = new Transcoder(samples(), BASIS);
  const read = picture(file("basis.ktx2"), DESK, 64);
  for (const one of await Promise.allSettled([transcoder.transcode(read, goes()), transcoder.transcode(read, goes())])) assert.equal(one.status, "rejected");
});
