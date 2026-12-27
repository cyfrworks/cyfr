// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a lower ring may name. The catalog generates a list for each family,
// the build gathers them in the order of their names, and a name that is on
// none of them is never forwarded: the operations and streams only the
// kernel may use (`kernel_only`) are on none. Until the lists are gathered,
// nothing is on any.

/** One family's list: what the kernel forwards for a frame, and what a tincture's app may ask for. */
export interface Lists {
  readonly operations?: readonly string[];
  readonly http?: readonly string[];
  readonly streams?: readonly string[];
  readonly requestable?: readonly string[];
}

const held = { operations: new Set<string>(), http: new Set<string>(), streams: new Set<string>(), requestable: new Set<string>() };

/** Takes every family's lists, as the build gathered them. */
export function gather(families: readonly Lists[]): void {
  for (const family of families) {
    for (const [kind, names] of Object.entries(held)) for (const name of family[kind as keyof Lists] ?? []) names.add(name);
  }
}

/** Whether a lower ring may call `name`, which goes over the socket: not one that the home takes at HTTP's door alone. */
export const mayCall = (name: string): boolean => held.operations.has(name) && !held.http.has(name);

/**
 * Whether a tincture's app may ask to do `name` as its person: the catalog's
 * `requestable` operations, a list of its own and no part of what the
 * application may call.
 */
export const mayRequest = (name: string): boolean => held.requestable.has(name);

/** Whether a lower ring may read the stream `name`. */
export const mayRead = (name: string): boolean => held.streams.has(name);
