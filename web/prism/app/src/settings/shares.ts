// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a person shares and with whom, and what others share with them.

import { button, el } from "../dom.ts";
import type { Audience } from "../gen/share.ts";
import type { Choice } from "../../../shared/src/names.ts";
import { type Ground, type Page, asks, empty, part, pill, row } from "../parts.ts";
import { sharedChoices } from "../threads.ts";

const usesToday = (count: number) => `${count.toLocaleString()} ${count === 1 ? "use" : "uses"} today`;

const whoeverSitsIn = (called: string | undefined) => `whoever sits in ${called === undefined ? "a thread you are not in" : `the thread “${called}”`}`;

export function shares(ground: Ground, page: Page): void {
  const { kernel, people } = ground;
  /** What this person's credentials are called, and the threads they sit in, as they were when the list was read. */
  const names = new Map<string, string>();
  let threads: () => Choice[] = () => [];
  const read = async () => {
    // A share is listed and can be ended whether or not what it names could be read.
    threads = await sharedChoices(ground, true).catch(() => threads);
    for (let after: string | undefined, more = true; more; ) {
      const answer = await kernel.call("vault.list", after ? { after } : {}).catch(() => undefined);
      if (!answer || !("entries" in answer)) return;
      const { entries, more: next } = answer.entries;
      for (const { entry, name } of entries) names.set(entry, name);
      after = entries.at(-1)?.entry;
      more = next && after !== undefined;
    }
  };
  /** Those who sit in `thread`, by what it is called now. */
  const sitters = (thread: string) => {
    const shown = el("span", {});
    people.says(shown, () => void (shown.textContent = whoeverSitsIn(threads().find(([of]) => of === thread)?.[1])));
    return shown;
  };
  const whom = (audience: Audience) => ("person" in audience ? people.shows(audience.person) : "thread" in audience ? sitters(audience.thread) : "everyone here");
  const uses = el("div", { class: "setting-detail" });
  const look = async (share: string) => {
    const answer = await page.does(() => kernel.call("share.list", { share }));
    if (!answer || !("uses" in answer)) return;
    const rows = answer.uses.uses.map(({ person, count }) => row(people.shows(person), usesToday(count)));
    uses.replaceChildren(part("Used today by", rows.length > 0 ? el("div", { class: "rows" }, ...rows) : empty("No one has used this share today.")));
  };
  const offered = el("div", { class: "rows" });
  const noOffers = empty("Nothing has been shared with you yet.");
  const list = page.list(
    async (after) => {
      if (after === undefined) await read();
      const answer = await kernel.call("share.list", after ? { after } : {});
      if (!("shares" in answer)) return { items: [] };
      const { yours, offered: others, more } = answer.shares;
      if (after === undefined) offered.replaceChildren(noOffers);
      if (others.length > 0) noOffers.remove();
      offered.append(...others.map(({ subject, owner }) => row(subject, people.shows(owner, (called) => `of ${called}`))));
      const last = [yours.at(-1)?.share, others.at(-1)?.share].filter((share) => share !== undefined).sort().at(-1);
      return { items: yours, next: more ? last : undefined };
    },
    ({ share, subject, audience, state, used_today }, again) =>
      row(
        names.get(subject) ?? "A credential that could not be read",
        el("span", { class: "setting-meta" }, pill(state === "live" ? "Live" : "Revoked"), whom(audience), ` · ${usesToday(used_today)}`),
        button("Who used it", () => look(share)),
        state === "live" && page.act("share.revoke", { share }, again),
      ),
    "You haven’t shared anything yet.",
  );
  page.actions(asks(ground, page, "Share a credential", "share_form", list)).add(part("Your shares", list.element), uses, part("Shared with you", offered));
}
