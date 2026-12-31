// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What there is to get: the entries one registry says it has, a page at a
// time, and the words to look for one by. Which registry is asked is on the
// screen before anything is, and it is that one that is asked. What it says
// is an outsider's, and is shown as text.

import { button, el } from "./dom.ts";
import type { EntryPullAnswer } from "./gen/entry.ts";
import type { Published } from "./gen/registry.ts";
import { type Page, empty, metadata, part, pill, row } from "./parts.ts";

/** What an entry is called without a version, as its page is. */
export const unversioned = (entry: string) => entry.split(":").slice(0, 2).join(":");

/** Says at the top of `page` what was got, in sight, with the way to its page. A look at the registry's answer says the version, also where none was asked for. */
export function got(page: Page, done: EntryPullAnswer): void {
  if (!("pulled" in done)) return;
  const { entry } = done.pulled;
  const [name, version] = [unversioned(entry), entry.split(":")[2]];
  page.arrived(`You have ${name}${version === undefined ? "" : ` ${version}`} now. To use it, choose that version on its page.`, button(`Open ${name}`, () => page.ground.go({ page: "entries", entry: name }), { class: "link" }));
}

/** What the registries of this person and of this CYFR have, as a part of `page`. `then` follows once an entry was got. */
export function published(page: Page, then: () => unknown): HTMLElement {
  const { kernel } = page.ground;
  const shown = el("div", {}, el("p", { class: "loading", role: "status" }, "Reading registries…"));
  /** `says` why they could not be read: in sight where its person asked for it. */
  const read = async (says = (sentence: string) => page.notes(sentence)): Promise<void> => {
    const answer = await page.does(() => kernel.call("registry.inspect", {}), "Your registries could not be read.", says);
    if (!answer) return shown.replaceChildren(button("Try again", () => read((sentence) => page.say(sentence))));
    const { registries, defaults } = answer.registries;
    const known = [...new Set([...registries.map(({ address }) => address), ...defaults.registries])];
    if (known.length === 0) return shown.replaceChildren(empty("No registry is chosen. Add one in Settings, under Registries, to see what it has."));
    const where = el("select", { "aria-label": "Registry to look in" }, ...known.map((address) => el("option", { value: address }, address)));
    where.value = known[0] ?? "";
    const text = el("input", { type: "search", placeholder: "Search what it has…", "aria-label": "Search what it has" });
    const found = el("div");
    const look = (words: string) => found.replaceChildren(list(page, where.value, words, then));
    const search = () => look(text.value.trim());
    // One that is chosen is looked through from its start: words that were typed go nowhere until they are searched for.
    where.addEventListener("change", () => look(""));
    text.addEventListener("keydown", (event) => {
      // An Enter that ends a word of an input method searches for nothing yet.
      if (event.key === "Enter" && !event.isComposing && event.keyCode !== 229) search();
    });
    look("");
    shown.replaceChildren(
      el("p", { class: "quiet" }, "The registry named here is asked when this page is read and when you choose it, and is sent the words you search for. A credential chosen for it goes along where it may. What you get is kept, and runs once you choose it."),
      el("div", { class: "acts filter-bar", role: "group", "aria-label": "Search what you can get" }, where, text, button("Search", search)),
      found,
    );
  };
  void read();
  return part("Entries you can get", shown);
}

/** What `registry` has by the words of `text`. Another search is another list, so that a row, a further page and a second try are all of the one they are shown under. */
function list(page: Page, registry: string, text: string, then: () => unknown): HTMLElement {
  return page.list(
    async (next) => {
      const { published } = await page.ground.kernel.call("registry.search", { registry, ...(text === "" ? {} : { text }), ...(next === undefined ? {} : { from: Number(next) }) });
      return { items: published.entries, next: published.next?.toString() };
    },
    ({ entry, description, deprecated }: Published) =>
      row(
        el("span", { class: "mono" }, entry),
        metadata(
          deprecated !== undefined && pill("Deprecated", "warn"),
          deprecated !== undefined && deprecated !== "" && el("span", {}, deprecated),
          description !== "" && el("span", { class: "metadata-detail" }, description),
        ),
        page.act("entry.pull", { entry, registry }, (done) => {
          got(page, done);
          then();
        }, "Get"),
      ),
    text !== "" ? `Nothing at ${registry} matches.` : `${registry} has no entries yet.`,
  ).element;
}
