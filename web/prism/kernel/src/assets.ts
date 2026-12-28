// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The broker reads whole assets at the home's HTTP door, four pieces at
// once. A grant binds an admitted asset to its thread while an admitted
// canvas stream covers it. Without a grant, each delivery requires a fresh
// piece from the home, even when the bytes are cached by hash.

import { fromBase64 } from "./bytes.ts";
import type { Clock, Posted } from "./sync.ts";
import { type Fault, LIMITS, count, isObject } from "./wire/port.ts";
import { readRejection } from "./wire/rejection.ts";

/** A whole asset, which is what its hash says. */
export type Asset = { media: string; bytes: Uint8Array<ArrayBuffer> };
type Piece = Asset & { size: number };

/** The streams that cover the thread they are of. */
const COVERS: readonly string[] = ["canvas.changes", "canvas.presence"];
const PIECE_BYTES = 131_072;
/** The most pieces that are asked for at once. */
const OUTSTANDING = 4;
const FIRST_RETRY_MS = 250;
const LAST_RETRY_MS = 8_000;

/** How each container begins. Every decoder is the application's. */
const BEGINS: Record<string, string> = { glb: "glTF", vrm: "glTF", png: "\x89PNG\r\n\x1a\n", jpeg: "\xff\xd8\xff", webp: "RIFF", ktx2: "\xabKTX 20\xbb\r\n\x1a\n" };
function signs({ media, bytes }: Asset): boolean {
  const has = (what: string, at = 0) => [...what].every((letter, nth) => bytes[at + nth] === letter.charCodeAt(0));
  if (!has(BEGINS[media] as string)) return false;
  if (media === "webp") return has("WEBP", 8);
  // A glTF container says its version and its own length, and a VRM is one.
  const words = new DataView(bytes.buffer);
  return BEGINS[media] !== "glTF" || (bytes.length >= 12 && words.getUint32(4, true) === 2 && words.getUint32(8, true) === bytes.length);
}

/** The piece of `answer` that begins at `from`, or nothing: of a length its place does not have, or naming another next. */
function pieceOf(answer: unknown, from: number): Piece | undefined {
  const piece = isObject(answer) ? answer.piece : undefined;
  if (!isObject(piece)) return undefined;
  const { media, size, base64, next } = piece;
  if (typeof media !== "string" || !Object.hasOwn(BEGINS, media) || !count(size) || size > LIMITS.asset_bytes || from >= size || typeof base64 !== "string") return undefined;
  const length = Math.min(size - from, PIECE_BYTES);
  const bytes = base64.length === Math.ceil(length / 3) * 4 && !/\s/.test(base64) ? fromBase64(base64) : undefined;
  return bytes?.length === length && next === (from + length < size ? from + length : undefined) ? { media, size, bytes } : undefined;
}

const hashOf = async (bytes: Uint8Array<ArrayBuffer>) => `sha256:${Array.from(new Uint8Array(await crypto.subtle.digest("SHA-256", bytes)), (byte) => byte.toString(16).padStart(2, "0")).join("")}`;

/** One reading of an asset for a thread, whoever asked for it. */
interface Read {
  nth: number;
  key: string;
  thread: string;
  blob: string;
  askers: number;
  over: AbortController;
  came: Promise<Asset | Fault>;
  settle(came: Asset | Fault): void;
}

export class Assets {
  readonly #post: (body: string, signal: AbortSignal) => Promise<Posted | undefined>;
  readonly #clock: Clock;
  readonly #room: number;
  #live = false;
  #last = 0;
  /** The open streams the home admitted, by their numbers, and the thread each covers. */
  readonly #covers = new Map<number, string>();
  /** What the home admitted under a stream that covers its thread, as `keyOf` spells it. */
  readonly #grants = new Set<string>();
  /** The bytes there are, by their hash: the one that was used last is the last. */
  readonly #kept = new Map<string, Asset>();
  readonly #reads = new Map<string, Read>();
  /** The pieces that wait for room. */
  #line: { read: Read; go(hasRoom: boolean): void }[] = [];
  #out = 0;

  /** `post` posts to the door for a call, and `room` is the most bytes it keeps. */
  constructor(post: (body: string, signal: AbortSignal) => Promise<Posted | undefined>, clock: Clock, room: number) {
    [this.#post, this.#clock, this.#room] = [post, clock, room];
  }

  /** The home agreed over the socket, or the socket is lost: with it every grant ends, and every reading. */
  connected(is: boolean): void {
    this.#live = is;
    if (is) return this.#pump();
    this.#covers.clear();
    this.#grants.clear();
    for (const read of this.#reads.values()) this.#end(read, "not_granted");
  }

  /** The stream `reader` brought something: the home admitted it, and what it is of is covered. */
  covered(reader: number, stream: string, thread: unknown): void {
    if (this.#live && COVERS.includes(stream) && typeof thread === "string") this.#covers.set(reader, thread);
  }

  /** The stream `reader` is over, for whatever reason. */
  uncovered(reader: number): void {
    const thread = this.#covers.get(reader);
    this.#covers.delete(reader);
    if (thread !== undefined && !this.#isCovered(thread)) this.ended(thread);
  }

  /** The home refused the thread, or it is none of its person's any more: nothing of it is given out until it is admitted again. */
  ended(thread: string): void {
    for (const [reader, of] of this.#covers) if (of === thread) this.#covers.delete(reader);
    for (const grant of this.#grants) if (grant.startsWith(`${thread} `)) this.#grants.delete(grant);
    for (const read of this.#reads.values()) if (read.thread === thread) this.#end(read, "not_granted");
  }

  /** Its person sits in the shared threads `seated` and in no other: whatever is of another ends. */
  seated(seated: ReadonlySet<unknown>): void {
    const known = [...this.#covers.values(), ...[...this.#reads.values()].map(({ thread }) => thread)];
    for (const thread of new Set(known)) if (thread.startsWith("sth_") && !seated.has(thread)) this.ended(thread);
  }

  /** The asset `blob` of `thread`, or why it is not given out. `called` is whoever asked calling it off. */
  async ask(thread: string, blob: string, called: AbortSignal): Promise<Asset | Fault> {
    const key = `${thread} ${blob}`;
    while (!called.aborted) {
      const kept = this.#kept.get(blob);
      if (kept && this.#grants.has(key)) return this.#use(blob, kept);
      const joined = this.#reads.get(key);
      const read = joined ?? this.#begin(key, thread, blob);
      read.askers++;
      const leaves = () => void (--read.askers === 0 && this.#end(read, "not_granted"));
      called.addEventListener("abort", leaves, { once: true });
      const came = await read.came;
      called.removeEventListener("abort", leaves);
      // What another asked for was admitted for that one alone, unless a stream covers the thread: this one is asked for itself.
      if (called.aborted) break;
      if (!joined || typeof came === "string") return came;
    }
    return "not_granted";
  }

  #isCovered(thread: string): boolean {
    return [...this.#covers.values()].includes(thread);
  }

  #use(blob: string, asset: Asset): Asset {
    this.#kept.delete(blob);
    this.#kept.set(blob, asset);
    return asset;
  }

  #begin(key: string, thread: string, blob: string): Read {
    let settle = (_: Asset | Fault) => {};
    const came = new Promise<Asset | Fault>((resolve) => void (settle = resolve));
    const read: Read = { nth: this.#last++, key, thread, blob, askers: 0, over: new AbortController(), came, settle };
    this.#reads.set(key, read);
    void this.#read(read);
    return read;
  }

  /** Ends a reading: what was asked for is given up, and what there was of it let go. */
  #end(read: Read, came: Asset | Fault): void {
    if (this.#reads.get(read.key) !== read) return;
    this.#reads.delete(read.key);
    this.#line = this.#line.filter((queued) => {
      if (queued.read !== read) return true;
      queued.go(false);
      return false;
    });
    read.over.abort();
    read.settle(came);
  }

  /** Reads `blob` whole, or one piece of it where its bytes are here: that says whether the home still admits it. */
  async #read(read: Read): Promise<void> {
    const { blob, thread, key, over } = read;
    const first = await this.#piece(read, 0);
    if (!first) return;
    const kept = this.#kept.get(blob);
    const asset = kept ?? { media: first.media, bytes: new Uint8Array(first.size) };
    const { media, bytes } = asset;
    if (kept) {
      if (media !== first.media || bytes.length !== first.size || !first.bytes.every((byte, at) => bytes[at] === byte)) return this.#end(read, "asset_corrupt");
    } else {
      bytes.set(first.bytes);
      const rest = Array.from({ length: Math.ceil(first.size / PIECE_BYTES) - 1 }, async (_, nth) => {
        const from = (nth + 1) * PIECE_BYTES;
        const piece = await this.#piece(read, from);
        if (piece && piece.media === media && piece.size === first.size) bytes.set(piece.bytes, from);
        else this.#end(read, "asset_corrupt");
      });
      await Promise.all(rest);
      if (over.signal.aborted) return;
      if ((await hashOf(bytes)) !== blob || !signs(asset)) return this.#end(read, "asset_corrupt");
    }
    // What gave the right may have ended while it was hashed.
    if (over.signal.aborted) return;
    this.#use(blob, asset);
    if (this.#isCovered(thread)) this.#grants.add(key);
    this.#evict(blob);
    this.#end(read, asset);
  }

  /** One piece, asked for until the home answers it. Nothing where the reading is over. */
  async #piece(read: Read, from: number): Promise<Piece | undefined> {
    const { thread, blob, over } = read;
    for (let wait = FIRST_RETRY_MS; !over.signal.aborted; wait = Math.min(wait * 2, LAST_RETRY_MS)) {
      const room = await new Promise<boolean>((go) => (this.#line.push({ read, go }), this.#pump()));
      if (!room) return undefined;
      const said = over.signal.aborted ? undefined : await this.#post(JSON.stringify({ thread, blob, ...(from > 0 ? { from } : {}) }), over.signal);
      const answer = await said?.json().catch(() => undefined);
      this.#out--;
      this.#pump();
      if (over.signal.aborted) return undefined;
      const piece = said?.ok ? pieceOf(answer, from) : undefined;
      if (piece) return piece;
      const why = said?.ok ? "corrupt" : readRejection(answer)?.class;
      if (why === "forbidden" || why === "not_found") return void this.ended(thread);
      // It has no room now, or was not reached: it is asked again.
      if (why && why !== "rate_limited" && why !== "unavailable" && why !== "timeout") return void this.#end(read, "asset_corrupt");
      await new Promise<void>((go) => {
        const wake = () => (this.#clock.cancel(timer), over.signal.removeEventListener("abort", wake), go());
        const timer = this.#clock.after(wait, wake);
        over.signal.addEventListener("abort", wake, { once: true });
      });
    }
  }

  /** Lets pieces go while there is room, the oldest reading's first. */
  #pump(): void {
    this.#line.sort((a, b) => a.read.nth - b.read.nth);
    while (this.#live && this.#out < OUTSTANDING) {
      const next = this.#line.shift();
      if (!next) return;
      this.#out++;
      next.go(true);
    }
  }

  /** Lets bytes go until there is room: those no grant names first, and of each the ones that were used longest ago. What was just used stays. */
  #evict(but: string): void {
    let held = [...this.#kept.values()].reduce((sum, { bytes }) => sum + bytes.length, 0);
    for (const granted of [false, true]) {
      for (const [blob, { bytes }] of this.#kept) {
        if (held <= this.#room) return;
        if (blob === but || [...this.#grants].some((grant) => grant.endsWith(` ${blob}`)) !== granted) continue;
        this.#kept.delete(blob);
        held -= bytes.length;
      }
    }
  }
}
