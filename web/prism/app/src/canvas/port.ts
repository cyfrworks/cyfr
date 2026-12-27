// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The canvas's way to its home, over the application's one way out.

import type { Kernel } from "../kernel.ts";
import type { CanvasPort } from "./types.ts";

type Loose = { call(op: string, args: object): Promise<unknown>; sub(stream: string, subject: object, on: object, cursor?: string): () => void };

export function canvasPort(kernel: Pick<Kernel, "call" | "sub" | "asset">): CanvasPort {
  const loose = kernel as unknown as Loose;
  return {
    call: (op, args) => loose.call(op, args) as never,
    sub: (stream, subject, on, cursor) => loose.sub(stream, subject, on, cursor),
    asset: (thread, blob, called) => kernel.asset(thread, blob, called),
  };
}
