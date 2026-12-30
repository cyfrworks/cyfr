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
import { type Ground, type Page, bytes, part, pill, row, when } from "../parts.ts";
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
const REMOVES_YOU = "You are signed out everywhere. What you share and schedule stops. You leave every shared thread, and your one-to-one threads close. What you kept stays sealed until an administrator lets you back in.";
const REMOVES_NOTHING = "They cannot sign in any more. Nothing of theirs is kept here.";
const COMES_BACK = "They find what they kept, and what others still share with them works again. What they shared does not, and what they scheduled stays paused until they turn it on. Shared threads and administration do not come back by themselves.";
const BEGINS_ANEW = "What they kept was erased, and they begin anew. What others still share with them works again.";
const KEEPS_OUT = "They cannot come in, by an invitation either.";
/** What came of either, by how the home says they stand after it, where it says so. */
const REMOVED = { live: "", archived: "What they kept stays sealed until you let them back in.", purging: "What they kept is being erased.", erased: "Nothing of theirs is kept here." };
const LET_IN = { live: "They find what they kept.", archived: "", purging: "", erased: "What they kept was erased, and they begin anew." };
/** What is said where somebody stands otherwise by now than as their administrator was told what comes of letting them back in: that was not done. */
const CHANGED = { live: "They were let back in already.", archived: `Something changed, and they were not let in yet. ${COMES_BACK}`, purging: "What they kept is being erased, and they were not let in. They can be once that is done.", erased: `They were not let in yet. ${BEGINS_ANEW}` };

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
function everyone({ kernel, people: who }: Ground, page: Page, me: Me, again: () => Promise<void>): Drawn {
  /** The row that says something. */
  let last: HTMLElement | undefined;
  /** What each row says something by, of the account it is for, and how whoever it is stands. */
  const says = new Map<string, { say(sentence: string): void; state?: Member["state"] }>();
  /** A row, with room to say what would come of what is asked in it, and what came of that. It stays until another row says something: what stands beneath is not to move as its person turns there. */
  const asked = (account: string, state: Member["state"] | undefined, make: (asks: (sentence: string | undefined) => () => void) => HTMLElement): HTMLElement => {
    const said = el("p", { class: "quiet row-says", role: "status" });
    said.hidden = true;
    const say = (sentence: string) => {
      if (last) last.hidden = true;
      last = said;
      said.textContent = sentence;
      said.hidden = false;
    };
    says.set(account, { say, ...(state ? { state } : {}) });
    const made = make((sentence = "") => () => say(sentence));
    made.append(said);
    return made;
  };
  /** Reads the page again, and says what came of it in the row it was done in: said above the list, it would push another row's button under the pointer. Where that row is there no more it is said under the list. It says a name that is an administrator's to read, and goes with the list. */
  const tells = async (account: string, came: string, by: Record<Member["state"], string>) => {
    const sentence = came && `${here.name(account)} ${came}`;
    await again();
    const row = says.get(account);
    if (row) row.say([sentence, row.state && by[row.state]].filter(Boolean).join(" "));
    else beneath.textContent = sentence;
  };
  const done = (account: string, came: string, by: Record<Member["state"], string>) => () => tells(account, came, by);
  const beneath = el("p", { class: "feedback", role: "status" });
  /** One piece of the list, after the account of the one before. */
  const piece = async (after?: string) => {
    const answer = await kernel.call("door.list", { show: "people", ...(after ? { after } : {}) });
    return "people" in answer ? answer.people : { people: [], more: false };
  };
  /** Lets `member` back in, of the piece `after`. Its person is told what they find, and somebody else may have that erased before they press again: so the home is asked then, and where it says otherwise nothing is done, and they are told and asked anew. */
  const returns = ({ account, state }: Member, after: string | undefined, says: () => void) => {
    const made = sure("Let back in", async () => {
      made.disabled = true;
      const came = await page.does(async () => {
        const now = (await piece(after)).people.find((one) => one.account === account);
        if (!now || now.admitted || now.state !== state) return "changed";
        await kernel.call("door.allow", { account });
        return "done";
      });
      made.disabled = false;
      if (came === "done") await tells(account, "can sign in again.", LET_IN);
      if (came === "changed") await tells(account, "", CHANGED);
    }, undefined, says);
    return made;
  };
  /** Those whose rows are on the page. */
  let here = new Called();
  /** How many pieces of the list there are on the page: as many are read again, so that whoever was changed stands where they stood. */
  let pieces = 0;
  const list = page.list(
    async (after) => {
      const names = after === undefined ? new Called() : here;
      const items: { member: Member; names: Called; after: string | undefined }[] = [];
      let next = after;
      for (let left = after === undefined ? Math.max(pieces, 1) : 1; left > 0; left--) {
        const { people, more } = await piece(next);
        names.add(people, people.find(({ person }) => person === me.person)?.account);
        const from = next;
        items.push(...people.map((member) => ({ member, names, after: from })));
        next = more ? people.at(-1)?.account : undefined;
        if (next === undefined) break;
      }
      pieces = after === undefined ? Math.max(pieces, 1) : pieces + 1;
      return { items, next };
    },
    ({ member, names, after }) => {
      here = names;
      const { person, account, admitted, administrator, state, bytes: kept, erasable, erasable_at } = member;
      return asked(account, state, (asks) => row(
        names.shows(account),
        el("span", { class: "setting-meta" }, administrator && pill("Administrator"), ...stands(member), state !== "erased" && `${bytes(kept)} kept${erasable_at === undefined ? "" : ` · Can be erased from ${when(erasable_at)}`}`),
        admitted && page.act(administrator ? "door.demote" : "door.promote", { account }, again),
        admitted && page.act("door.deny", { account }, done(account, "was removed.", REMOVED), undefined, asks(person === me.person ? REMOVES_YOU : state === "erased" ? REMOVES_NOTHING : words("door.deny").sentence)),
        !admitted && state !== "purging" && returns(member, after, asks(state === "erased" ? BEGINS_ANEW : COMES_BACK)),
        erasable && page.act("athanor.erase", { account }, again, undefined, asks(words("athanor.erase").sentence)),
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
        const names = (after === undefined ? new Called() : strangers).add(items);
        return { items: items.map((rule): [Rule, Called] => [rule, names]), next: from };
      }
    },
    ([{ account, rule }, names]) => {
      strangers = names;
      return asked(account, undefined, (asks) => row(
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
  return {
    parts: [
      part("Everyone", list.element, beneath),
      part("Invitations", el("p", { class: "quiet" }, "Open Security in the CYFR bar to invite someone."), invitations.element),
      outside,
    ],
    again() {
      says.clear();
      beneath.textContent = "";
      return Promise.all([list.again(), others.again(), invitations.again(), who.refresh(true)]);
    },
  };
}
