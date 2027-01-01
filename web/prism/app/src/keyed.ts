// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Whether a key here goes where an Aqua's model is asked, by what the
// application reads of its person already: what the Aqua uses, where
// that is asked, their own credentials, and what is shared with them.

import type { Brain } from "./gen/crew.ts";
import type { Offered } from "./gen/share.ts";
import { SERVICES, type Service } from "./known.ts";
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
      /** The keys that are shared with them, where none of theirs goes there. */
      lent: Offered[];
    };

/** A key that an Aqua may use, by the hosts it goes to. */
type Key = { name: string; hosts: readonly string[] };
/** Every key of the person's own that is in use, and each that is shared with them. */
export async function keysOf({ kernel }: Pick<Ground, "kernel">): Promise<{ own: Key[]; offered: Offered[] }> {
  const [own, answer] = await Promise.all([listed({ kernel }), kernel.call("share.list", {})]);
  const offered = "shares" in answer ? answer.shares.offered : [];
  return { own: own.filter(({ state, kind }) => state === "live" && (kind === "api_key" || kind === "oauth")), offered: offered.filter(({ kind }) => kind === "api_key") };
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

/** What the role of the person's Aqua is, as the list of the crew says it apart from its members: its own words and tools, and who of the crew has it. */
export interface Role {
  text: string;
  tools: string[];
  revision: number;
  shipped: boolean;
  offered?: boolean;
  /** The member who is the Aqua. Nobody is before the first member is added. */
  is?: string;
}
/** Who of the crew is the person's Aqua, by name, or nobody. */
export async function aquaIs({ kernel }: Pick<Ground, "kernel">): Promise<string | undefined> {
  return ((await kernel.call("crew.list", {})).crew as { aqua?: Role }).aqua?.is;
}

/** What `name` of the crew uses, whoever is the person's Aqua where none is named: what their person chose, and what their release has. Nothing of an Aqua that nobody is. */
export async function usedBy({ kernel }: Pick<Ground, "kernel">, name: string = SOUL): Promise<{ brain?: Brain; release?: Brain; nobody?: true }> {
  const who = name === SOUL ? await aquaIs({ kernel }) : name;
  if (who === undefined) return { nobody: true };
  const { brain, release } = (await kernel.call("crew.inspect", { name: who })).crew.crew;
  return { ...(brain && { brain }), ...(release.brain && { release: release.brain }) };
}

/** The program that the person's own Aqua uses, by its name, where it uses one. */
export async function aquasProgram(ground: Pick<Ground, "kernel">): Promise<string | undefined> {
  const { brain, release } = await usedBy(ground);
  const uses = brain ?? release;
  return uses && "program" in uses ? uses.program.name : undefined;
}

/** How `name` of the crew, the person's own Aqua where none is named, stands with a key. Nothing where that cannot be read. */
export async function keyed(ground: Pick<Ground, "kernel">, name: string = SOUL): Promise<Keyed | undefined> {
  const { brain, release, nobody } = await usedBy(ground, name);
  return nobody ? { nobody } : keyedAs(ground, brain ?? release);
}

/** How whoever uses `brain` stands with a key. */
export async function keyedAs({ kernel }: Pick<Ground, "kernel">, brain: Brain | undefined): Promise<Keyed | undefined> {
  if (!brain) return undefined;
  if ("program" in brain) return { program: brain.program.name };
  const answer = await kernel.call("entry.inspect", { entry: brain.model.reagent });
  if (!("entry" in answer)) return undefined;
  const { described, changes } = answer.entry;
  const { needs = {}, defaults } = (described?.manifest ?? {}) as { needs?: Record<string, { hosts?: string[] }>; defaults?: Record<string, unknown> };
  const values: Record<string, unknown> = { ...defaults, ...changes };
  const asked = Object.values(needs).flatMap(({ hosts = [] }) => hosts).map((host) => host.replace(/\{(\w+)\}/g, (_, name) => String(values[name] ?? ""))).map((host) => hostOf(host) ?? host);
  const [first] = asked;
  if (first === undefined) return undefined;
  const { own, offered } = await keysOf({ kernel });
  const fits = asked.some((host) => goesThere([...own, ...offered], host));
  return { asked: first, fits, lent: fits ? [] : offered };
}
