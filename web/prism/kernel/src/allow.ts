// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a lower ring may name. The catalog generates a list for each family,
// the build gathers them in the order of their names, and a name that is on
// none of them is never forwarded: the operations and streams only the
// kernel may use (`kernel_only`) are on none. Until the lists are gathered,
// nothing is on any.

/** One family's list: what the kernel forwards for a frame. */
export interface Lists {
  readonly operations: readonly string[];
  readonly streams: readonly string[];
}

const operations = new Set<string>();
const streams = new Set<string>();

/** Takes every family's lists, as the build gathered them. */
export function gather(families: readonly Lists[]): void {
  for (const family of families) {
    for (const name of family.operations) operations.add(name);
    for (const name of family.streams) streams.add(name);
  }
}

/** Whether a lower ring may call `name`. */
export const mayCall = (name: string): boolean => operations.has(name);

/**
 * Whether a tincture's app may ask to do `name` as its person: the catalog's
 * `requestable` operations, a list of its own and no part of what the
 * application may call. The catalog marks none.
 */
const requestable: ReadonlySet<string> = new Set();
export const mayRequest = (name: string): boolean => requestable.has(name);

/** Whether a lower ring may read the stream `name`. */
export const mayRead = (name: string): boolean => streams.has(name);
