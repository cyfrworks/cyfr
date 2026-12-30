// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a person shares and with whom, and what others share with them.

import { button, el } from "../dom.ts";
import type { Audience } from "../gen/share.ts";
import { type Ground, type Page, asks, empty, part, pill, row } from "../parts.ts";

const usesToday = (count: number) => `${count.toLocaleString()} ${count === 1 ? "use" : "uses"} today`;

export function shares(ground: Ground, page: Page): void {
  const { kernel, people } = ground;
  const whom = (audience: Audience) => ("person" in audience ? people.shows(audience.person) : "thread" in audience ? `whoever sits in ${audience.thread}` : "everyone here");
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
        subject,
        el("span", { class: "setting-meta" }, pill(state === "live" ? "Live" : "Revoked"), whom(audience), ` · ${usesToday(used_today)}`),
        button("Who used it", () => look(share)),
        state === "live" && page.act("share.revoke", { share }, again),
      ),
    "You haven’t shared anything yet.",
  );
  page.actions(asks(ground, page, "Share a credential", "share_form", list)).add(part("Your shares", list.element), uses, part("Shared with you", offered));
}
