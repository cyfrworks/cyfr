// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Who may use this CYFR: whoever has come in, let in or removed, and the
// invitations that nobody has used. A new person comes in by an invitation,
// and one who was removed is let back in where they stand in the list.
//
// The page is always of one reading, made after the last change. What it
// reads is an administrator's alone, the names of whoever was removed among
// it: it is kept in the page, and goes with it.

import { el, sure } from "../dom.ts";
import { words } from "../catalog.ts";
import type { Member, Rule } from "../gen/door.ts";
import { type Ground, type Page, bytes, part, pill, row, security, when } from "../parts.ts";
import type { Me } from "../people.ts";
import { type Drawn, type Viewer, viewed } from "./viewer.ts";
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

/** What would come of removing somebody, and of letting them back in, by what the home has of them. */
const REMOVES_YOU = "You are signed out everywhere. What you share and schedule stops, and what others shared with you by name ends for good. You leave every shared thread, and your one-to-one threads close. What you kept stays sealed until an administrator lets you back in.";
const REMOVES_NOTHING = "They cannot sign in any more. Nothing of theirs is kept here.";
/** Such a thread is kept by itself, whatever became of what either of the two kept. */
const PAIRS = "A one-to-one thread can be started anew by either of the two once both are here, with what was said in it if that is still kept.";
const COMES_BACK = `They find what they kept, and what is shared with everyone here. What others shared with them by name does not come back, nor does what they shared, and what they scheduled stays paused until they turn it on. Shared threads and administration do not come back by themselves. ${PAIRS}`;
const BEGINS_ANEW = `What they kept was erased, and they begin anew. What others shared with them by name does not come back. ${PAIRS}`;
const KEEPS_OUT = "They cannot come in, by an invitation either.";
/** What came of either, by how the home says they stand after it. */
const REMOVED = { live: "", archived: "What they kept stays sealed until you let them back in.", purging: "What they kept is being erased.", erased: "Nothing of theirs is kept here." };
const LET_IN = { live: "They find what they kept.", archived: "", purging: "", erased: "What they kept was erased, and they begin anew." };
const NOT_LET_IN = { live: "They were not let in yet.", archived: "They were not let in yet.", purging: "They were not let in: what they kept is being erased. They can be once that is done.", erased: "They were not let in yet: what they kept was erased." };
/** What is said of somebody by the `name` they have on the page, by how they stand `now`. That is not known where what was read of the list has them no more. */
type Tells = (name: string, now: Member | undefined) => string;
const wasRemoved: Tells = (name, now) => `${name} was removed. ${now && !now.admitted ? REMOVED[now.state] : ""}`.trim();
const wasLetIn: Tells = (name, now) => `${name} was let back in. ${now?.admitted ? LET_IN[now.state] : ""}`.trim();
/** Said where they stood otherwise than their administrator was told as they were asked. */
const wasNotLetIn: Tells = (name, now) => {
  if (!now) return `Nothing was changed. Look for ${name} in the list again.`;
  return now.admitted ? `They were let back in already. ${LET_IN[now.state]}`.trim() : NOT_LET_IN[now.state];
};

export function people(ground: Ground, page: Page, viewer: Viewer): void {
  const view = viewed(page, viewer, (me) => {
    if (me.administrator) return everyone(ground, page, me, () => view.again());
    // Whoever administers this CYFR no more is shown how they stand.
    if (page.element.isConnected !== false) ground.go({ page: "settings", section: "home" });
    return undefined;
  });
  page.add(view.element);
}

/** All of it, for `me`, who administers this CYFR. Whatever was changed, by whichever row, `again` reads all of it once more, who reads it first. */
function everyone(ground: Ground, page: Page, me: Me, again: () => Promise<void>): Drawn {
  const { kernel, people: who } = ground;
  /** The row of each account on the page, and how whoever it is stands. */
  const rows = new Map<string, { row: HTMLElement; member: Member }>();
  /** Reads the page again, and says what came of it in the row it was done in: said above the list, it would push another row's button under the pointer. Where that row is there no more it is said under the list. It says a name that is an administrator's to read, and goes with the list. */
  const tells = async (account: string, says: Tells) => {
    const name = here.name(account);
    await again();
    const held = rows.get(account);
    const sentence = says(name, held?.member);
    if (held) held.row.append(el("p", { class: "quiet row-says", role: "status" }, sentence));
    else beneath.textContent = sentence;
  };
  const beneath = el("p", { class: "feedback", role: "status" });
  /** One piece of the list, after the account of the one before. */
  const piece = async (after?: string) => {
    const answer = await kernel.call("door.list", { show: "people", ...(after ? { after } : {}) });
    return "people" in answer ? answer.people : { people: [], more: false };
  };
  /** Lets whoever is of `account` in, whom the page has at the revision `seen`, or at 0 where nobody has come in by it. What is said to `comes` of it is of them as they were then, and somebody else may have let them in, removed them or had what they kept erased before this is pressed again: then the home does nothing, and what they are now is read and asked about anew. */
  const lets = (label: string, account: string, seen: number, comes: string | undefined, then: () => unknown) => {
    const made = sure(label, async () => {
      made.disabled = true;
      const answer = await page.does(() => kernel.call("door.allow", { account, seen }));
      made.disabled = false;
      if (answer) await ("changed" in answer ? tells(account, wasNotLetIn) : then());
    }, { comes });
    return made;
  };
  /** Those whose rows are on the page. */
  let here = new Called();
  /** How many pieces of the list there are on the page: as many are read again, so that whoever was changed stands where they stood. */
  let pieces = 0;
  const list = page.list(
    async (after) => {
      const names = after === undefined ? new Called() : here;
      const items: { member: Member; names: Called }[] = [];
      let next = after;
      for (let left = after === undefined ? Math.max(pieces, 1) : 1; left > 0; left--) {
        const { people, more } = await piece(next);
        names.add(people, people.find(({ person }) => person === me.person)?.account);
        items.push(...people.map((member) => ({ member, names })));
        next = more ? people.at(-1)?.account : undefined;
        if (next === undefined) break;
      }
      pieces = after === undefined ? Math.max(pieces, 1) : pieces + 1;
      return { items, next };
    },
    ({ member, names }) => {
      here = names;
      const { person, account, revision, admitted, administrator, state, bytes: kept, erasable, erasable_at } = member;
      const made = row(
        names.shows(account),
        el("div", { class: "setting-meta" }, administrator && pill("Administrator"), ...stands(member), state !== "erased" && `${bytes(kept)} kept${erasable_at === undefined ? "" : ` · Can be erased from ${when(erasable_at)}`}`),
        admitted && page.act(administrator ? "door.demote" : "door.promote", { account }, again),
        admitted && page.act("door.deny", { account }, () => tells(account, wasRemoved), undefined, person === me.person ? REMOVES_YOU : state === "erased" ? REMOVES_NOTHING : undefined),
        !admitted && state !== "purging" && lets("Let back in", account, revision, state === "erased" ? BEGINS_ANEW : COMES_BACK, () => tells(account, wasLetIn)),
        erasable && page.act("athanor.erase", { account }, again),
      );
      rows.set(account, { row: made, member });
      return made;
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
        rule === "allow" ? page.act("door.deny", { account }, again, "Keep out", KEEPS_OUT) : lets("Let in", account, 0, words("door.allow").sentence, again),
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
    ({ invitation, expires_at }, _, called) => row(called, `until ${when(expires_at)}`, page.act("invitation.revoke", { invitation }, again)),
    "No invitations are waiting to be used.",
    ({ invitation, label }) => [invitation, label],
  );
  return {
    parts: [
      part("Everyone", list.element, beneath),
      part("Invitations", el("p", { class: "quiet" }, `Open ${security(ground)} to invite someone. Where this CYFR is reached by its private link, you open the door there for a new computer of someone who is here.`), invitations.element),
      outside,
    ],
    again() {
      rows.clear();
      beneath.textContent = "";
      return Promise.all([list.again(), others.again(), invitations.again(), who.refresh(true)]);
    },
  };
}
