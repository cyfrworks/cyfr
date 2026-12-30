// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import { afterEach } from "node:test";
import { CallArgumentsError, callProblem } from "./call-arguments.ts";

const faults: string[] = [];

// A page can handle a refusal. The test still fails for its invalid call.
afterEach(() => {
  if (faults.length) throw new CallArgumentsError(faults.splice(0).join("\n"));
});

export function checkedCall(op: string, args: unknown): string | undefined {
  const why = callProblem(op, args);
  if (why && !faults.includes(why)) {
    faults.push(why);
    console.error(why);
  }
  return why;
}
