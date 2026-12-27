// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a lower ring may name. The catalog generates a list for each family,
// the build gathers them in the order of their names, and a name that is on
// none of them is never forwarded: the operations and streams only the
// kernel may use (`kernel_only`) are on none. Until the lists are gathered,
// nothing is on any.

/** One family's lists: the operations and the streams a lower ring may name, the operations of them that the home takes at HTTP's door alone and no socket carries, and those a tincture's app may ask to do as its person, which let nobody call one. */
export type Lists = { readonly [kind in "operations" | "http" | "streams" | "requestable"]?: readonly string[] };

const held = { operations: new Set<string>(), http: new Set<string>(), streams: new Set<string>(), requestable: new Set<string>() };

/** Takes every family's lists, as the build gathered them. */
export function gather(families: readonly Lists[]): void {
  for (const family of families) {
    for (const [kind, names] of Object.entries(held)) for (const name of family[kind as keyof Lists] ?? []) names.add(name);
  }
}

/** Whether the catalog has `name` on the list `kind`. */
export const may = (kind: keyof Lists, name: string): boolean => held[kind].has(name);
