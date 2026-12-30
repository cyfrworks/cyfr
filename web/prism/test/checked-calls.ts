// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import { afterEach } from "node:test";
import { CallArgumentsError, callProblem } from "./call-arguments.ts";

const faults: string[] = [];
const expected: { op: string; problem: RegExp }[] = [];

/** The test expects the home to refuse this malformed call once. */
export function expectMalformedCall(op: string, problem: RegExp): void {
  expected.push({ op, problem });
}

// A page can handle a refusal. The test still fails for its invalid call.
afterEach(() => {
  const result = [...faults.splice(0), ...expected.splice(0).map(({ op }) => `Expected a malformed ${op} call`)];
  if (result.length) throw new CallArgumentsError(result.join("\n"));
});

export function checkedCall(op: string, args: unknown): string | undefined {
  const why = callProblem(op, args);
  const at = why ? expected.findIndex(({ op: name, problem }) => name === op && problem.test(why)) : -1;
  if (at >= 0) {
    expected.splice(at, 1);
    return why;
  }
  if (why && !faults.includes(why)) {
    faults.push(why);
    console.error(why);
  }
  return why;
}
