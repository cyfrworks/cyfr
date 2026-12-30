// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What is at a place where a file would be written. It is written over only
// as its person saw it: a text is shown whole, and what cannot be shown says
// that it was not.

import { fromBase64, joined, textOf } from "./blobs.ts";
import { el } from "./dom.ts";
import { Refused } from "./kernel.ts";
import type { There } from "./parts.ts";

/** The most of a file that a page shows. */
export const SHOWN = 2_000_000;

/** A piece of a file, as its home reads it. */
interface Piece {
  content: { text: string } | { base64: string };
  revision: number;
  /** Of the whole file, where its home says it. */
  size?: number;
  next?: number;
}
/** What is said and offered of a file that is not shown. With no `send` it is not written over from here. */
export interface Unshown {
  shown: Node[];
  send?: string;
}
interface Reads {
  piece(from: number): Promise<Piece>;
  /** What would write over it. */
  says(size: number): string;
  send: string;
  /** For what is no text, or too long: `why` says which. */
  unshown(why: string, size: number, revision: number): Unshown | Promise<Unshown>;
}

/** A file whole and of one revision, or how long it is where that is more than a page shows. */
type Whole = { revision: number; size: number; bytes?: Uint8Array<ArrayBuffer> };

/** Reads a file a piece at a time, for as long as it `isWanted`, and to nothing once it is not. Rejects where it is written again and again meanwhile. */
export async function whole(piece: (from: number) => Promise<Piece>, isWanted: () => boolean = () => true): Promise<Whole | undefined> {
  // It may be written between two pieces of it: then it is read once more, from its beginning.
  for (let tries = 0; tries < 2; tries++) {
    const parts: Uint8Array<ArrayBuffer>[] = [];
    let first: number | undefined;
    let read = 0;
    for (let from: number | undefined = 0; from !== undefined; ) {
      const start: number = from;
      const came: Piece | undefined = await piece(start).catch((error: unknown) => {
        // What was to go on from there is shorter by now.
        if (start > 0 && error instanceof Refused && error.refusal.reason === "piece_invalid") return undefined;
        throw error;
      });
      if (!isWanted()) return undefined;
      if (!came) break;
      const { content, next, revision, size } = came;
      if (revision !== (first ??= revision)) break;
      if ((size ?? read) > SHOWN) return { revision, size: size ?? read };
      const bytes = "text" in content ? new TextEncoder().encode(content.text) : fromBase64(content.base64);
      parts.push(bytes);
      read += bytes.length;
      if (next === undefined) return { revision, size: read, bytes: joined(parts) };
      from = next;
    }
  }
  throw new Error("changed as it was read");
}

/** What a home says of a file that is not there, and of one whose entry has no source, or is gone itself. */
const NOTHING = ["file_not_found", "entry_not_found"];

/** Reads what is there, or nothing where there is no file. */
export async function there({ piece, says, send, unshown }: Reads): Promise<There | undefined> {
  try {
    const file = await whole(piece);
    if (!file) return undefined;
    const { revision, size, bytes } = file;
    const text = bytes && textOf(bytes);
    if (text !== undefined) return { revision, now: { says: says(size), shown: [el("p", { class: "quiet" }, "All of it, as it is now:"), el("pre", { class: "log" }, text)], send } };
    return { revision, now: { says: says(size), ...(await unshown(bytes ? "It is not text" : "It is too long to show here", size, revision)) } };
  } catch (error) {
    if (error instanceof Refused && NOTHING.includes(error.refusal.reason)) return undefined;
    throw error;
  }
}
