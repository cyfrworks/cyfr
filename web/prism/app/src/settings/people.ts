// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Who may use this CYFR: its people, its invitations and its rules.

import { el } from "../dom.ts";
import { type Ground, type Page, bytes, part, pill, row, when } from "../parts.ts";

export function people(ground: Ground, page: Page): void {
  const { kernel, people: who } = ground;
  const list = page.list(
    async (after) => {
      const answer = await kernel.call("door.list", { show: "people", ...(after ? { after } : {}) });
      if (!("people" in answer)) return { items: [] };
      return { items: answer.people.people, next: answer.people.more ? answer.people.people.at(-1)?.account : undefined };
    },
    // Each by what every other page calls them, with the account an administrator lets in, removes or promotes beside it.
    ({ person, account, admitted, administrator, state, bytes: kept }, again) =>
      row(
        who.shows(person),
        el("span", { class: "setting-meta" }, el("span", { class: "account" }, account), administrator && pill("Administrator"), state !== "live" && pill(state, "warn"), `${bytes(kept)} kept`),
        admitted && (administrator ? page.act("door.demote", { account }, again) : page.act("door.promote", { account }, again)),
        admitted && page.act("door.deny", { account }, again),
        state === "archived" && page.act("athanor.erase", { account }, again),
      ),
    "No people here yet.",
  );
  const rules = page.list(
    async (after) => {
      const answer = await kernel.call("door.list", { show: "rules", ...(after ? { after } : {}) });
      if (!("rules" in answer)) return { items: [] };
      return { items: answer.rules.rules, next: answer.rules.more ? answer.rules.rules.at(-1)?.account : undefined };
    },
    ({ account, rule }, again) => row(account, rule === "allow" ? "may come in" : "may not come in", rule === "deny" && page.act("door.allow", { account }, again)),
    "No access rules have been set.",
  );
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
    part("People here", list.element),
    part("Invitations", el("p", { class: "quiet" }, "Open Security in the CYFR bar to invite someone."), invitations.element),
    part("Access rules", rules.element, page.form("door.allow", [{ name: "account" }], ({ account }) => ({ account }), () => rules.again())),
  );
}
