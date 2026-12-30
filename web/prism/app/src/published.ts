// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What there is to get: the entries a registry says it has, a page at a time,
// and the words to look for one by. What it says is an outsider's, and is
// shown as text.

import { button, el } from "./dom.ts";
import type { Published } from "./gen/registry.ts";
import { type Page, metadata, part, pill, row } from "./parts.ts";

/** The registry the person uses first, as a part of `page`. `then` follows once an entry was got. */
export function published(page: Page, then: () => unknown): HTMLElement {
  const { kernel } = page.ground;
  const text = el("input", { type: "search", placeholder: "Search what you can get…", "aria-label": "Search what you can get" });
  const from = el("p", { class: "quiet" });
  let looked: string | undefined;
  let host = "";
  const found = page.list(
    async (next) => {
      if (next === undefined) looked = text.value.trim() || undefined;
      const { published } = await kernel.call("registry.search", { ...(looked ? { text: looked } : {}), ...(next === undefined ? {} : { from: Number(next) }) });
      host = new URL(published.registry).host;
      from.textContent = `From ${host}. What you get is kept, and runs once you choose it.`;
      return { items: published.entries.map((one) => ({ ...one, registry: published.registry })), next: published.next?.toString() };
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
    () => (looked ? "Nothing there matches." : `Nothing is published at ${host} yet. Copy an entry you have and change it, or ask your Aqua to build one.`),
  );
  const search = button("Search", () => found.again());
  text.addEventListener("keydown", (event) => void (event.key === "Enter" && found.again()));
  return part("Entries you can get", from, el("div", { class: "acts filter-bar", role: "group", "aria-label": "Search what you can get" }, text, search), found.element);
}
