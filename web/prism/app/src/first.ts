// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a person meets who has said nothing here yet: whose CYFR this is, and
// the first thing to do in it.

import { button, el } from "./dom.ts";
import { aquaFace } from "./icons.ts";
import type { Ground } from "./parts.ts";

/** What today's thread is, for whoever asks at its title too. */
export const TODAY = "Today is your thread with your Aqua, a new one each day.";

export function first({ kernel, people, go }: Ground): HTMLElement {
  const runs = people.me?.administrator === true;
  const step = el("div", {});
  /** Whether they have a key an Aqua may think with, or may have been lent one. None where the home does not say. */
  const hasKey = async (): Promise<boolean | undefined> => {
    try {
      const [own, lent] = await Promise.all([kernel.call("vault.list", {}), kernel.call("share.list", {})]);
      return ("entries" in own && own.entries.entries.some(({ kind, state }) => kind === "api_key" && state === "live")) || ("shares" in lent && lent.shares.offered.length > 0);
    } catch {
      return undefined;
    }
  };
  const read = async () => {
    // It thinks with what CYFR comes with, as long as its person chose nothing else.
    if ((await hasKey()) !== false) return step.replaceChildren(el("p", {}, "Write to it below."));
    step.replaceChildren(
      el("p", {}, "It begins on an OpenAI model. Add your key for it, or choose something else. Then write below."),
      el("div", { class: "acts" },
        button("Add a credential", async () => {
          await kernel.form("secret_form").catch(() => undefined);
          await read();
        }, { class: "primary" }),
        button("Open Your Aqua", () => go({ page: "settings", section: "aqua" })),
      ),
    );
  };
  void read();
  return el("div", { class: "first" },
    aquaFace(),
    el("strong", {}, runs ? "This CYFR is yours to run" : "Welcome"),
    el("p", {}, TODAY),
    step,
    runs && el("p", { class: "quiet" }, "You let people in, and set what each may take up."),
    runs && el("div", { class: "acts" }, button("People", () => go({ page: "settings", section: "people" })), button("Limits", () => go({ page: "settings", section: "home" }))),
  );
}
