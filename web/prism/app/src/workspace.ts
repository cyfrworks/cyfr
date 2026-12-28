// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The workspace: one home, its pages and threads, and the system's notices.

import { automation, run } from "./automation.ts";
import { type ThreadView, threadView } from "./thread-view.ts";
import type { Transport } from "./bridge.ts";
import { type View, button, el } from "./dom.ts";
import { entries, entry } from "./entries.ts";
import { files } from "./files.ts";
import { Kernel } from "./kernel.ts";
import { posture } from "./layout.ts";
import type { Ground } from "./parts.ts";
import { People } from "./people.ts";
import type { Place } from "./places.ts";
import { settings } from "./settings.ts";
import { Draft, why } from "./thread.ts";
import { Threads } from "./threads.ts";

const PAGES: [label: string, place: Place][] = [
  ["Threads", { page: "thread" }],
  ["Entries", { page: "entries" }],
  ["Automation", { page: "automation" }],
  ["Files", { page: "files" }],
  ["Settings", { page: "settings", section: "credentials" }],
];

export function workspace(transport: Transport): void {
  const asking = el("p", { class: "asking", role: "status", hidden: "" });
  let live = false;
  let threadShown: ThreadView | undefined;
  let keptDraft: string | undefined;
  const kernel = new Kernel(transport, {
    home(home, { draft, restarted }) {
      live = home.state === "live";
      threadShown?.reach(live, restarted);
      if (draft !== undefined) {
        if (threadShown) threadShown.restoreDraft(draft);
        else keptDraft = draft;
      }
    },
    sysState(isOpen, waiting) {
      asking.hidden = !isOpen;
      asking.textContent = waiting > 0 ? `Your CYFR is asking you something. ${waiting} more wait.` : "Your CYFR is asking you something.";
    },
  });
  const drafts = new Draft(kernel);
  const trouble = el("p", { class: "trouble", role: "alert" });
  const main = el("main", { class: "page", tabindex: "-1" });
  const people = new People(kernel);
  const says = (error: unknown) => void (trouble.textContent = why(error, "That could not be done."));
  const ground: Ground = {
    kernel,
    people,
    asks: {
      open: (url) => void kernel.openLink(url).catch(says),
      copy: (text) => void kernel.copy(text).catch(says),
    },
    go,
    posture,
  };
  const threads = new Threads(ground, known);
  const listed = button("All threads", () => drawer(!threads.element.classList.contains("open")), { class: "drawer", "aria-expanded": "false" });
  const pages = PAGES.map(([label, place]) => ({ place, element: button(label, () => go(place)) }));
  const rail = el("nav", { class: "rail", "aria-label": "Pages" }, ...pages.map(({ element }) => element));

  let shown: View | undefined;
  /** The view of today's thread, while it is not known which that is. */
  let today: ThreadView | undefined;

  function go(place: Place): void {
    shown?.end?.();
    today = undefined;
    threadShown = undefined;
    trouble.textContent = "";
    drawer(false);
    shown = view(place);
    main.replaceChildren(shown.element);
    for (const { place: { page }, element } of pages) mark(element, page === place.page);
    threads.show(place);
    main.scrollTop = 0;
  }

  function view(place: Place): View {
    switch (place.page) {
      case "thread":
        return (threadShown = thread(place.thread ?? threads.today));
      case "entries":
        return place.entry ? entry(ground, place.entry) : entries(ground);
      case "automation":
        return place.run ? run(ground, place.run) : automation(ground);
      case "files":
        return files(ground, place.path);
      case "settings":
        return settings(ground, place.section);
    }
  }

  function thread(named: string | undefined): ThreadView {
    const [of, title] = [threads.listed(named), threads.shared(named)];
    const made = threadView(
      ground,
      {
        ...(of ? { listed: of } : {}),
        ...(title === undefined ? {} : { title }),
        known: () => void threads.read(),
        changed(change) {
          if (!named) return;
          threads.change(named, change);
          if (change.gone) go({ page: "thread" });
          else if (change.title !== undefined) made.element.querySelector("h1")?.replaceChildren(change.title);
        },
      },
      named,
      live,
      drafts,
    );
    if (keptDraft !== undefined) {
      made.restoreDraft(keptDraft);
      keptDraft = undefined;
    }
    if (named === undefined) today = made;
    const tools = el(
      "nav",
      { class: "tools", "aria-label": "Tools" },
      button("Add a credential", () => void kernel.form("secret_form").catch(says)),
      button("Pair a chat", () => void kernel.form("pair_form").catch(says)),
    );
    made.element.append(tools);
    return made;
  }

  /** The list of threads was read: today's may be among them. */
  function known(): void {
    const { today: thread } = threads;
    if (thread) today?.adopt(thread);
  }

  /** In a hand, the list of threads lies over the page while it is wanted. */
  function drawer(open: boolean): void {
    threads.element.classList.toggle("open", open);
    listed.setAttribute("aria-expanded", String(open));
  }

  addEventListener("resize", () => drawer(false));
  addEventListener("keydown", (event) => void (event.key === "Escape" && drawer(false)));

  globalThis.document.body.append(rail, listed, threads.element, el("div", { class: "notes" }, asking, trouble), main);
  go({ page: "thread" });
  void people.read();
  void threads.read();
}

const mark = (element: HTMLElement, on: boolean) => (on ? element.setAttribute("aria-current", "page") : element.removeAttribute("aria-current"));
