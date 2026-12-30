// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The workspace: one home, its pages and threads, and the system's notices.

import { Appearance } from "./appearance.ts";
import { automation } from "./automation.ts";
import { type Known, type ThreadView, threadView } from "./thread-view.ts";
import type { Home, Transport } from "./bridge.ts";
import { type View, button, el } from "./dom.ts";
import { entries, entry } from "./entries.ts";
import { files } from "./files.ts";
import { type SymbolName, aquaFace, symbol } from "./icons.ts";
import { Kernel } from "./kernel.ts";
import { posture } from "./layout.ts";
import type { Ground } from "./parts.ts";
import { People } from "./people.ts";
import type { Place } from "./places.ts";
import { run } from "./runs.ts";
import { settings } from "./settings.ts";
import { Draft, why } from "./thread.ts";
import { Threads } from "./threads.ts";

const PAGES: [label: string, picture: SymbolName, place: Place][] = [
  ["Threads", "threads", { page: "thread" }],
  ["Entries", "entries", { page: "entries" }],
  ["Automation", "automation", { page: "automation" }],
  ["Files", "files", { page: "files" }],
  ["Settings", "settings", { page: "settings", section: "credentials" }],
];

const STANDING: Record<Home["state"], string> = {
  live: "Live",
  lost: "Out of reach",
  locked: "Locked",
  mismatch: "Not compatible",
  signed_out: "Signed out",
};

export function workspace(transport: Transport): void {
  const asking = el("p", { class: "asking", role: "status", hidden: "" });
  const homeName = el("small", { class: "home-name" });
  const status = el("span", { class: "home-status", role: "status", "data-standing": "connecting", title: "Connecting to your CYFR" }, "Connecting");
  const brand = el("header", { class: "brand" }, aquaFace(), el("div", { class: "brand-name" }, el("strong", {}, "CYFR"), homeName), status);
  let live = false;
  let shown: View | undefined;
  let threadShown: ThreadView | undefined;
  let keptDraft: string | undefined;
  const kernel = new Kernel(transport, {
    home(home, { draft, page, restarted }) {
      const wasLive = live;
      live = home.state === "live";
      homeName.textContent = home.name;
      brand.setAttribute("title", home.name);
      status.textContent = STANDING[home.state];
      status.setAttribute("data-standing", home.state);
      status.setAttribute("title", `${STANDING[home.state]} · ${home.name}`);
      appearance.reach(live, restarted);
      if (!live) people.lost();
      else void (people.me ? people.refresh() : begin());
      threadShown?.reach(live, restarted);
      if (shown !== threadShown) shown?.reach?.(live, restarted);
      // While it was out of reach whoever answers may have become another.
      if (live && !wasLive) void threads.look();
      // Loaded anew, as after a signature: its person is where they were, on that page as it opens.
      const was = PAGES.find(([, , place]) => place.page === page)?.[2];
      if (was) first = was;
      if (draft !== undefined) {
        if (threadShown) threadShown.restoreDraft(draft);
        else keptDraft = draft;
      }
    },
    sysState(isOpen, waiting) {
      asking.hidden = !isOpen;
      const notice = waiting === 0 ? "A CYFR panel is open." : "Your CYFR is asking you something.";
      asking.replaceChildren(notice, ...(waiting > 1 ? [el("span", { class: "waiting-count" }, ` ${waiting} cards waiting.`)] : []));
    },
  });
  const appearance = new Appearance(kernel);
  const drafts = new Draft(kernel);
  const trouble = el("p", { class: "trouble", role: "alert" });
  const main = el("main", { class: "page", tabindex: "-1" });
  const people = new People(kernel);
  const says = (error: unknown) => void (trouble.textContent = why(error, "That could not be done."));
  const ground: Ground = {
    kernel,
    people,
    appearance,
    asks: {
      open: (url) => void kernel.openLink(url).catch(says),
      copy: (text) => void kernel.copy(text).catch(says),
    },
    go: (place) => go(place, true),
    posture,
  };
  const threads = new Threads(ground, known);
  const listed = button("All threads", () => drawer(!threads.element.classList.contains("open"), true), {
    class: "drawer",
    "aria-controls": "thread-list",
    "aria-expanded": "false",
  });
  listed.replaceChildren(symbol("list"), "All threads");
  const pages = PAGES.map(([label, picture, place]) => {
    const element = button(label, () => go(place, true), { title: label });
    element.replaceChildren(symbol(picture), label);
    return { place, element };
  });
  const rail = el("nav", { class: "rail", "aria-label": "Pages" }, ...pages.map(({ element }) => element));
  // The strip: whose CYFR it is, the threads, and the pages at its foot. In a hand its parts stand apart.
  const strip = el("div", { class: "strip" }, brand, listed, threads.element, rail);
  const outside = el("div", { class: "drawer-shade", hidden: "", "aria-hidden": "true" });
  outside.addEventListener("click", () => drawer(false, true));

  /** The view of today's thread, while it is not known which that is. */
  let today: ThreadView | undefined;
  /** Which thread is shown, where that is known by its address. */
  let threadHere: string | undefined;

  function go(place: Place, focus = false): void {
    shown?.end?.();
    today = undefined;
    threadShown = undefined;
    threadHere = place.page === "thread" ? place.thread : undefined;
    trouble.textContent = "";
    drawer(false);
    listed.hidden = place.page !== "thread";
    document.body.setAttribute("data-page", place.page);
    kernel.page(place.page);
    shown = view(place);
    main.replaceChildren(shown.element);
    // What the page that was left said of anyone is let go of, with the page.
    people.tidy();
    for (const { place: { page }, element } of pages) mark(element, page === place.page);
    threads.show(place);
    main.scrollTop = 0;
    if (focus) main.focus({ preventScroll: true });
  }

  function view(place: Place): View {
    switch (place.page) {
      case "thread":
        return (threadShown = thread(place.thread ?? threads.today, place.fresh));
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

  /** What the list has of `named` by now. */
  function knows(named: string | undefined): Known {
    const [of, sits] = [threads.listed(named), threads.shared(named)];
    return {
      ...(of && { listed: of }),
      ...(sits?.title !== undefined && { title: sits.title }),
      ...(sits?.with !== undefined && { with: sits.with }),
      ...(sits?.kind !== undefined && { kind: sits.kind }),
    };
  }

  function thread(named: string | undefined, fresh?: true): ThreadView {
    const made = threadView(
      ground,
      {
        ...knows(named),
        ...(fresh && { fresh }),
        known: () => void threads.read(),
        stale: () => void threads.look(),
        changed(change) {
          if (!named) return;
          threads.change(named, change);
          if (change.gone) go({ page: "thread" });
          else if (change.title !== undefined) made.rename(change.title);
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
    if (threadHere !== undefined) threadShown?.relist(knows(threadHere), threads.answers);
  }

  /** In a hand, the thread list overlays the work until it is dismissed. */
  function drawer(open: boolean, focus = false): void {
    const wasOpen = threads.element.classList.contains("open");
    threads.element.classList.toggle("open", open);
    listed.setAttribute("aria-expanded", String(open));
    outside.hidden = !open;
    main.inert = open;
    if (open && focus) threads.focus();
    else if (wasOpen && focus) listed.focus();
  }

  addEventListener("resize", () => {
    if (posture() === "desk") drawer(false);
  });
  addEventListener("keydown", (event) => void (event.key === "Escape" && drawer(false, true)));

  let beginning = false;
  /** The page the workspace opens on: the one its person was on, where the host says one. */
  let first: Place = { page: "thread" };
  /**
   * Opens the workspace, once, when the home has said who this page's person
   * is: nothing is shown as anybody's before, and nothing in the strip is
   * pressed. Where the home does not say, that is shown, and it is asked
   * again when the home is next in reach. What everyone is called comes
   * after, by itself.
   */
  async function begin(): Promise<void> {
    if (beginning || people.me) return;
    beginning = true;
    try {
      await people.know();
    } catch (error) {
      main.replaceChildren(el("p", { class: "trouble", role: "alert" }, why(error, "Your CYFR did not say who you are here, so nothing is shown yet.")), button("Try again", () => void begin()));
      return;
    } finally {
      beginning = false;
    }
    strip.inert = false;
    go(first);
    void threads.read();
    void people.refresh();
  }

  strip.inert = true;
  globalThis.document.body.append(strip, outside, el("div", { class: "notes" }, asking, trouble), main);
  void begin();
}

const mark = (element: HTMLElement, on: boolean) => (on ? element.setAttribute("aria-current", "page") : element.removeAttribute("aria-current"));
