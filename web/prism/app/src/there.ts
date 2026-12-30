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

/** Reads what is there, all of it of one revision, or nothing where there is no file. */
export async function there({ piece, says, send, unshown }: Reads): Promise<There | undefined> {
  const other = async (why: string, size: number, revision: number) => ({ revision, now: { says: says(size), ...(await unshown(why, size, revision)) } });
  try {
    // It may be written between two pieces of it: then it is read once more, from its beginning.
    for (let tries = 0; tries < 2; tries++) {
      const parts: Uint8Array<ArrayBuffer>[] = [];
      let first: number | undefined;
      let read = 0;
      for (let from: number | undefined = 0; from !== undefined; ) {
        const { content, next, revision, size }: Piece = await piece(from);
        if (revision !== (first ??= revision)) break;
        if ((size ?? read) > SHOWN) return await other("It is too long to show here", size ?? read, revision);
        const bytes = "text" in content ? new TextEncoder().encode(content.text) : fromBase64(content.base64);
        parts.push(bytes);
        read += bytes.length;
        if (next === undefined) {
          const text = textOf(joined(parts));
          return text === undefined ? await other("It is not text", read, revision) : { revision, now: { says: says(read), shown: [el("p", { class: "quiet" }, "All of it, as it is now:"), el("pre", { class: "log" }, text)], send } };
        }
        from = next;
      }
    }
  } catch (error) {
    if (error instanceof Refused && error.refusal.reason === "file_not_found") return undefined;
    throw error;
  }
  throw new Error("changed as it was read");
}
