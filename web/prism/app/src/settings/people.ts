// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Who may use this CYFR: whoever has come in, let in or removed, and the
// invitations that nobody has used. A new person comes in by an invitation,
// and one who was removed is let back in where they stand in the list.
//
// The page is always of one reading, made after the last change. What it
// reads is an administrator's alone, the names of whoever was removed among
// it: it is kept in the page, and goes with it.

import { el } from "../dom.ts";
import type { Member, Rule } from "../gen/door.ts";
import { type Ground, type Page, bytes, part, pill, row, when } from "../parts.ts";
import { called } from "../../../shared/src/names.ts";

/** What those of one list are called, by their accounts, each told from everyone else there: a name in it may change as more of the list is read. Where a name is not enough the end of the account says who it is, which the card for a change to them says whole. */
class Called {
  readonly #names = new Map<string, string | undefined>();
  readonly #shown = new Map<string, HTMLElement>();
  #mine: string | undefined;

  /** Reads `some` in, and whose account this page's person has, where it is among them. */
  add(some: readonly { account: string; name?: string | undefined }[], mine?: string): this {
    for (const { account, name } of some) this.#names.set(account, name);
    this.#mine ??= mine;
    for (const [account, on] of this.#shown) on.textContent = this.name(account);
    return this;
  }

  name(account: string): string {
    return account === this.#mine ? "You" : called(account, this.#names, this.#mine);
  }

  shows(account: string): HTMLElement {
    const on = el("span", {}, this.name(account));
    this.#shown.set(account, on);
    return on;
  }
}

/** How someone stands who is not simply here: what became of what they kept says no more than that. */
function stands({ admitted, state }: Member): HTMLElement[] {
  if (admitted) return state === "erased" ? [pill("Not signed in yet")] : [];
  const left = { live: undefined, archived: undefined, purging: "Being erased", erased: "Erased" }[state];
  return [pill("Removed", "warn"), ...(left ? [pill(left)] : [])];
}

export function people(ground: Ground, page: Page, known: Promise<void>): void {
  const { people: who } = ground;
  /** Whether its person administers this CYFR still, as the home last said. Whoever does no more is shown how they stand, and nothing of what this page read. */
  const isTheirs = () => {
    if (who.me?.administrator) return true;
    if (page.element.isConnected !== false) ground.go({ page: "settings", section: "home" });
    return false;
  };
  void page.does(() => known).then(() => isTheirs() && everyone(ground, page, isTheirs));
}

function everyone({ kernel, people: who }: Ground, page: Page, isTheirs: () => boolean): void {
  /** Whatever was changed, by whichever row: all of the page is read again, who reads it first, and what everyone is called. */
  const again = async () => {
    await page.does(() => who.know());
    if (isTheirs()) await Promise.all([list.again(), others.again(), invitations.again(), who.refresh(true)]);
  };
  /** Those whose rows are on the page. */
  let here = new Called();
  const list = page.list(
    async (after) => {
      const answer = await kernel.call("door.list", { show: "people", ...(after ? { after } : {}) });
      if (!("people" in answer)) return { items: [] };
      const { people, more } = answer.people;
      const names = (after === undefined ? new Called() : here).add(people, people.find(({ person }) => person === who.me?.person)?.account);
      return { items: people.map((member): [Member, Called] => [member, names]), next: more ? people.at(-1)?.account : undefined };
    },
    ([member, names]) => {
      here = names;
      const { account, admitted, administrator, state, bytes: kept } = member;
      return row(
        names.shows(account),
        el("span", { class: "setting-meta" }, administrator && pill("Administrator"), ...stands(member), state !== "erased" && `${bytes(kept)} kept`),
        admitted && page.act(administrator ? "door.demote" : "door.promote", { account }, again),
        admitted && page.act("door.deny", { account }, again),
        !admitted && state !== "purging" && page.act("door.allow", { account }, again, "Let back in", true),
        state === "archived" && page.act("athanor.erase", { account }, again),
      );
    },
    "No people here yet.",
  );
  let strangers = new Called();
  let reading = 0;
  // A rule for somebody who came in is how they stand in the list. What is left are accounts nobody has come in by.
  const others = page.list(
    async (after) => {
      const mine = ++reading;
      const shows = (is: boolean) => void (mine === reading && (outside.hidden = !is));
      for (let from = after; ; ) {
        const answer = await kernel.call("door.list", { show: "rules", ...(from ? { after: from } : {}) }).catch((error: unknown) => {
          shows(true);
          throw error;
        });
        if (!("rules" in answer)) return { items: [] };
        const { rules, more } = answer.rules;
        const items = rules.filter(({ person }) => person === undefined);
        from = more ? rules.at(-1)?.account : undefined;
        if (items.length === 0 && from !== undefined) continue;
        shows(after !== undefined || items.length > 0);
        const names = (after === undefined ? new Called() : strangers).add(items);
        return { items: items.map((rule): [Rule, Called] => [rule, names]), next: from };
      }
    },
    ([{ account, rule }, names]) => {
      strangers = names;
      return row(
        names.shows(account),
        pill(rule === "allow" ? "May come in" : "Kept out", rule === "allow" ? undefined : "warn"),
        rule === "allow" ? page.act("door.deny", { account }, again, "Keep out") : page.act("door.allow", { account }, again, "Let in", true),
      );
    },
    "No other accounts.",
  );
  const outside = part("Not here yet", others.element);
  outside.hidden = true;
  const invitations = page.list(
    async (after) => {
      const answer = await kernel.call("door.list", { show: "invitations", ...(after ? { after } : {}) });
      if (!("invitations" in answer)) return { items: [] };
      return { items: answer.invitations.invitations, next: answer.invitations.more ? answer.invitations.invitations.at(-1)?.invitation : undefined };
    },
    ({ invitation, label, expires_at }) => row(label, `until ${when(expires_at)}`, page.act("invitation.revoke", { invitation }, again)),
    "No invitations are waiting to be used.",
  );
  page.add(
    part("Everyone", list.element),
    part("Invitations", el("p", { class: "quiet" }, "Open Security in the CYFR bar to invite someone."), invitations.element),
    outside,
  );
}
