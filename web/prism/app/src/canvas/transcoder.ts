// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// KTX2 textures as this device's graphics card holds them. Which format each
// encoding becomes is read once from what the context can sample; where it
// samples none, a texture becomes plain pixels. The work is done in a worker
// that is started for the first texture, one at a time in the order they are
// asked for. What is called off stops at once, its worker with it.

import { RGBAFormat, RGBA_ASTC_4x4_Format, RGBA_BPTC_Format, RGBA_ETC2_EAC_Format, RGBA_S3TC_DXT5_Format } from "three";

import { type Answer, type Ask, work } from "./basis.worker.ts";
import type { Levels } from "./gltf3d.ts";
import type { Picture } from "./glb.ts";
import type { BlockBytes, Ktx2Encoding } from "./ktx2.ts";

interface Format {
  /** The extensions it is sampled by, in linear light and as sRGB. */
  needs: string[];
  /** Its number to three, and to the Basis transcoder. */
  three: Levels["format"];
  basis: number;
}

// Each holds alpha and takes 16 bytes a block, which is what a home counts.
const ASTC: Format = { needs: ["WEBGL_compressed_texture_astc"], three: RGBA_ASTC_4x4_Format, basis: 10 };
const BC7: Format = { needs: ["EXT_texture_compression_bptc"], three: RGBA_BPTC_Format, basis: 6 };
const ETC2: Format = { needs: ["WEBGL_compressed_texture_etc"], three: RGBA_ETC2_EAC_Format, basis: 1 };
const BC3: Format = { needs: ["WEBGL_compressed_texture_s3tc", "WEBGL_compressed_texture_s3tc_srgb"], three: RGBA_S3TC_DXT5_Format, basis: 3 };
const PLAIN: Format = { needs: [], three: RGBAFormat, basis: 13 };

/** The formats each encoding may become, the one that keeps most of it first: UASTC is a part of ASTC, and ETC1S of ETC2. */
const UASTC = [ASTC, BC7, ETC2, BC3, PLAIN];
const BECOMES: Record<Ktx2Encoding, Format[]> = { etc1s: [ETC2, BC7, ASTC, BC3, PLAIN], uastc: UASTC, uastc_zstd: UASTC };

/** One texture that was asked for. The first of them is the one being worked on. */
interface Job {
  ask: () => Ask;
  signal: AbortSignal;
  format: Levels["format"];
  settle(made: Levels | undefined): void;
}

/** Encodes binary bytes as base64 in chunks so large modules stay under argument limits. */
function encode(bytes: Uint8Array): string {
  let text = "";
  for (let at = 0; at < bytes.length; at += 0x8000) text += String.fromCharCode(...bytes.subarray(at, at + 0x8000));
  return btoa(text);
}

export class Transcoder {
  /** What a block takes in the format this device picked. */
  readonly block: BlockBytes;
  readonly #formats: Record<Ktx2Encoding, Format>;
  readonly #basis: Uint8Array;
  #source: string | undefined;
  #jobs: Job[] = [];
  #worker: Worker | undefined;
  #ended = false;

  /** `basis` is the Basis transcoder's module. */
  constructor(context: Pick<WebGL2RenderingContext, "getExtension">, basis: Uint8Array) {
    const samples = (format: Format) => format.needs.every((name) => context.getExtension(name) !== null);
    const picked = (encoding: Ktx2Encoding) => BECOMES[encoding].find(samples) as Format;
    this.#formats = { etc1s: picked("etc1s"), uastc: picked("uastc"), uastc_zstd: picked("uastc_zstd") };
    this.block = this.#formats.uastc === PLAIN ? 64 : 16;
    this.#basis = basis;
  }

  /** A KTX2 texture whose header was held to its rule, from the level this screen draws first. Rejects where it cannot be made, or `signal` calls it off. */
  transcode({ bytes, ktx2 }: Picture, signal: AbortSignal): Promise<Levels> {
    return new Promise((done, failed) => {
      if (this.#ended || signal.aborted || !ktx2) return failed(new Error("not transcoded"));
      const { three: format, basis } = ktx2.block === 64 ? PLAIN : this.#formats[ktx2.encoding];
      const off = () => this.#callOff(job);
      const job: Job = {
        ask: () => ({ file: bytes.slice(), format: basis, from: ktx2.from }),
        signal,
        format,
        settle: (made) => {
          signal.removeEventListener("abort", off);
          if (made) done(made);
          else failed(new Error("not transcoded"));
        },
      };
      signal.addEventListener("abort", off);
      if (this.#jobs.push(job) === 1) this.#next();
    });
  }

  dispose(): void {
    this.#ended = true;
    this.#stop();
    for (const job of this.#jobs.splice(0)) job.settle(undefined);
    if (this.#source) {
      URL.revokeObjectURL(this.#source);
      this.#source = undefined;
    }
  }

  #callOff(job: Job): void {
    const at = this.#jobs.indexOf(job);
    this.#jobs.splice(at, 1);
    job.settle(undefined);
    if (at !== 0) return;
    this.#stop();
    this.#next();
  }

  #next(): void {
    // One signal may call off several: no worker is started for any of them.
    while (this.#jobs[0]?.signal.aborted) this.#jobs.shift()?.settle(undefined);
    const job = this.#jobs[0];
    if (!job) return;
    try {
      const worker = this.#worker ?? this.#start();
      const ask = job.ask();
      worker.postMessage(ask, [ask.file.buffer]);
    } catch {
      this.#answered({});
    }
  }

  #start(): Worker {
    // Embed the pinned module in the worker script at creation so no message can supply executable code.
    const source = (this.#source ??= URL.createObjectURL(new Blob([`(${work})(${JSON.stringify(encode(this.#basis))})`], { type: "text/javascript" })));
    // It is held from the moment there is one, so that whatever fails next ends it.
    const worker = (this.#worker = new Worker(source));
    // One that was stopped may have answered already: what it says is of nothing that is waited for.
    const answered = (answer: Answer) => worker === this.#worker && this.#answered(answer);
    // They are listened for: not every engine has a property for each, and one that is set where there is none hears nothing.
    worker.addEventListener("message", ({ data }: MessageEvent<Answer>) => void answered(data));
    for (const fails of ["error", "messageerror"]) worker.addEventListener(fails, () => void answered({}));
    return worker;
  }

  #answered({ levels }: Answer): void {
    const job = this.#jobs.shift();
    const [largest] = levels ?? [];
    // A module that failed is not asked again: the next texture begins with a new one.
    if (!largest) this.#stop();
    job?.settle(levels && largest && { format: job.format, width: largest.width, height: largest.height, levels });
    this.#next();
  }

  #stop(): void {
    this.#worker?.terminate();
    this.#worker = undefined;
  }
}
