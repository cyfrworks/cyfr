// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The canvas's way to its home, over the application's one way out.

import type { Kernel } from "../kernel.ts";
import type { CanvasPort } from "./types.ts";

export function canvasPort(kernel: Pick<Kernel, "call" | "sub" | "asset">): CanvasPort {
  return {
    call: (op, args) => kernel.call(op, args),
    sub: (stream, subject, on, cursor) => kernel.sub(stream, subject, on, cursor),
    asset: (thread, blob, called) => kernel.asset(thread, blob, called),
  };
}
