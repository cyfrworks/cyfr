// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Who may use this CYFR: whoever has come in, let in or removed, and the
// invitations that nobody has used. A new person comes in by an invitation,
// and one who was removed is let back in where they stand in the list.
//
// The page is always of one reading, made after the last change. What it
// reads is an administrator's alone, the names of whoever was removed among
// it: it is kept in the page, and goes with it.

import { button, el, sure } from "../dom.ts";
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

/** What is left of somebody whose athanor was erased, or who never had one. */
const NOTHING_KEPT = "Nothing of theirs is kept here but what they said in shared threads.";
/** What would come of removing somebody, and of letting them back in, by what the home has of them. */
const REMOVES_YOU = "You are signed out everywhere. Your shares and schedules stop, and what others shared with you by name ends for good. You leave every shared thread, and your one-to-one threads close. Your threads, files, memory and credentials stay locked until an administrator allows you again.";
const REMOVES_NOTHING = `They can no longer sign in. ${NOTHING_KEPT}`;
/** Such a thread is kept by itself, whatever became of what either of the two kept. */
const PAIRS = "Either of the two can start a one-to-one thread again once both are here, with what was said in it if that is still kept.";
const COMES_BACK = `They get back their threads, files, memory and credentials, and what is shared with everyone here. What others shared with them by name doesn’t come back, nor does what they shared, and their schedules stay paused until they turn them on. Shared threads and being an administrator don’t come back by themselves. ${PAIRS}`;
const BEGINS_ANEW = `What they had here was erased, and they start again. What others shared with them by name doesn’t come back. ${PAIRS}`;
const KEEPS_OUT = "They can’t come in, even with an invitation.";
/** What came of either, by how the home says they stand after it. */
const REMOVED = { live: "", archived: "What they had here stays locked until you allow them again.", purging: "What they had here is being erased.", erased: NOTHING_KEPT };
const LET_IN = { live: "They get back what they had here.", archived: "", purging: "", erased: "What they had here was erased, and they start again." };
const NOT_LET_IN = { live: "They aren’t allowed again yet.", archived: "They aren’t allowed again yet.", purging: "They aren’t allowed again yet: what they had here is being erased. Try once that is done.", erased: "They aren’t allowed again yet: what they had here was erased." };
/** What is said of somebody by the `name` they have on the page, by how they stand `now`. That is not known where what was read of the list has them no more. */
type Tells = (name: string, now: Member | undefined) => string;
const wasRemoved: Tells = (name, now) => `${name} was removed. ${now && !now.admitted ? REMOVED[now.state] : ""}`.trim();
const wasLetIn: Tells = (name, now) => `${name} is allowed again. ${now?.admitted ? LET_IN[now.state] : ""}`.trim();
/** Said where they stood otherwise than their administrator was told as they were asked. */
const wasNotLetIn: Tells = (name, now) => {
  if (!now) return `Nothing was changed. Look for ${name} in the list again.`;
  return now.admitted ? `They are allowed again already. ${LET_IN[now.state]}`.trim() : NOT_LET_IN[now.state];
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
  const rows = new Map<string, { row: HTMLElement; member: Member; ends: HTMLElement[]; keeps: HTMLElement }>();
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
  /** How many administrators the pieces that were read have, and whether those are all of the list. */
  let [administrators, isWhole] = [0, false];
  /** Beside the one administrator of a list that was read whole nothing is offered that the home refuses: it keeps at least one. */
  const keepsOne = () => {
    for (const { member, ends, keeps } of rows.values()) {
      const isOnly = isWhole && administrators === 1 && member.admitted && member.administrator;
      for (const end of ends) end.hidden = isOnly;
      keeps.hidden = !isOnly;
    }
  };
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
      administrators = (after === undefined ? 0 : administrators) + items.filter(({ member }) => member.admitted && member.administrator).length;
      isWhole = next === undefined;
      return { items, next };
    },
    ({ member, names }) => {
      here = names;
      const { person, account, revision, admitted, administrator, state, bytes: kept, erasable, erasable_at } = member;
      const ends = admitted ? [page.act(administrator ? "door.demote" : "door.promote", { account }, again), page.act("door.deny", { account }, () => tells(account, wasRemoved), undefined, person === me.person ? REMOVES_YOU : state === "erased" ? REMOVES_NOTHING : undefined)] : [];
      // In a `div`: a screen reader on Linux is told nothing of a `span` in a row (`test/untold.mjs`).
      const keeps = el("div", { class: "quiet", hidden: "" }, "A CYFR keeps at least one administrator.");
      const made = row(
        names.shows(account),
        el("div", { class: "setting-meta" }, administrator && pill("Administrator"), ...stands(member), state !== "erased" && `${bytes(kept)} used${erasable_at === undefined ? "" : ` · Can be erased from ${when(erasable_at)}`}`),
        ...ends,
        keeps,
        !admitted && state !== "purging" && lets("Allow again", account, revision, state === "erased" ? BEGINS_ANEW : COMES_BACK, () => tells(account, wasLetIn)),
        erasable && page.act("athanor.erase", { account }, again),
      );
      rows.set(account, { row: made, member, ends, keeps });
      keepsOne();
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
        pill(rule === "allow" ? "Allowed" : "Blocked", rule === "allow" ? undefined : "warn"),
        rule === "allow" ? page.act("door.deny", { account }, again, "Block", KEEPS_OUT) : lets("Allow", account, 0, words("door.allow").sentence, again),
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
    ({ invitation, expires_at }, _, called) => row(called, `expires ${when(expires_at)}`, page.act("invitation.revoke", { invitation }, again)),
    "No open invitations.",
    ({ invitation, label }) => [invitation, label],
  );
  // The way there, from where somebody looks for it.
  const opens: HTMLElement = button("Open Security", () => ground.secures(opens));
  return {
    parts: [
      part("Members", list.element, beneath),
      part("Invitations", el("p", { class: "quiet" }, `Open ${security(ground)} to invite someone. If this CYFR is reached by its private link, you let a member add a new computer there too.`), el("div", { class: "acts" }, opens), invitations.element),
      outside,
    ],
    again() {
      rows.clear();
      beneath.textContent = "";
      return Promise.all([list.again(), others.again(), invitations.again(), who.refresh(true)]);
    },
  };
}
