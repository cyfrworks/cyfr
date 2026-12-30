// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a person asked their own Aqua beside a shared thread, and what it
// answers, shown where they asked it. It is said and kept in a thread of
// their own, today's as they asked, and nobody else reads it: this only
// looks there, from where they asked on.

import { type View, button, el } from "./dom.ts";
import type { Unanswered } from "./gen/thread.ts";
import type { Ground } from "./parts.ts";
import { type Item, Thread } from "./thread.ts";
import { UNANSWERED } from "./unanswered.ts";

/** Where it was asked: the thread it is kept in, and its place there. */
export interface Asked {
  thread: string;
  place: number;
}
export interface Beside extends View {
  reach(live: boolean, restarted: boolean): void;
}

/** `draws` makes the element of one thing there, and `leads` the button to where something is put right. */
export function beside(ground: Ground, { thread: of, place }: Asked, live: boolean, draws: (item: Item, thread: string) => HTMLElement, leads: (way: NonNullable<(typeof UNANSWERED)[Unanswered]["way"]>) => HTMLElement, closes: () => void): Beside {
  const said = el("ol", { class: "said", "aria-label": "Between you and your Aqua", "aria-live": "polite" });
  const state = el("p", { class: "quiet", role: "status" });
  const stop = button("Stop", () => thread.stop(), { hidden: "" });
  const shown = new Map<Item, HTMLElement>();
  const thread = new Thread(ground.kernel, ({ items, turn, trouble }) => {
    const now = items.filter((item) => item.place >= place);
    for (const item of shown.keys()) if (!now.includes(item)) shown.delete(item);
    for (const item of now) if (!shown.has(item)) shown.set(item, draws(item, of));
    const follows = said.scrollHeight - said.scrollTop - said.clientHeight < 48;
    said.replaceChildren(...now.map((item) => shown.get(item) as HTMLElement));
    const why = turn?.state === "failed" && turn.why ? UNANSWERED[turn.why] : undefined;
    const isGoing = turn?.state === "working" || turn?.state === "waiting";
    state.replaceChildren(trouble ?? (turn?.state === "waiting" ? "Your Aqua waits for your answer." : isGoing ? "Your Aqua is working…" : turn?.state === "failed" ? ["Your Aqua could not answer.", why?.says].filter(Boolean).join(" ") : ""), ...(why?.way ? [leads(why.way)] : []));
    stop.hidden = !isGoing;
    if (follows) said.scrollTop = said.scrollHeight;
  }, of, ground.people.me?.person, live);
  const element = el("section", { class: "beside", "aria-label": "Between you and your Aqua" },
    el("div", { class: "beside-head" },
      el("p", {}, el("strong", {}, "Only you see this"), " · kept in your own thread of the day"),
      el("div", { class: "acts" }, stop, button("Open it there", () => ground.go({ page: "thread", thread: of })), button("Close", closes)),
    ),
    said,
    state,
  );
  return {
    element,
    reach: (live, restarted) => thread.reach(live, restarted),
    end: () => thread.end(),
  };
}
