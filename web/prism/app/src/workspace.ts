// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The workspace: the pages there are, the list of threads beside them, and
// the tinctures around them. Nothing of it is kept here: what a page shows
// is read of the home, and how the screen is arranged is the home's too.

import { automation, run } from "./automation.ts";
import { type ThreadView, threadView } from "./thread-view.ts";
import { Desk } from "./desk.ts";
import { type View, button, el } from "./dom.ts";
import { entries, entry } from "./entries.ts";
import { files } from "./files.ts";
import type { Wanted } from "./frames.ts";
import { Kernel } from "./kernel.ts";
import type { Ground } from "./parts.ts";
import { People } from "./people.ts";
import { type Place, asked } from "./places.ts";
import { settings } from "./settings.ts";
import { isShared, why } from "./thread.ts";
import { Threads } from "./threads.ts";

const PAGES: [label: string, place: Place][] = [
  ["Threads", { page: "thread" }],
  ["Entries", { page: "entries" }],
  ["Automation", { page: "automation" }],
  ["Files", { page: "files" }],
  ["Settings", { page: "settings", section: "credentials" }],
];

/** The tincture every CYFR ships that asks the web something. */
const WEATHER = "t:local.weather-lookup";

export function workspace(port: MessagePort): void {
  const asking = el("p", { class: "asking", role: "status", hidden: "" });
  const kernel = new Kernel((message) => port.postMessage(message), {
    // That something is asked, and how much waits: never what it says.
    sysState(isOpen, waiting) {
      asking.hidden = !isOpen;
      asking.textContent = waiting > 0 ? `Your CYFR is asking you something. ${waiting} more wait.` : "Your CYFR is asking you something.";
    },
    frameVerb: (verb) => desk.heard(verb),
  });
  port.onmessage = (event) => kernel.heard(event.data);

  const trouble = el("p", { class: "trouble", role: "alert" });
  const main = el("main", { class: "page", tabindex: "-1" });
  const stage = el("div", { class: "stage" }, main);
  const desk = new Desk(kernel, stage, main, wanted);
  stage.append(desk.pane);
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
    posture: () => desk.posture,
    open: (tincture) => desk.open(tincture),
  };
  const threads = new Threads(ground, known);
  const listed = button("All threads", () => drawer(!threads.element.classList.contains("open")), { class: "drawer", "aria-expanded": "false" });
  const pages = PAGES.map(([label, place]) => ({ place, element: button(label, () => go(place)) }));
  const rail = el("nav", { class: "rail", "aria-label": "Pages" }, ...pages.map(({ element }) => element), desk.shelf);

  let shown: View | undefined;
  let here: Place = { page: "thread" };
  /** The view of today's thread, while it is not known which that is. */
  let today: ThreadView | undefined;

  function go(place: Place): void {
    shown?.end?.();
    today = undefined;
    trouble.textContent = "";
    drawer(false);
    here = place;
    shown = view(place);
    main.replaceChildren(shown.element);
    for (const { place: { page }, element } of pages) mark(element, page === (place.page === "canvas" ? "thread" : place.page));
    threads.show(place);
    main.scrollTop = 0;
    desk.place();
  }

  function view(place: Place): View {
    switch (place.page) {
      case "thread":
        return thread(place.thread ?? threads.today);
      case "canvas":
        return canvas(place.thread, place.entry);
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

  function thread(named: string | undefined): View {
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
    );
    if (named === undefined) today = made;
    const tools = el(
      "nav",
      { class: "tools", "aria-label": "Tools" },
      button("Add a credential", () => void kernel.form("secret_form").catch(says)),
      button("Pair a chat", () => void kernel.form("pair_form").catch(says)),
      button("Open Weather Lookup", () => desk.open(WEATHER)),
    );
    made.element.append(tools);
    return made;
  }

  /** The list of threads was read: today's may be among them. */
  function known(): void {
    const { today: thread } = threads;
    if (thread) today?.adopt(thread);
  }

  /** A thread as its canvas draws it. */
  function canvas(thread: string, entry?: string): View {
    const at = el("div", { class: "slot" });
    const title = el("h1", {}, "Canvas");
    const said = el("p", { class: "trouble", role: "alert" });
    const { document } = desk.layout;
    const daily = threads.listed(thread)?.kind === "daily" || thread === threads.today;
    const end = desk.canvas(entry ?? (daily ? document.daily : document.workspace), isShared(thread) ? { shared: thread } : { thread }, at, () => {
      const held = desk.held(at);
      if (held?.state === "open") title.textContent = held.title;
      said.textContent = held?.trouble ?? (held ? "" : "The canvas is closed.");
    }, entry ? { kind: "thread", id: thread } : undefined);
    const element = el("section", { class: "canvas" }, el("header", {}, title, button("Messages", () => go({ page: "thread", thread }))), said, at);
    return { element, end };
  }

  /** What a tincture asked for: another tincture, a page, or a file. */
  function wanted(verb: Wanted): void {
    if (verb.verb === "open") {
      const { ref, subject } = verb.args;
      // Opened on a thread, it draws that thread. Every other it opens on its own data.
      if (subject?.kind === "thread") return go({ page: "canvas", thread: subject.id, entry: ref });
      return desk.open(ref, subject);
    }
    if (verb.verb === "settings") return go(asked(verb.args.page, verb.args.ref));
    const { file } = verb.args;
    return go({ page: "files", path: file.startsWith("data/") ? file : `data/${file}` });
  }

  /** In a hand, the list of threads lies over the page while it is wanted. */
  function drawer(open: boolean): void {
    threads.element.classList.toggle("open", open);
    listed.setAttribute("aria-expanded", String(open));
    desk.cover(open && desk.posture === "hand" ? threads.element : undefined);
  }

  addEventListener("resize", () => {
    drawer(false);
    desk.resized();
  });
  new ResizeObserver(() => desk.resized()).observe(main);
  addEventListener("scroll", () => desk.place(), { capture: true, passive: true });
  addEventListener("keydown", (event) => void (event.key === "Escape" && drawer(false)));

  globalThis.document.body.append(rail, listed, threads.element, el("div", { class: "notes" }, asking, trouble), stage);
  go(here);
  void people.read();
  void threads.read();
}

const mark = (element: HTMLElement, on: boolean) => (on ? element.setAttribute("aria-current", "page") : element.removeAttribute("aria-current"));
