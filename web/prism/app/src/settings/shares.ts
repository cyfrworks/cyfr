// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a person shares and with whom, and what others share with them.

import { button, el } from "../dom.ts";
import type { Audience, Offered, Share } from "../gen/share.ts";
import { type Choice, apart, begun } from "../../../shared/src/names.ts";
import { type Ground, type Listing, type Page, asks, empty, part, pill, row } from "../parts.ts";
import { nothingYet } from "../nothing.ts";
import { sharedChoices } from "../threads.ts";

const usesToday = (count: number) => `${count.toLocaleString()} ${count === 1 ? "use" : "uses"} today`;

/** What kind of credential somebody else shares. */
const KINDS: Record<Offered["kind"], string> = { api_key: "API key" };

/** How a share stands, in words. */
const STATES: Record<Share["state"], string> = { live: "Shared", revoked: "Stopped" };
/** How often a share may be used in a day, by each person and by all of them. */
function limits({ each_person: each, everyone: all }: Share["caps"]): string {
  if (each === undefined && all === undefined) return "No daily limit";
  return `Each day ${each === undefined ? "no limit" : each.toLocaleString()} for each person, ${all === undefined ? "no limit" : all.toLocaleString()} in total`;
}

export function shares(ground: Ground, page: Page): void {
  const { kernel, people } = ground;
  /** What this person's credentials are called, and the threads they sit in, as they were when the list was read. */
  let names: Map<string, string> | undefined;
  let threads: (() => readonly Choice[]) | undefined;
  const credentials = async () => {
    const found: Choice[] = [];
    for (let after: string | undefined, more = true; more; ) {
      const answer = await kernel.call("vault.list", after ? { after } : {});
      if (!("entries" in answer)) break;
      for (const { entry, name } of answer.entries.entries) found.push([entry, name]);
      after = answer.entries.entries.at(-1)?.entry;
      more = answer.entries.more && after !== undefined;
    }
    return new Map(apart(found));
  };
  /** All they share and all that is shared with them. */
  const all = async () => {
    const [yours, others]: [Share[], Offered[]] = [[], []];
    for (let after: string | undefined, more = true; more; ) {
      const answer = await kernel.call("share.list", after ? { after } : {});
      if (!("shares" in answer)) break;
      yours.push(...answer.shares.yours);
      others.push(...answer.shares.offered);
      after = [answer.shares.yours.at(-1)?.share, answer.shares.offered.at(-1)?.share].filter((share) => share !== undefined).sort().at(-1);
      more = answer.shares.more && after !== undefined;
    }
    return { yours, others };
  };
  const unread = el("div", { class: "acts", hidden: "" }, el("p", { class: "quiet", role: "status" }, "Some names couldn’t be read. You can still stop each share."), button("Try again", () => void list.again()));
  const read = async () => {
    // A share is listed and can be ended whether or not what it names could be read. What an earlier reading had is not said for this one.
    [names, threads] = await Promise.all([credentials().catch(() => undefined), sharedChoices(ground, true).catch(() => undefined)]);
    unread.hidden = names !== undefined && threads !== undefined;
  };
  /** Those who sit in `thread`, by who they are and what it is called now. */
  const sitters = (thread: string) => {
    const shown = el("span", {});
    people.says(shown, () => void (shown.textContent = threads === undefined ? "a thread that couldn’t be read" : (threads().find(([of]) => of === thread)?.[1] ?? "a thread you aren’t in")));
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
  const noOffers = empty("Nothing is shared with you.");
  const list: Listing = page.list(
    async () => {
      await read();
      const { yours, others } = await all();
      const theirs = new Map(apart(others.map(({ share, name }) => [share, name])));
      offered.replaceChildren(...(others.length > 0 ? [] : [noOffers]), ...others.map(({ share, owner, kind, hosts }) => row(theirs.get(share), el("div", { class: "setting-meta" }, el("div", {}, people.shows(owner, (called) => `from ${called}`), ` · ${KINDS[kind]} · may be sent to ${hosts.join(", ")}`)))));
      return { items: yours };
    },
    ({ share, subject, audience, caps, state, used_today }, again, made) =>
      row(
        names === undefined ? "A credential that couldn’t be read" : (names.get(subject) ?? "A credential you no longer have"),
        el("div", { class: "setting-meta" }, pill(STATES[state]), el("div", {}, whom(audience), ` · ${limits(caps)} · ${made} · ${usesToday(used_today)}`)),
        button("Who used it", () => look(share)),
        state === "live" && page.act("share.revoke", { share }, again),
      ),
    () => nothingYet("Nothing shared yet", "Let a person, a thread or everyone here use a credential of yours. They use it and never see it.", asks(ground, page, "Share a credential", "share_form", list)),
    // A share has no name. When it was made tells it from any other, whatever else is the same of them.
    ({ share }) => [share, `Shared ${begun(share)}`],
  );
  page.actions(asks(ground, page, "Share a credential", "share_form", list)).add(part("Your shares", unread, list.element), uses, part("Shared with you", offered));
}
