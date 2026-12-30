// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What there is to get: the entries one registry says it has, a page at a
// time, and the words to look for one by. Which registry is asked is on the
// screen before anything is, and it is that one that is asked. What it says
// is an outsider's, and is shown as text.

import { button, el } from "./dom.ts";
import type { Published } from "./gen/registry.ts";
import { type Listing, type Page, empty, metadata, part, pill, row } from "./parts.ts";

/** What the registries of this person and of this CYFR have, as a part of `page`. `then` follows once an entry was got. */
export function published(page: Page, then: () => unknown): HTMLElement {
  const { kernel } = page.ground;
  const shown = el("div", {}, el("p", { class: "loading", role: "status" }, "Reading registries…"));
  const read = async () => {
    const answer = await page.does(() => kernel.call("registry.inspect", {}), "Your registries could not be read.");
    if (!answer) return shown.replaceChildren(button("Try again", read));
    const { registries, defaults } = answer.registries;
    const known = [...new Set([...registries.map(({ address }) => address), ...defaults.registries])];
    if (known.length === 0) return shown.replaceChildren(empty("No registry is chosen. Add one in Settings, under Registries, to see what it has."));
    const where = el("select", { "aria-label": "Registry to look in" }, ...known.map((address) => el("option", { value: address }, address)));
    where.value = known[0] ?? "";
    const text = el("input", { type: "search", placeholder: "Search what it has…", "aria-label": "Search what it has" });
    const found: Listing = list(page, () => ({ registry: where.value, text: text.value.trim() }), then);
    where.addEventListener("change", () => void found.again());
    text.addEventListener("keydown", (event) => void (event.key === "Enter" && found.again()));
    shown.replaceChildren(
      el("p", { class: "quiet" }, "The registry named here is asked when you open this page, and is sent the words you search for. A credential chosen for it goes along where it may. What you get is kept, and runs once you choose it."),
      el("div", { class: "acts filter-bar", role: "group", "aria-label": "Search what you can get" }, where, text, button("Search", () => found.again())),
      found.element,
    );
  };
  void read();
  return part("Entries you can get", shown);
}

/** What the registry that is chosen has. Each further page is of the one the first came from, by the same words. */
function list(page: Page, chosen: () => { registry: string; text: string }, then: () => unknown): Listing {
  let asked = chosen();
  return page.list(
    async (next) => {
      const mine = next === undefined ? (asked = chosen()) : asked;
      const { registry, text } = mine;
      const { published } = await page.ground.kernel.call("registry.search", { registry, ...(text === "" ? {} : { text }), ...(next === undefined ? {} : { from: Number(next) }) });
      return { items: published.entries.map((one) => ({ ...one, registry })), next: published.next?.toString() };
    },
    ({ entry, description, deprecated, registry }: Published & { registry: string }) =>
      row(
        el("span", { class: "mono" }, entry),
        metadata(
          deprecated !== undefined && pill("Deprecated", "warn"),
          deprecated !== undefined && deprecated !== "" && el("span", {}, deprecated),
          description !== "" && el("span", { class: "metadata-detail" }, description),
        ),
        page.act("entry.pull", { entry, registry }, () => {
          page.feedback(`You have ${entry} now. Choose it under Details to use it.`);
          then();
        }, "Get"),
      ),
    () => (asked.text !== "" ? `Nothing at ${asked.registry} matches.` : `${asked.registry} has no entries yet.`),
  );
}
