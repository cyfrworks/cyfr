// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a person meets who has said nothing here yet: whose CYFR this is, and
// the first thing to do in it.

import { button, el } from "./dom.ts";
import { aquaFace } from "./icons.ts";
import type { Ground } from "./parts.ts";
import { SOUL } from "./settings/aqua.ts";
import { goesTo, hostOf, listed } from "./settings/credentials.ts";

/** What today's thread is, for whoever asks at its title too. */
export const TODAY = "Today is your thread with your Aqua, a new one each day.";

/** What their Aqua is set up to think with, in words, or nothing where that needs a key and none here goes where it is asked. */
async function ready({ kernel }: Ground): Promise<string | undefined> {
  const { crew } = (await kernel.call("crew.inspect", { name: SOUL })).crew;
  const brain = crew.brain ?? crew.release.brain;
  if (!brain) return undefined;
  if ("program" in brain) return `It thinks with your program ${brain.program.name}. Write below.`;
  const answer = await kernel.call("entry.inspect", { entry: brain.model.reagent });
  if (!("entry" in answer)) return undefined;
  const { described, changes } = answer.entry;
  const { needs = {}, defaults } = (described?.manifest ?? {}) as { needs?: Record<string, { hosts?: string[] }>; defaults?: Record<string, unknown> };
  const values: Record<string, unknown> = { ...defaults, ...changes };
  const asked = Object.values(needs).flatMap(({ hosts = [] }) => hosts).map((host) => host.replace(/\{(\w+)\}/g, (_, name) => String(values[name] ?? "")));
  const [own, { shares }] = await Promise.all([listed({ kernel }), kernel.call("share.list", {}).then((answer) => ("shares" in answer ? answer : { shares: undefined }))]);
  const keys = [...own.filter(({ state }) => state === "live"), ...(shares?.offered ?? [])].filter(({ kind }) => kind === "api_key" || kind === "oauth");
  // Whether one of them fits is known once it is asked: the answer says so then.
  return asked.some((host) => keys.some(({ hosts }) => goesTo(hosts, hostOf(host) ?? host))) ? "It is set up, with a key for its model. Write below." : undefined;
}

/** `again` looks anew whether it is set up: something was done since. */
export function first(ground: Ground): { element: HTMLElement; again(): void } {
  const { kernel, people, go } = ground;
  const runs = people.me?.administrator === true;
  // Said by who reads it: whoever runs this CYFR has the key to add, and anybody else may be given one.
  const stands = el("p", {}, runs
    ? "It begins on an OpenAI model and needs a key for that. Add yours, or choose something else. Then write below."
    : "It begins on an OpenAI model and has no key for that yet. Whoever runs this CYFR can share one with you, or you can add your own.");
  const add = button("Add a credential", () => kernel.form("secret_form").catch(() => undefined), { class: "primary" });
  const needed = stands.textContent;
  let looks = 0;
  const again = () => {
    const mine = ++looks;
    void ready(ground).catch(() => undefined).then((is) => {
      if (mine !== looks) return;
      stands.textContent = is ?? needed;
      add.hidden = is !== undefined;
    });
  };
  again();
  return {
    again,
    element: el("div", { class: "first" },
      aquaFace(),
      el("strong", {}, runs ? "This CYFR is yours to run" : "Welcome"),
      el("p", {}, TODAY),
      stands,
      el("div", { class: "acts" }, add, button("Open Your Aqua", () => go({ page: "settings", section: "aqua" }))),
      runs && el("p", { class: "quiet" }, "You let people in, and set what each may take up."),
      runs && el("div", { class: "acts" }, button("People", () => go({ page: "settings", section: "people" })), button("Limits", () => go({ page: "settings", section: "home" }))),
    ),
  };
}
