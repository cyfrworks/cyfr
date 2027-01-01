// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// How a person stands in this CYFR, its limits, and what was decided.

import { button, el } from "../dom.ts";
import type { Decision } from "../gen/decision.ts";
import { type Ground, Missing, type Page, bytes, facts, part, pill, row, when } from "../parts.ts";
import type { Me } from "../people.ts";
import { type Drawn, type Viewer, viewed } from "./viewer.ts";

/** What came of a call, as its person is told it. */
const CAME_TO = {
  done: ["Done"],
  begun: ["Started"],
  asked: ["Asked you first"],
  nothing: ["Nothing changed"],
  failed: ["Failed", "bad"],
  refused: ["Refused", "bad"],
  unsigned: ["Asked you to sign"],
  unknown: ["Not known", "warn"],
} as const satisfies Record<Decision["came_to"], readonly [string, ("warn" | "bad")?]>;
const BY = { person: "You", standing: "A chat", run: "A run", turn: "Your Aqua" } as const satisfies Record<Decision["actor"], string>;

function decision({ title, actor, came_to, why, at, more, ended_at }: Decision): HTMLElement {
  const [came, tone] = CAME_TO[came_to];
  const said = [BY[actor], when(at), more && `and ${more.toLocaleString()} more until ${when(ended_at ?? at)}`, came_to !== "unsigned" && why];
  return row(title ?? "Something this CYFR does not know", el("div", { class: "setting-meta" }, pill(came, tone), said.filter(Boolean).join(" · ")));
}

/** What a person keeps is counted in bytes, and said and typed in gigabytes: by their digits, since no number of a browser's holds every one of them. */
const DIGITS = 9;
const gigabytes = (bytes: number): string => {
  const digits = String(bytes).padStart(DIGITS + 1, "0");
  return `${digits.slice(0, -DIGITS)}.${digits.slice(-DIGITS)}`.replace(/\.?0+$/, "");
};
function bytesOf(typed: string): number {
  const [, whole = "", rest = ""] = /^(\d*)\.?(\d*)$/.exec(typed) ?? [];
  const kept = rest.replace(/0+$/, "");
  if (whole + rest === "" || kept.length > DIGITS) throw new Missing("Say how many gigabytes in digits, with nine at the most behind the point.");
  const bytes = Number(whole + kept.padEnd(DIGITS, "0"));
  if (!Number.isSafeInteger(bytes)) throw new Missing("That is more gigabytes than can be said here. Leave it empty for no limit.");
  return bytes;
}

/** What a CYFR holds everyone to, which its home tells and lets change only whoever administers it. */
function limits({ kernel }: Ground, page: Page): HTMLElement {
  // Said only where there is a limit to be over.
  const over = el("p", { class: "quiet", hidden: "" }, "When you keep more than your limit, your oldest finished runs are deleted to make room.");
  const loading = el("p", { class: "loading", role: "status" }, "Reading limits…");
  const caps = el("div", {}, loading);
  const names = { athanor_bytes: "Gigabytes a person may keep", pairs_per_person: "People one person may talk with alone", seats_per_thread: "People in one shared thread", shared_threads_made: "Shared threads one person may make" };
  const read = async () => {
    const answer = await page.does(() => kernel.call("settings.get", {}), "The limits for this CYFR could not be read.", (sentence) => sentence !== "" && caps.replaceChildren(el("p", { class: "trouble", role: "alert" }, sentence)));
    if (!answer) return;
    const { caps: held, revision } = answer.settings;
    const { athanor_bytes: most } = held;
    over.hidden = most === undefined;
    const shown = { ...held, ...(most === undefined ? {} : { athanor_bytes: gigabytes(most) }) };
    const limits = Object.entries(names).map(([name, label]) => ({ name, label, value: shown[name as keyof typeof names] }));
    const digits = new Intl.NumberFormat(undefined, { maximumFractionDigits: DIGITS });
    const said = limits.map(({ label, value }) => row(label, value === undefined ? "No limit" : digits.format(value as `${number}`)));
    const change = page.form(
      "settings.update",
      limits.map(({ name, label, value }) => ({ name, label, kind: "number" as const, optional: true, ...(name === "athanor_bytes" ? { exact: true } : {}), ...(value === undefined ? {} : { value }) })),
      ({ athanor_bytes: typed, ...others }) => ({
        caps: { ...others, ...(typed === undefined ? {} : { athanor_bytes: bytesOf(typed) }) },
        revision,
      }),
      read,
    );
    caps.replaceChildren(el("div", { class: "rows" }, ...said), change);
  };
  void read();
  return part("Limits", caps, over);
}

/** Which ways lead to a CYFR, as its home tells whoever administers it. They are read here, and changed on the server alone: whoever got hold of an administrator's session could otherwise open the CYFR to the world. */
function reached({ kernel }: Ground, page: Page): HTMLElement {
  const ways = el("div", {}, el("p", { class: "loading", role: "status" }, "Reading how this CYFR is reached…"));
  const way = (label: string, on: boolean, says: string) => row(label, el("div", { class: "setting-meta" }, pill(on ? "On" : "Off", on ? "good" : undefined), on && says));
  void page.does(() => kernel.call("settings.ways", {}), "How this CYFR is reached could not be read.", (sentence) => sentence !== "" && ways.replaceChildren(el("p", { class: "trouble", role: "alert" }, sentence))).then((answer) => {
    if (!answer) return;
    const { app, browser, network } = answer.ways;
    const at = browser ?? network;
    ways.replaceChildren(el("div", { class: "rows" },
      way("The CYFR app, by a private link", app, "Only people who are let in get through."),
      way(at === undefined ? "A browser" : `A browser, at ${URL.canParse(at) ? new URL(at).host : at}`, at !== undefined, browser !== undefined ? "Anyone can open the page. Only people who are let in can sign in." : "Only people in the Tailscale network this CYFR is in can open the page."),
    ));
  });
  return part("How this CYFR is reached", ways, el("p", { class: "quiet" }, "This is changed on the computer CYFR runs on, with ", el("code", {}, "cyfr access"), "."));
}

/** How a person's place here stands, in words. */
const STANDS = { live: "active", archived: "put away", purging: "being erased" } as const;

/** How `me` stands here, and an administrator how the CYFR is reached and what everybody is held to. */
function standing(ground: Ground, page: Page, me: Me): Drawn {
  const { people } = ground;
  const called = el("p", { class: "quiet" });
  people.says(called, () => void (called.textContent = people.mine === undefined ? "This CYFR has no name for you yet. Others here see you as someone without one." : `Others here see you as ${people.mine}.`));
  const yours = part("Your standing", called, facts({ "You administer this CYFR": me.administrator ? "Yes" : "No", "Kept here for you": bytes(me.bytes), "Your standing here": STANDS[me.state] }));
  return { parts: [yours, me.administrator && reached(ground, page), me.administrator && limits(ground, page)] };
}

export function home(ground: Ground, page: Page, viewer: Viewer): void {
  page.shows = true;
  const { kernel, people } = ground;
  const stands = viewed(page, viewer, (me) => standing(ground, page, me));
  const others = page.list(async () => ({ items: (await people.others())() }), ([person], __, called) => row(called, false, button("Begin a thread", async () => {
    const answer = await page.does(() => kernel.call("shared_thread.pair", { person }), "That thread could not be begun.");
    if (answer) ground.go({ page: "thread", thread: answer.paired.thread });
  })), "Nobody else is here.", (one) => one);
  // Whoever comes, goes or is called something else is so in the list too.
  people.says(others.element, () => void others.again());
  const decisions = page.list(
    async (before) => {
      // That something was read is recorded as well, for each time. It is no decision, and what is one would be lost among them.
      for (let from = before; ; ) {
        const { decisions } = (await kernel.call("decision.list", { limit: 50, ...(from ? { before: Number(from) } : {}) })).decisions;
        const items = decisions.filter(({ operation }) => operation !== "thread.seen");
        from = decisions.length === 50 ? String(decisions.at(-1)?.decision) : undefined;
        if (items.length > 0 || from === undefined) return { items, next: from };
      }
    },
    decision,
    "No decisions have been recorded.",
  );
  page.add(stands.element, part("Who else is here", others.element), part("Decisions", el("p", { class: "quiet" }, "What was asked of this CYFR as you, and what came of it. Which file, person or page it was about is not kept here."), decisions.element));
}
