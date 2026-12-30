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
import { words } from "../catalog.ts";
import type { Member, Rule } from "../gen/door.ts";
import { type Ground, type Page, bytes, part, pill, row, when } from "../parts.ts";
import { called } from "../../../shared/src/names.ts";

/** What those of one list are called, each told from everyone else there: a name in it may change as more of the list is read. */
class Called {
  readonly #names = new Map<string, string | undefined>();
  readonly #shown = new Map<string, HTMLElement>();
  readonly #mine: string | undefined;

  constructor(mine?: string) {
    this.#mine = mine;
  }

  add(some: readonly (readonly [id: string, name?: string | undefined])[]): this {
    for (const [id, name] of some) this.#names.set(id, name);
    for (const [id, on] of this.#shown) on.textContent = this.name(id);
    return this;
  }

  name(id: string): string {
    return id === this.#mine ? "You" : called(id, this.#names, this.#mine);
  }

  shows(id: string): HTMLElement {
    const on = el("span", {}, this.name(id));
    this.#shown.set(id, on);
    return on;
  }
}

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
    says.clear();
    await page.does(() => who.know());
    if (isTheirs()) await Promise.all([list.again(), others.again(), invitations.again(), who.refresh(true)]);
  };
  /** The row that says something. */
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
  const done = (account: string, came: () => string) => async () => {
    const sentence = came();
    await again();
    says.get(account)?.(sentence);
  };
  /** Those whose rows are on the page. */
  let here = new Called();
  const list = page.list(
    async (after) => {
      const answer = await kernel.call("door.list", { show: "people", ...(after ? { after } : {}) });
      if (!("people" in answer)) return { items: [] };
      const { people, more } = answer.people;
      const names = (after === undefined ? new Called(who.me?.person) : here).add(people.map(({ person, name }) => [person, name]));
      return { items: people.map((member): [Member, Called] => [member, names]), next: more ? people.at(-1)?.account : undefined };
    },
    ([member, names]) => {
      here = names;
      const { person, account, admitted, administrator, state, bytes: kept, erasable_at } = member;
      const isErasable = erasable_at !== undefined && erasable_at <= Date.now();
      return asked(account, (asks) => row(
        names.shows(person),
        el("span", { class: "setting-meta" }, administrator && pill("Administrator"), ...stands(member), state !== "erased" && `${bytes(kept)} kept${erasable_at === undefined || isErasable ? "" : ` · Can be erased from ${when(erasable_at)}`}`),
        admitted && page.act(administrator ? "door.demote" : "door.promote", { account }, again),
        admitted && page.act("door.deny", { account }, done(account, () => `${names.name(person)} was removed. What they kept stays sealed until you let them back in.`), undefined, asks(person === who.me?.person ? REMOVES_YOU : words("door.deny").sentence)),
        !admitted && state !== "purging" && page.act("door.allow", { account }, done(account, () => `${names.name(person)} can sign in again.`), "Let back in", asks(state === "erased" ? BEGINS_ANEW : COMES_BACK)),
        isErasable && page.act("athanor.erase", { account }, again, undefined, asks(words("athanor.erase").sentence)),
      ));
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
        const names = (after === undefined ? new Called() : strangers).add(items.map(({ account }) => [account]));
        return { items: items.map((rule): [Rule, Called] => [rule, names]), next: from };
      }
    },
    ([{ account, rule }, names]) => {
      strangers = names;
      return asked(account, (asks) => row(
        names.shows(account),
        pill(rule === "allow" ? "May come in" : "Kept out", rule === "allow" ? undefined : "warn"),
        rule === "allow" ? page.act("door.deny", { account }, again, "Keep out", asks(KEEPS_OUT)) : page.act("door.allow", { account }, again, "Let in", asks(words("door.allow").sentence)),
      ));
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
