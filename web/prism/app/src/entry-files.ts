// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A file of an entry, read whole.

import { fromBase64, joined } from "./blobs.ts";
import { Refused } from "./kernel.ts";
import type { Kernel } from "./kernel.ts";
import type { Page } from "./parts.ts";

/** What a version that is another by now is refused with. */
export const replaced = (error: unknown): "changed" => {
  if (error instanceof Refused && error.refusal.reason === "version_replaced") return "changed";
  throw error;
};

/**
 * A file of the source of `entry`, or of its version where that is named, whole and as it was at once: every piece is of
 * what the first was of. It is "changed" where that is there no more. `digest` is of the version's files, as they were listed.
 * Why it could not be read is said while it `isWanted`.
 */
export async function whole(kernel: Kernel, page: Page, entry: string, path: string, isWanted: () => boolean, digest?: string): Promise<{ bytes: Uint8Array<ArrayBuffer>; revision: number } | "changed" | undefined> {
  const parts: Uint8Array<ArrayBuffer>[] = [];
  let revision: number | undefined;
  for (let from: number | undefined = 0; from !== undefined; ) {
    const start: number = from;
    const of: string | undefined = digest;
    const answer = await page.does(() => kernel.call("entry.inspect", { entry, file: path, ...(start > 0 ? { from: start } : {}), ...(of ? { digest: of } : {}) }).catch(replaced), "That file could not be read.", (sentence) => void (isWanted() && page.say(sentence)));
    if (!isWanted()) return undefined;
    if (!answer || answer === "changed") return answer;
    let piece;
    if ("file" in answer) {
      piece = answer.file;
      if (piece.revision !== (revision ??= piece.revision)) return "changed";
    } else if ("held" in answer) {
      piece = answer.held;
      digest = piece.digest;
    } else return undefined;
    parts.push("text" in piece.content ? new TextEncoder().encode(piece.content.text) : fromBase64(piece.content.base64));
    from = piece.next;
  }
  return { bytes: joined(parts), revision: revision ?? 0 };
}
