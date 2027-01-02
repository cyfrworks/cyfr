// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Whether a key here goes where an Aqua's model is asked, by what the
// application reads of its person already: what the Aqua uses, where
// that is asked, their own credentials, and what is shared with them.

import type { Brain } from "./gen/crew.ts";
import type { Offered, Share } from "./gen/share.ts";
import { SERVICES, type Service } from "../../shared/src/services.ts";
import { Refused } from "./kernel.ts";
import type { Ground } from "./parts.ts";
import { SOUL } from "./settings/aqua.ts";
import { goesTo, hostOf, listed } from "./settings/credentials.ts";

/** How one of the crew stands with a key: it thinks with a program, which needs none here, or with a model. Of the person's Aqua: nobody of the crew is it yet. */
export type Keyed =
  | { nobody: true }
  | { program: string }
  | {
      /** Where its model is asked. */
      asked: string;
      /** Whether a key of the person's own, or one shared with them, goes there. Whether it is taken is known once it is asked. */
      fits: boolean;
      /** Whether one of their own does. */
      mine: boolean;
      /** The keys that are shared with them, where none of theirs goes there. */
      lent: Offered[];
    };

/** All that the person shares and all that is shared with them, of every page of the list: a page holds both, so the next begins after the later of its two last ones. */
export async function sharesOf(kernel: Ground["kernel"]): Promise<{ yours: Share[]; offered: Offered[] }> {
  const [yours, offered]: [Share[], Offered[]] = [[], []];
  for (let after: string | undefined, more = true; more; ) {
    const answer = await kernel.call("share.list", after ? { after } : {});
    if (!("shares" in answer)) break;
    yours.push(...answer.shares.yours);
    offered.push(...answer.shares.offered);
    after = [answer.shares.yours.at(-1)?.share, answer.shares.offered.at(-1)?.share].filter((share) => share !== undefined).sort().at(-1);
    more = answer.shares.more && after !== undefined;
  }
  return { yours, offered };
}
/** A key that an Aqua may use, by the hosts it goes to. */
type Key = { name: string; hosts: readonly string[] };
/** Every key of the person's own that is in use, and each that is shared with them. */
export async function keysOf({ kernel }: Pick<Ground, "kernel">): Promise<{ own: Key[]; offered: Offered[] }> {
  const [own, { offered }] = await Promise.all([listed({ kernel }), sharesOf(kernel)]);
  return { own: own.filter(({ state, kind }) => state === "live" && (kind === "api_key" || kind === "oauth")), offered: offered.filter(({ kind }) => kind === "api_key") };
}
/** A key that goes to a service. Where it is not the person's own it is `shared`, and says who shares it where one person alone shares one that goes there: of several the home chooses, and no page knows whose it takes. */
export interface Fits {
  service: Service;
  shared?: { by?: string };
}
/** Such a key, or who shares one with the person that goes to no service. */
export type Has = Fits | { elsewhere: string };
/**
 * The first service that a key goes to which the person has, or which is shared with them: what
 * somebody with no crew yet uses in one press. Where none goes to a service and one is shared with them all the same,
 * who shares that (`elsewhere`): nobody knows whether it is for a model, and the set-up says how one that is gets used.
 */
export async function keyFor(ground: Pick<Ground, "kernel">): Promise<Has | undefined> {
  const { own, offered } = await keysOf(ground);
  const mine = SERVICES.find(({ host }) => goesThere(own, host));
  if (mine) return { service: mine };
  for (const service of SERVICES) {
    const shared = sharedBy(offered, service);
    if (shared) return { service, shared };
  }
  return offered[0] && { elsewhere: offered[0].owner };
}
/** Whether one of the keys `offered` to the person goes to `service`, and who shares it where one person alone does. */
export function sharedBy(offered: readonly Offered[], { host }: Service): { by?: string } | undefined {
  const owners = new Set(offered.filter((key) => goesThere([key], host)).map(({ owner }) => owner));
  const [by] = owners;
  return owners.size === 0 ? undefined : owners.size === 1 && by !== undefined ? { by } : {};
}
/** Whether one of `keys` goes to `host`. */
export const goesThere = (keys: readonly Key[], host: string) => keys.some(({ hosts }) => goesTo(hosts, host));

/**
 * Those of `keys` that seem to be meant for `service` and go elsewhere: by a host of the same domain, or by what their
 * person calls them. One that goes to another service is meant for that.
 */
export function astray({ title, host }: Service, keys: readonly Key[]): Key[] {
  const domainOf = (host: string) => host.split(".").slice(-2).join(".");
  const isMeant = ({ name, hosts }: Key) => hosts.some((of) => domainOf(of) === domainOf(host)) || name.toLowerCase().includes(title.toLowerCase());
  return keys.filter((key) => isMeant(key) && !SERVICES.some(({ host }) => goesThere([key], host)));
}

/** Who of the crew is the person's Aqua, by name: the role is one member's, and nobody's before the first is added. */
export const aquaIs = async ({ kernel }: Pick<Ground, "kernel">): Promise<string | undefined> => (await kernel.call("crew.list", {})).crew.aqua.is;

/** What `name` of the crew uses, whoever is the person's Aqua where none is named. Of an Aqua that `nobody` is, nothing. */
export async function usedBy({ kernel }: Pick<Ground, "kernel">, name: string = SOUL): Promise<{ brain?: Brain; nobody?: true }> {
  const who = name === SOUL ? await aquaIs({ kernel }) : name;
  if (who === undefined) return { nobody: true };
  const { brain } = (await kernel.call("crew.inspect", { name: who })).crew.crew;
  return brain ? { brain } : {};
}

/** The program that the person's own Aqua uses, by its name, where it uses one. */
export async function aquasProgram(ground: Pick<Ground, "kernel">): Promise<string | undefined> {
  const { brain } = await usedBy(ground);
  return brain && "program" in brain ? brain.program.name : undefined;
}

/** How `name` of the crew, the person's own Aqua where none is named, stands with a key. Nothing where that cannot be read. */
export async function keyed(ground: Pick<Ground, "kernel">, name: string = SOUL): Promise<Keyed | undefined> {
  const { brain, nobody } = await usedBy(ground, name);
  return nobody ? { nobody } : keyedAs(ground, brain);
}

/** Why an entry is not looked at: it is not in its person's place. */
const NOT_THERE = "entry_not_found";
/** How long an entry that is not there is waited for, each time longer: some seconds in all. */
const YET_MS = [300, 600, 1_200, 2_400, 4_800];
/**
 * Looks at the entry that asks a model. What a CYFR comes with is in a new person's place a moment after that is made:
 * one that is not there is waited for, and is nothing where it does not come.
 */
async function inspected({ kernel }: Pick<Ground, "kernel">, entry: string) {
  for (let waited = 0; ; waited++) {
    try {
      return await kernel.call("entry.inspect", { entry });
    } catch (error) {
      if (!(error instanceof Refused) || error.refusal.reason !== NOT_THERE) throw error;
      const wait = YET_MS[waited];
      if (wait === undefined) return undefined;
      await new Promise((resolve) => setTimeout(resolve, wait));
    }
  }
}

/** How whoever uses `brain` stands with a key. */
export async function keyedAs({ kernel }: Pick<Ground, "kernel">, brain: Brain | undefined): Promise<Keyed | undefined> {
  if (!brain) return undefined;
  if ("program" in brain) return { program: brain.program.name };
  const answer = await inspected({ kernel }, brain.model.reagent);
  if (!answer || !("entry" in answer)) return undefined;
  const { described, changes } = answer.entry;
  const { needs = {}, defaults } = (described?.manifest ?? {}) as { needs?: Record<string, { hosts?: string[] }>; defaults?: Record<string, unknown> };
  const values: Record<string, unknown> = { ...defaults, ...changes };
  const asked = Object.values(needs).flatMap(({ hosts = [] }) => hosts).map((host) => host.replace(/\{(\w+)\}/g, (_, name) => String(values[name] ?? ""))).map((host) => hostOf(host) ?? host);
  const [first] = asked;
  if (first === undefined) return undefined;
  const { own, offered } = await keysOf({ kernel });
  const mine = asked.some((host) => goesThere(own, host));
  const fits = mine || asked.some((host) => goesThere(offered, host));
  return { asked: first, fits, mine, lent: fits ? [] : offered };
}
