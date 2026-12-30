// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// How a person stands in this CYFR, its limits, and what was decided.

import { el } from "../dom.ts";
import { type Ground, type Page, bytes, facts, part, pill, row, when } from "../parts.ts";

export function home(ground: Ground, page: Page): void {
  const { kernel, people } = ground;
  const { me } = people;
  // Said only where there is a limit to be over.
  const over = el("p", { class: "quiet", hidden: "" }, "When you keep more than your limit, your oldest finished runs are deleted to make room.");
  if (me) page.add(part("Your standing", facts({ id_here: me.person, administrator: me.administrator ? "Yes" : "No", kept: bytes(me.bytes), state: me.state }), over));
  const loading = el("p", { class: "loading", role: "status" }, "Reading limits…");
  const caps = el("div", {}, loading);
  const names = { athanor_bytes: "Bytes a person may keep", pairs_per_person: "People one person may talk with alone", seats_per_thread: "People in one shared thread", shared_threads_made: "Shared threads one person may make" };
  const read = async () => {
    const answer = await page.does(() => kernel.call("settings.get", {}), "The limits for this CYFR could not be read.");
    loading.remove();
    if (!answer) return;
    const { caps: held, revision } = answer.settings;
    over.hidden = held.athanor_bytes === undefined;
    const said = Object.entries(names).map(([name, label]) => {
      const value = held[name as keyof typeof names];
      return row(label, value === undefined ? "No limit" : value.toLocaleString());
    });
    const change = page.form("settings.update", Object.entries(names).map(([name, label]) => ({ name, label, kind: "number" as const, optional: true, ...(held[name as keyof typeof names] === undefined ? {} : { value: held[name as keyof typeof names] as number }) })), (filled) => ({ caps: filled, revision }), read);
    caps.replaceChildren(el("div", { class: "rows" }, ...said), ...(me?.administrator ? [change] : []));
  };
  void read();
  const decisions = page.list(
    async (before) => {
      const { decisions } = (await kernel.call("decision.list", { limit: 50, ...(before ? { before: Number(before) } : {}) })).decisions;
      return { items: decisions, next: decisions.length === 50 ? String(decisions.at(-1)?.decision) : undefined };
    },
    ({ operation, actor, admitted, class: why, at, more, ended_at }) => row(operation, el("span", { class: "setting-meta" }, pill(admitted ? "Admitted" : "Refused", admitted ? undefined : "bad"), [actor, !admitted && why, when(at), more && `and ${more.toLocaleString()} more until ${when(ended_at ?? at)}`].filter(Boolean).join(" · "))),
    "No decisions have been recorded.",
  );
  page.add(part("Limits", caps), part("Decisions", decisions.element));
}
