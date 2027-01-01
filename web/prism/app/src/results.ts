// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a page shows of what the feeds returned. Their list and their results
// are read apart, and either may be the newer one: what is shown is where the
// two agree, whichever of them came first.

import type { Feed, Value } from "./gen/feed.ts";

/** The feeds of the list as it was read, and how many results had come as it was asked for. */
export interface Listed {
  feeds: readonly Pick<Feed, "name" | "kept_at">[];
  asOf: number;
}
/** A result, the `nth` that came. */
export interface Came {
  value: Value;
  nth: number;
}

/**
 * Of each feed that stands in the list the result that the list says it keeps, by when that came: those are `shown`. The
 * list `isBehind` where it says otherwise than a result that came since it was asked for: read again, it knows of that one.
 */
export function agreed({ feeds, asOf }: Listed, results: readonly Came[]): { shown: Value[]; isBehind: boolean } {
  const kept = new Map(feeds.map(({ name, kept_at }) => [name, kept_at]));
  return {
    shown: [...kept].flatMap(([name, at]) => results.findLast(({ value }) => value.name === name && value.at === at)?.value ?? []),
    isBehind: results.some(({ value: { name, at }, nth }) => nth > asOf && kept.has(name) && kept.get(name) !== at),
  };
}

/** The feeds and their results as both come, each in its own time. */
export class Results {
  #listed: Listed = { feeds: [], asOf: 0 };
  #results: Came[] = [];
  #came = 0;
  #asked = 0;

  /** The list is asked for, all of it or one more piece of it: what is there of it then is as old as it was. */
  asks(isWhole: boolean): void {
    this.#asked = isWhole ? this.#came : this.#listed.asOf;
  }

  /** The list as it was read, by the asking that was the last. */
  lists(feeds: Listed["feeds"]): void {
    this.#listed = { feeds, asOf: this.#asked };
  }

  /** A result came. Of its feed the one that is shown is held beside it, until the list speaks of another. */
  brings(value: Value): void {
    const { shown } = this.now;
    this.#results = [...this.#results.filter((one) => one.value.name !== value.name || shown.includes(one.value)), { value, nth: ++this.#came }];
  }

  /** The results are read from their beginning. */
  clear(): void {
    this.#results = [];
  }

  get now(): ReturnType<typeof agreed> {
    return agreed(this.#listed, this.#results);
  }
}
