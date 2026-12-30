// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A file of a stored version, read whole.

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
 * A file of `version`, whole: every piece is of what the first was of. It is "changed" where that is there no more. `digest` is
 * of the version's files, as they were listed. Why it could not be read is said while it `isWanted`.
 */
export async function whole(kernel: Kernel, page: Page, version: string, path: string, isWanted: () => boolean, digest?: string): Promise<Uint8Array<ArrayBuffer> | "changed" | undefined> {
  const parts: Uint8Array<ArrayBuffer>[] = [];
  for (let from: number | undefined = 0; from !== undefined; ) {
    const start: number = from;
    const of: string | undefined = digest;
    const answer = await page.does(() => kernel.call("entry.inspect", { entry: version, file: path, ...(start > 0 ? { from: start } : {}), ...(of ? { digest: of } : {}) }).catch(replaced), "That file could not be read.", (sentence) => void (isWanted() && page.say(sentence)));
    if (!isWanted()) return undefined;
    if (!answer || answer === "changed") return answer;
    if (!("held" in answer)) return undefined;
    const { content, next } = answer.held;
    digest = answer.held.digest;
    parts.push("text" in content ? new TextEncoder().encode(content.text) : fromBase64(content.base64));
    from = next;
  }
  return joined(parts);
}
