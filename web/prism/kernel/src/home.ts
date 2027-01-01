// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The home a form of the kernel's is of, as every form asks it. A browser's
// page asks over its own session, and the desktop app's by its host, which
// holds the session and lets each form call what it has to and no more.

import type { Outcome } from "./outcome.ts";
import { isObject } from "./wire/port.ts";

export interface Home {
  /** The home's exact origin. */
  readonly origin: string;
  /** The host of the account service whose pages and keys are this home's people's. */
  readonly accounts: string;
  /** What its person has the form in. */
  readonly shownIn: "browser" | "app";
  /** Makes a call. One that has to be signed for is kept, and is made again once it is. */
  call(op: string, args: Record<string, unknown>): Promise<Outcome>;
  /** Reads the projection `stream` of its person's own until `end` is called: `heard` is told that it said something, and `lost` that it says nothing for now. `again` has it read as after a change. */
  follows(stream: string, hears: { heard(): void; lost(): void }): { again(): void; end(): void };
  /** Whether a call that waits for `card` is kept here, to be made again. */
  holds(card: string): boolean;
  /** Takes its person to `url`, a provider's page that the last answer named, or says on the page that is open why it could not. */
  visit(url: string): void;
  /** Opens the page of its person's devices at their account beside this one, or says on the page that is open why it could not. Nothing comes back from there. */
  devices(): void;
}

/** How others reach a home, as it says it: by the CYFR app with its private link, and at the address that a browser opens, from anywhere or inside its operator's own network alone. */
export interface Ways {
  readonly app: boolean;
  readonly browser?: string;
  readonly network?: string;
}

/** Whether what the home said of its person (`athanor.get`) has them administer it. */
export const administers = (me: Outcome): boolean => "ok" in me && isObject(me.ok) && isObject(me.ok.athanor) && me.ok.athanor.administrator === true;

/** How others reach the home, or nothing where it did not say. That is an administrator's to know, and nobody else's page asks for it: it would stand among their decisions as refused. */
export async function readWays(home: Home, isAdministrator: boolean | Promise<boolean> = home.call("athanor.get", {}).then(administers)): Promise<Ways | undefined> {
  if (isAdministrator !== true && !(await isAdministrator)) return undefined;
  const outcome = await home.call("settings.ways", {});
  const ways = "ok" in outcome && isObject(outcome.ok) ? outcome.ok.ways : undefined;
  return isObject(ways) && typeof ways.app === "boolean" ? (ways as unknown as Ways) : undefined;
}

/** Every page of the list `held` in what `op` answers as `name`, each asked for after the last `key` of the one before, with what else is `asked` of each. Nothing when it cannot be read whole. */
export async function readList(home: Home, op: string, name: string, key: string, held = name, asked: Record<string, unknown> = {}): Promise<Record<string, unknown>[] | undefined> {
  const all: Record<string, unknown>[] = [];
  for (let more = true; more; ) {
    const outcome = await home.call(op, all.length > 0 ? { ...asked, after: all.at(-1)?.[key] } : asked);
    const page = "ok" in outcome && isObject(outcome.ok) ? outcome.ok[name] : undefined;
    if (!isObject(page) || !Array.isArray(page[held])) return undefined;
    all.push(...page[held].filter(isObject));
    more = (page.more === true || page.next !== undefined) && page[held].length > 0;
  }
  return all;
}
