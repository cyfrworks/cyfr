// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What starts an entry by itself, and is paused as that goes or is switched
// off.

import type { Kernel } from "./kernel.ts";
import { quoted } from "../../shared/src/names.ts";

/** All that `page` tells, one answer after another. */
async function all<Item, After>(page: (after?: After) => Promise<{ items: Item[]; next?: After | undefined }>): Promise<Item[]> {
  const items: Item[] = [];
  let next: After | undefined;
  do {
    const answer: { items: Item[]; next?: After | undefined } = await page(next);
    items.push(...answer.items);
    next = answer.next;
  } while (next !== undefined);
  return items;
}

/** Each schedule, feed and webhook that starts `entry`, whichever version of it, and is not paused or over already. */
export async function starting(kernel: Kernel, entry: string): Promise<string[]> {
  const starts = (named: string) => named.split(":").slice(0, 2).join(":") === entry;
  const [schedules, feeds, webhooks] = await Promise.all([
    all(async (after?: string) => {
      const { schedules } = await kernel.call("schedule.list", after ? { after } : {});
      return { items: schedules.schedules, next: schedules.next };
    }),
    all(async (after?: string) => {
      const { feeds } = await kernel.call("feed.list", after ? { after } : {});
      return { items: feeds.feeds, next: feeds.next };
    }),
    all(async (after?: string) => {
      const { webhooks } = await kernel.call("webhook.list", after ? { after } : {});
      return { items: webhooks.webhooks, next: webhooks.next };
    }),
  ]);
  const active = ({ state }: { state: string }) => state === "active";
  return [
    ...schedules.filter((one) => active(one) && "reagent" in one.starts && starts(one.starts.reagent)).map(({ title }) => `the schedule ${quoted(title)}`),
    ...feeds.filter((one) => active(one) && starts(one.entry)).map(({ label }) => `the feed ${quoted(label)}`),
    ...webhooks.filter((one) => active(one) && "reagent" in one.starts && starts(one.starts.reagent)).map(({ title }) => `the webhook ${quoted(title)}`),
  ];
}
