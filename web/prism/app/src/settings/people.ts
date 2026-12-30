// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Who may use this CYFR: whoever has come in, let in or removed, and the
// invitations that nobody has used. A new person comes in by an invitation,
// and one who was removed is let back in where they stand in the list.

import { el } from "../dom.ts";
import { words } from "../catalog.ts";
import type { Member } from "../gen/door.ts";
import { type Ground, type Page, bytes, part, pill, row, when } from "../parts.ts";
import { called } from "../../../shared/src/names.ts";

/** How someone stands who is not simply here: what became of what they kept says no more than that. */
function stands({ admitted, state }: Member): HTMLElement[] {
  if (admitted) return state === "erased" ? [pill("Not signed in yet")] : [];
  const left = { live: undefined, archived: undefined, purging: "Being erased", erased: "Erased" }[state];
  return [pill("Removed", "warn"), ...(left ? [pill(left)] : [])];
}

/** What comes of removing somebody, and of letting them back in: said before it is done. */
const REMOVES_YOU = "You are signed out everywhere. What you share and schedule stops. You leave every shared thread, and your one-to-one threads close. What you kept stays sealed until an administrator lets you back in.";
const COMES_BACK = "They find what they kept. What others shared with them by name works again. Shared threads, shares and administration do not come back by themselves.";
const BEGINS_ANEW = "What they kept was erased, and they begin anew. What others shared with them by name works again.";
const KEEPS_OUT = "They cannot come in, by an invitation either.";

export function people(ground: Ground, page: Page): void {
  const { kernel, people: who } = ground;
  /** Whoever comes or goes changes more than the row they stand in: all of the page is read again, and what everyone is called. */
  const again = async () => {
    says.clear();
    await Promise.all([list.again(), others.again(), invitations.again(), who.refresh()]);
  };
  /** Whoever administers this CYFR no more reads none of it: they are shown how they stand. */
  const steps = async (person: string) => {
    if (person !== who.me?.person) return again();
    await page.does(() => who.know());
    ground.go({ page: "settings", section: "home" });
  };
  let last: HTMLElement | undefined;
  /** What each row says something by, of the account it is for. */
  const says = new Map<string, (sentence: string) => void>();
  /** A row, with room to say what would come of what is asked in it, and what came of that. It stays until another row says something: what stands beneath is not to move as its person turns there. */
  const asked = (account: string, make: (asks: (sentence: string | undefined) => () => void) => HTMLElement): HTMLElement => {
    const said = el("p", { class: "quiet row-says", role: "status" });
    said.hidden = true;
    const say = (sentence: string) => {
      if (last) last.hidden = true;
      last = said;
      said.textContent = sentence;
      said.hidden = false;
    };
    says.set(account, say);
    const made = make((sentence = "") => () => say(sentence));
    made.append(said);
    return made;
  };
  /** Reads the page again, and says what came of it in the row it was done in: said above the list, it would push another row's button under the pointer. */
  const done = (account: string, sentence: string) => async () => {
    await again();
    says.get(account)?.(sentence);
  };
  const list = page.list(
    async (after) => {
      const answer = await kernel.call("door.list", { show: "people", ...(after ? { after } : {}) });
      if (!("people" in answer)) return { items: [] };
      const { people, more } = answer.people;
      for (const { person, name } of people) who.knew(person, name);
      return { items: people, next: more ? people.at(-1)?.account : undefined };
    },
    (member) => {
      const { person, account, admitted, administrator, state, bytes: kept, erasable_at } = member;
      const isErasable = erasable_at !== undefined && erasable_at <= Date.now();
      const name = who.name(person);
      return asked(account, (asks) => row(
        who.shows(person),
        el("span", { class: "setting-meta" }, administrator && pill("Administrator"), ...stands(member), state !== "erased" && `${bytes(kept)} kept${erasable_at === undefined || isErasable ? "" : ` · Can be erased from ${when(erasable_at)}`}`),
        admitted && (administrator ? page.act("door.demote", { account }, () => steps(person)) : page.act("door.promote", { account }, again)),
        admitted && page.act("door.deny", { account }, done(account, `${name} was removed. What they kept stays sealed until you let them back in.`), undefined, asks(person === who.me?.person ? REMOVES_YOU : words("door.deny").sentence)),
        !admitted && state !== "purging" && page.act("door.allow", { account }, done(account, `${name} can sign in again.`), "Let back in", asks(state === "erased" ? BEGINS_ANEW : COMES_BACK)),
        isErasable && page.act("athanor.erase", { account }, again, undefined, asks(words("athanor.erase").sentence)),
      ));
    },
    "No people here yet.",
  );
  // A rule for somebody who came in is how they stand in the list. What is left are accounts nobody has come in by.
  const others = page.list(
    async (after) => {
      for (let from = after; ; ) {
        const answer = await kernel.call("door.list", { show: "rules", ...(from ? { after: from } : {}) }).catch((error: unknown) => {
          outside.hidden = false;
          throw error;
        });
        if (!("rules" in answer)) return { items: [] };
        const { rules, more } = answer.rules;
        const items = rules.filter(({ person }) => person === undefined);
        from = more ? rules.at(-1)?.account : undefined;
        if (items.length === 0 && from !== undefined) continue;
        outside.hidden = after === undefined && items.length === 0;
        return { items, next: from };
      }
    },
    ({ account, rule }) =>
      asked(account, (asks) => row(
        called(account, new Map()),
        pill(rule === "allow" ? "May come in" : "Kept out", rule === "allow" ? undefined : "warn"),
        rule === "allow" ? page.act("door.deny", { account }, again, "Keep out", asks(KEEPS_OUT)) : page.act("door.allow", { account }, again, "Let in", asks(words("door.allow").sentence)),
      )),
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
    ({ invitation, label, expires_at }, again) => row(label, `until ${when(expires_at)}`, page.act("invitation.revoke", { invitation }, again)),
    "No invitations are waiting to be used.",
  );
  page.add(
    part("Everyone", list.element),
    part("Invitations", el("p", { class: "quiet" }, "Open Security in the CYFR bar to invite someone."), invitations.element),
    outside,
  );
}
