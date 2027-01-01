// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What is shown of the feeds' results, from their list and the results as
// they come, in every order.

import assert from "node:assert/strict";
import { test } from "node:test";

import type { Value } from "../src/gen/feed.ts";
import { Results, agreed } from "../src/results.ts";

const result = (name: string, at: number): Value => ({ feed: "std", name, label: name, revision: at, at, result: { value: at } });

test("a result is shown only for a feed that the list has, and only where both say the same of when it came", () => {
  const results = [result("oslo", 1), result("oslo", 2), result("rome", 1), result("gone", 1)].map((value, nth) => ({ value, nth: nth + 1 }));
  const shown = (feeds: { name: string; kept_at?: number }[], asOf = 9) => agreed({ feeds, asOf }, results);
  assert.deepEqual(shown([{ name: "rome", kept_at: 1 }, { name: "oslo", kept_at: 2 }]), { shown: [result("rome", 1), result("oslo", 2)], isBehind: false });
  assert.deepEqual(shown([{ name: "oslo", kept_at: 1 }]).shown, [result("oslo", 1)]);
  for (const feeds of [[], [{ name: "oslo" }], [{ name: "oslo", kept_at: 3 }]]) assert.deepEqual(shown(feeds), { shown: [], isBehind: false });
  // It is read again for what came since it was asked for, and for nothing else.
  assert.equal(shown([{ name: "oslo", kept_at: 1 }], 1).isBehind, true);
  assert.equal(shown([{ name: "oslo", kept_at: 1 }], 2).isBehind, false);
  assert.equal(shown([{ name: "rome", kept_at: 1 }], 0).isBehind, false);
});

test("in every order of what the home does, when its list is answered and when its results arrive, the page ends with what the home keeps, and shows no result beside a list that says otherwise", () => {
  type Kept = { name: string; kept_at?: number };
  /** What the home does: a feed brings a result, is changed, which clears that, is deleted, or is made. */
  const DOES: Record<string, (feeds: Kept[], at: number) => Kept[]> = {
    brings: (feeds, at) => feeds.map((one) => (one.name === "a" ? { ...one, kept_at: at } : one)),
    changes: (feeds) => feeds.map(({ name, ...rest }) => (name === "a" ? { name } : { name, ...rest })),
    deletes: (feeds) => feeds.filter(({ name }) => name !== "a"),
    makes: (feeds) => (feeds.some(({ name }) => name === "a") ? feeds : [{ name: "a" }, ...feeds]),
  };
  let count = 0;
  const follows = (moves: string[]) => {
    // `s` is the next result on its way arriving, `l` the list on its way being answered as the home stood as it read it, `r` the page reading it for another reason, and `m` the home reading what it was asked.
    const results = new Results();
    let [feeds, at]: [Kept[], number] = [[{ name: "a", kept_at: 1 }, { name: "b", kept_at: 1 }], 1];
    const stream: Value[] = feeds.map(({ name }) => result(name, 1));
    let asked: { read?: Kept[] } | undefined;
    let asks = 0;
    const ask = () => (results.asks(true), (asked = {}), asks++);
    const looks = () => {
      const { shown, isBehind } = results.now;
      if (isBehind && !asked) ask();
      return shown;
    };
    const step = (move: string) => {
      if (move === "s") {
        const value = stream.shift();
        if (value) results.brings(value);
      } else if (move === "m") {
        if (asked) asked.read ??= feeds;
      } else if (move === "l") {
        if (!asked) return;
        results.lists(asked.read ?? feeds);
        asked = undefined;
      } else if (move === "r") ask();
      else {
        feeds = (DOES[move] as (typeof DOES)[string])(feeds, ++at);
        if (move === "brings" && feeds.some(({ name }) => name === "a")) stream.push(result("a", at));
        // The home tells that something ran or was changed, and the page reads the list again for that.
        else ask();
      }
      looks();
    };
    ask();
    for (const move of moves) step(move);
    for (let turn = 0; stream.length > 0 || asked; turn++) {
      assert.ok(turn < 20, `${moves}: it comes to rest`);
      step(stream.length > 0 ? "s" : "l");
    }
    const kept = feeds.filter(({ kept_at }) => kept_at !== undefined);
    assert.deepEqual(looks().map(({ name, at }) => [name, at]), kept.map(({ name, kept_at }) => [name, kept_at]), `${moves}`);
    assert.ok(asks <= 1 + 2 * moves.length);
    count++;
  };
  const all = [...Object.keys(DOES), "s", "m", "l", "r"];
  const orders = (length: number, before: string[] = []): void => {
    follows(before);
    if (length > 0) for (const move of all) orders(length - 1, [...before, move]);
  };
  orders(5);
  assert.ok(count > 30_000, `${count} orders`);
});
