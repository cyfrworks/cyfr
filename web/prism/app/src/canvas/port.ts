// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The canvas's way to its home, over the application's one way out.

import { type Kernel, Refused } from "../kernel.ts";
import type { CanvasPort } from "./types.ts";

/** An asset read that can be attempted again once the home is reachable: by the reasons a host gives for one that it did not do for want of reach, of leave or of room. */
export function assetInterrupted(error: unknown): boolean {
  if (error instanceof Refused) return ["not_granted", "uncertain", "epoch_over", "busy"].includes(error.refusal.reason);
  return error instanceof Error && error.name === "AbortError";
}

export function canvasPort(kernel: Pick<Kernel, "call" | "sub" | "asset">): CanvasPort {
  return {
    call: (op, args) => kernel.call(op, args),
    sub: (stream, subject, on, cursor) => kernel.sub(stream, subject, on, cursor),
    asset: (thread, blob, called) => kernel.asset(thread, blob, called),
  };
}
