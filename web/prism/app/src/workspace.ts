// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The workspace: one home, its pages and threads, and the system's notices.

import { Appearance } from "./appearance.ts";
import { automation } from "./automation.ts";
import { type ThreadView, forgetsCanvases, threadView } from "./thread-view.ts";
import { type Transport, isBrowsed } from "./bridge.ts";
import { type View, button, el, focused, focuses, keepsFocus, pressing, uncovers } from "./dom.ts";
import { Drafts, dayOf } from "./drafts.ts";
import { entries, entry } from "./entries.ts";
import { dressed, forgetsFaces } from "./faces.ts";
import { forgetsSource } from "./source.ts";
import { standingsOf } from "./standings.ts";
import { files } from "./files.ts";
import { type SymbolName, symbol } from "./icons.ts";
import { Kernel, Refused } from "./kernel.ts";
import { posture } from "./layout.ts";
import { type Ground, discards, goesWith, unsent } from "./parts.ts";
import { People } from "./people.ts";
import type { Place } from "./places.ts";
import { GUARD_MS, type Handed, type Home, type Page as PageName, SECTIONS } from "../../shared/src/port.ts";
import { run } from "./runs.ts";
import { unversioned } from "./published.ts";
import { settings } from "./settings.ts";
import { forgets, why } from "./thread.ts";
import { walkthrough } from "./walkthrough.ts";
import { DAY_MS, Threads, day } from "./threads.ts";
import { KEYRING_LOCKED } from "../../shared/src/names.ts";
import { tile } from "../../shared/src/tile.ts";

const AUTOMATION: [place: Place, called: string] = [{ page: "automation" }, "Automation"];
const PROGRAMS: [place: Place, called: string] = [{ page: "settings", section: "programs" }, "Settings → Programs"];
const SERVERS: [place: Place, called: string] = [{ page: "settings", section: "servers" }, "Settings → Tool servers"];
/** Where the form is that each call is sent from which a home may refuse once it was signed for, and what that page is called. */
const FORMS: Record<string, [place: Place, called: string]> = {
  "program.create": PROGRAMS,
  "program.update": PROGRAMS,
  "webhook.create": AUTOMATION,
  "toolserver.create": SERVERS,
  "toolserver.update": SERVERS,
};
/** The place that a page is by the name a host has of it. */
/** What is said on another page of a change that waits on the one that is `called` so. */
const keptAt = (called: string): string => `Your change wasn’t made. It is kept at the top of ${called}.`;
const placeOf = (page: PageName): Place => {
  const section = SECTIONS.find((name) => page === `settings.${name}`);
  return section ? { page: "settings", section } : { page: page as "thread" | "entries" | "automation" | "files" };
};
const PAGES: [label: string, picture: SymbolName, place: Place][] = [
  ["Threads", "threads", { page: "thread" }],
  ["Entries", "entries", { page: "entries" }],
  ["Automation", "automation", { page: "automation" }],
  ["Files", "files", { page: "files" }],
  ["Settings", "settings", { page: "settings", section: "credentials" }],
];

const STANDING: Record<Home["state"], string> = {
  live: "Connected",
  lost: "Out of reach",
  locked: "Locked",
  key_locked: "Keyring locked",
  mismatch: "Another version",
  signed_out: "Signed out",
};

/** Why nothing goes on: what the person at this computer does to end that, or what it means for what they see and send until it ends by itself. */
const HELD_UP: Partial<Record<Home["state"], string>> = {
  locked: "This computer is locked. Unlock it to continue.",
  key_locked: KEYRING_LOCKED,
  signed_out: "This computer is signed out of this CYFR. Press its name at the top, then “Your CYFRs”, to see how it stands.",
};

/** The same of one that is out of reach: that what was here last is before them only where something is. */
const away = (isShown: boolean) => `Can’t reach this CYFR${isShown ? " — showing what was last loaded" : ""}. If this continues, CYFR may be stopped, offline, or at a new address.`;

export function workspace(transport: Transport): void {
  keepsFocus();
  /** Empty, and there to be heard, for as long as nothing holds it up. */
  const heldUp = el("p", { class: "held-up", role: "status" });
  /** That CYFR has something open over this page, for whoever does not see it: said once as it comes, and not seen. */
  const asking = el("div", { class: "asking unseen", role: "status" });
  /** What dims the page meanwhile, as under any dialog, where the host asks in a window of its own: one that has a bar lays its own over the page. */
  const dimmed = el("div", { class: "asked", hidden: "" });
  let isAsked = false;
  /** What had the keyboard on the page as it was dimmed. */
  let had: Element | null = null;
  /**
   * Dims the page for as long as its host has something open over it in a window of its own, and has it take nothing
   * meanwhile, as under any dialog: the host holds its window against a hand, and no window's hold keeps out a press
   * that a screen reader makes. What says that something is open stays to be heard.
   */
  const dims = () => {
    const isHeld = isAsked && !hasBar;
    if (isHeld === !dimmed.hidden) return;
    if (isHeld) had = document.activeElement;
    dimmed.hidden = !isHeld;
    strip.inert = around.element.inert = isHeld;
    main.inert = isHeld || threads.element.classList.contains("open");
  };
  /** What had the keyboard as the page was dimmed has it again once the page is its person's, unless something else on it has it or is to have it by then: a part that takes nothing loses the keyboard, and a browser gives it back to nothing. */
  const givesBack = () => {
    if (!dimmed.hidden) return;
    if ([null, document.body].includes(focused() as HTMLElement | null) && (had as HTMLElement | null)?.isConnected) focuses(had as HTMLElement, { preventScroll: true });
    had = null;
  };
  /** The CYFR that is open, by its tile and its name. */
  const homeTile = el("span", { class: "home-tile", "aria-hidden": "true" });
  const homeName = el("strong", { class: "home-name" }, "CYFR");
  const status = el("span", { class: "home-status", role: "status", "data-standing": "connecting", title: "Connecting to this CYFR" }, "Connecting");
  const brand = el("header", { class: "brand" });
  let live = false;
  /** Whether the host has a bar of its own. Until it has said a word, nothing is shown that one might show too. */
  let hasBar = true;
  /** The home's address, once the host has said it. */
  let origin = "";
  /** How many cards wait for their person, which is all the host says of them. */
  let cardsWait = 0;
  /** Which way to the host's own was pressed, until the host is done with what that opened. */
  let pressed: HTMLElement | undefined;
  let shown: View | undefined;
  let threadShown: ThreadView | undefined;
  /** Which thread that is, once it has a name. */
  let threadHere: string | undefined;
  /** The call that was handed back, until its person opens it again or lets it go on the page of its form. */
  let handed: Handed | undefined;
  /** The session it is, by its epoch: a home that began again in it is the same. */
  let session: number | undefined;
  /** The page that is shown, and whether its person typed, chose or pressed anything there. */
  let at: Place | undefined;
  let isUsed = false;
  /** The thread that was open last, where that was not today's. */
  let last: string | undefined;
  /** Where *Threads* leads: back to that one, as long as its person sits there, and else to today's. */
  const back = (): Place => ({ page: "thread", ...(last !== undefined && threads.sits(last) && { thread: last }) });
  const kernel = new Kernel(transport, {
    home(home, { bar, draft, page, thread, led, entry, signed, program, refused, restarted }) {
      if (bar !== undefined) {
        hasBar = bar;
        heads();
        ways();
        dims();
        givesBack();
      }
      if (draft) drafts.restore(draft);
      // A call that nobody took up is of the session it was handed back in, and goes with it.
      if (handed && home.epoch !== session) {
        const [place, called = ""] = FORMS[handed.op] ?? [];
        if (first === place) first = { page: "thread" };
        // There is nothing at that page's top any more.
        if (trouble.textContent === keptAt(called)) trouble.textContent = "";
        handed = undefined;
        shown?.handed?.();
      }
      session = home.epoch;
      origin = home.origin;
      const wasLive = live;
      live = home.state === "live";
      const { letters, ground: colour } = tile(home.name, home.origin);
      homeTile.textContent = letters;
      homeTile.style.backgroundColor = colour;
      homeName.textContent = home.name;
      brand.setAttribute("title", home.name);
      homes.setAttribute("aria-label", `${home.name}, your CYFRs`);
      status.textContent = STANDING[home.state];
      status.setAttribute("data-standing", home.state);
      status.setAttribute("title", `${STANDING[home.state]} · ${home.name}`);
      holdsUp(home.state);
      // What was read is shown no more once the home began again, or lets this computer in no more: then nothing that was written is either.
      if (home.state === "signed_out") putOut();
      if (restarted || home.state === "signed_out") {
        forgets(kernel);
        standingsOf(kernel).forgets();
      }
      appearance.reach(live, restarted);
      // What its person sent and is not said yet goes now, or waits and says so.
      drafts.reach(live, restarted);
      if (!live) people.lost();
      else void (people.me ? people.refresh() : begin());
      threadShown?.reach(live, restarted);
      if (shown !== threadShown) shown?.reach?.(live, restarted);
      // While it was out of reach anything may have become another: whoever answers, and how a thread stands.
      if (!live && wasLive) threads.lost();
      if (live && !wasLive && people.me) threads.back();
      // What the crew wears may have been chosen elsewhere meanwhile.
      if (live && (!wasLive || restarted) && people.me) void dressed(kernel).catch(() => {});
      // Loaded anew, as after a signature: its person is where they were, on that page as it opens.
      if (page) {
        const place: Place = entry !== undefined ? { page: "entries", entry: unversioned(entry) } : thread !== undefined ? { page: "thread", thread } : placeOf(page);
        // Led to a thread later, by a press on a notice of the host's, they are there at once, and where they answer.
        if (!people.me || isOut) [first, at, isLed] = [place, undefined, led === true];
        else if (threadHere !== thread) brings(place, led === true, true);
        else {
          // What they are brought to is there already, maybe behind the list that is open over it.
          if (threads.element.classList.contains("open")) {
            drawer(false);
            focuses(main, { preventScroll: true });
          }
          if (led) threadShown?.answers();
        }
      }
      // What its person signed for, or did on a page of the kernel's, is done, or the home is back that was out of reach or began again: what the page shows may be of before.
      // Let in again, its person is where they were, on that page as it opens anew.
      if (program !== undefined) added = program;
      if (live && isOut && people.me) letIn(at ?? first);
      else if (signed || (live && (!wasLive || restarted))) rereads();
      goesOn();
      // A call that is handed back is said at the top of the page of the form it was sent from. Its person is taken there, unless they are there or typed something where they are: nothing of that is lost.
      const from = refused && FORMS[refused.op];
      if (!refused || !from) return;
      handed = refused;
      const [place, called] = from;
      if (!people.me) first = place;
      else if (!isAt(place) && !isUsed) go(place, true);
      else {
        shown?.handed?.();
        if (!isAt(place)) trouble.textContent = keptAt(called);
      }
    },
    sysState(isOpen, waiting) {
      const isDone = !isOpen && isAsked;
      isAsked = isOpen;
      dims();
      cardsWait = waiting;
      ways();
      if (isDone) returns();
      givesBack();
      // What it is, and not how many wait: that is counted where the way to the cards is. It is said as it becomes so, and no second time while it stands.
      const says = !isOpen ? "" : waiting === 0 ? "CYFR has something open. Close it to continue here." : "A card from this CYFR is open.";
      if (asking.textContent !== says) asking.textContent = says;
    },
  });
  /** Whoever pressed a way to what is the host's own is back at that, or on the page where it is gone. */
  function returns(): void {
    if (!pressed) return;
    if ([null, pressed, document.body].includes(focused() as HTMLElement | null)) focuses(pressed.hidden || !pressed.isConnected ? main : pressed, { preventScroll: true });
    pressed = undefined;
  }
  const appearance = new Appearance(kernel);
  const drafts = new Drafts(kernel, false);
  const trouble = el("p", { class: "trouble", role: "alert" });
  /** What leads elsewhere while something stands filled in on the page that is open, with the way there. */
  const led = el("p", { class: "led", role: "status" });
  const main = el("main", { class: "page", tabindex: "-1" });
  // A press that led to another page is none on that one: what was pressed is gone with the page it was on.
  for (const used of ["input", "change", "click"])
    main.addEventListener(used, (event) => {
      isUsed ||= main.contains(event.target as Node);
      // Whoever turns to the page again leaves it no more: the next press of a way elsewhere is a first one.
      if (leaving?.by !== event) stays();
    });
  const people = new People(kernel);
  const says = (error: unknown) => void (trouble.textContent = why(error, "That couldn’t be done."));
  const ground: Ground = {
    kernel,
    people,
    appearance,
    asks: {
      open: (url) => void kernel.openLink(url).catch(says),
      copy: (text) => void kernel.copy(text).catch(says),
    },
    go(place, done, offered) {
      if (go(place, true, { done, offered, again: () => ground.go(place) }) && place.page === "thread" && place.begun) threadShown?.answers();
    },
    get called() {
      return homeName.textContent ?? "";
    },
    writes: async (person, words) => {
      const opens = threads.opening();
      const thread = await threads.pairs(person);
      const desk = drafts.at(thread);
      if (words !== undefined && desk.draft.text === "") desk.write({ ...desk.draft, text: words });
      opens({ page: "thread", thread });
    },
    secures: (way) => leads(way, "security"),
    answers: (way) => opens(way, kernel.cards()),
    handed(op) {
      const kept = handed;
      if (kept?.op !== op) return undefined;
      return { args: kept.args as never, why: kept.why, taken: () => void (handed === kept && (handed = undefined)) };
    },
    posture,
    get bar() {
      return hasBar;
    },
    elsewhere: () => (hasBar || !isBrowsed(origin) ? undefined : () => ground.asks.open(origin)),
  };
  const threads = new Threads(ground, known);
  const around = walkthrough(ground, { at: () => at, isCovered: () => isOut || isAsked });
  const listed = button("All threads", () => drawer(!threads.element.classList.contains("open"), true), {
    class: "drawer",
    "aria-controls": "thread-list",
    "aria-expanded": "false",
  });
  listed.replaceChildren(symbol("list"), "All threads");
  threads.marks(listed);
  const pages = PAGES.map(([label, picture, place]) => {
    // Beside the threads themselves nothing leads to them: in a hand, where they are out of sight, this does.
    const element = button(label, () => go(place.page === "thread" ? back() : place, true), { title: label, class: place.page === "thread" ? "to-threads" : undefined });
    element.replaceChildren(symbol(picture), label);
    if (place.page === "thread") threads.marks(element);
    return { place, element };
  });
  const rail = el("nav", { class: "rail", "aria-label": "Pages" }, ...pages.map(({ element }) => element));
  // The ways to what is the host's own, where that has no bar to show them itself: the cards that wait, over the pages, so that none of those moves as one comes or goes, and the others at the name of this one.
  const opens = (way: HTMLElement, asked: Promise<unknown>) => {
    pressed = way;
    // A session that ends or begins meanwhile leaves it unanswered. What became of a page of its own is the host's to say.
    asked.catch((error) => void ((error instanceof Refused && error.refusal.class === "uncertain") || says(error)));
  };
  /** As `opens`, for what a host may show over this page: it says only by its answer that it is closed. */
  const leads = (way: HTMLElement, to: "security" | "homes") => {
    const asked = kernel.form(to);
    opens(way, asked);
    asked.then(returns, () => {});
  };
  const waits: HTMLElement = button("", () => ground.answers(waits), { class: "host-waits", hidden: "" });
  // Where the host has no bar of its own, it has a menu of its person's CYFRs come up at the name of this one. What stands in it is the host's to know. It says of itself that it is a button and no more: WebKit calls one with a menu a list to choose from, on Linux.
  const homes: HTMLElement = button("", () => leads(homes, "homes"), { class: "home-way" });
  // The strip: whose CYFR it is, the threads, and the pages at its foot. In a hand its parts stand apart.
  const strip = el("div", { class: "strip" }, brand, listed, threads.element, waits, rail);
  heads();
  // What nobody presses before it is known who is there: all but the name, whose menu is no home's.
  const pressable = [listed, threads.element, waits, rail];
  const outside = el("div", { class: "drawer-shade", hidden: "", "aria-hidden": "true" });
  outside.addEventListener("click", () => drawer(false, true));

  /** The day today's page was opened on, while it is not known which thread that is. */
  let openedOn: number | undefined;
  /** The thread its person was brought to from outside this page, until the home said, by a list that was asked for `since` then, that it is theirs. */
  let broughtTo: { thread: string; since: number; isToAnswer: boolean } | undefined;

  /** Brings its person to `place`, which was not chosen on this page: where they were before it was loaded, or where a notice of the host's leads. Where they sit there no more they are at today's. */
  function brings(place: Place, isToAnswer: boolean, focus = false): void {
    if (!go(place, focus, { again: () => brings(place, isToAnswer, true) })) return;
    if (isToAnswer) threadShown?.answers();
    if (place.page !== "thread" || place.thread === undefined) return;
    const { thread } = place;
    broughtTo = { thread, since: 0, isToAnswer };
    // As far as is known they do not: that is asked again, since the notice may be newer.
    if (threads.has(thread) !== false) return;
    broughtTo.since = threads.asking;
    void threads.read();
  }

  /** The program that was signed for on the page that is shown, or that is about to be. */
  let added: string | undefined;
  /** Has the page go on with the program that was added from there, once. */
  function goesOn(): void {
    if (added === undefined || !people.me || !shown) return;
    const program = added;
    added = undefined;
    shown.added?.(program);
  }

  /** The way to `place`, as its key is called. */
  const wayTo = (place: Place): string =>
    place.page === "thread"
      ? "Open the thread"
      : place.page === "automation" && place.run !== undefined
        ? "Open the run"
        : `Open ${(place.page === "entries" && place.entry) || PAGES.find(([, , { page }]) => page === place.page)?.[0]}`;
  /** The first press of a way elsewhere, from a page on which something stood filled in: where it led, what was said of it, and when. */
  let leaving: { to: string; by: Event; says: string; since: number } | undefined;
  /** Nobody is leaving any more: what was asked of that is asked no more. */
  function stays(): void {
    if (!leaving) return;
    if (trouble.textContent === leaving.says) trouble.textContent = "";
    leaving = undefined;
  }
  /**
   * Goes to `place`, and says whether it did. What is filled in and not sent on the page that is open is said before
   * that is left, by the rule the pages have inside them (`goesWith`): the question is asked of whoever pressed a way
   * elsewhere, and a second press of the same way leaves, once the question could be read. Where nobody pressed one,
   * and something that was `done`, a notice or a list leads on, the page stays and the way there is offered, unless it
   * is `offered` where its person looks: to press that is to go `again`.
   */
  function go(place: Place, focus = false, { done, offered, again = () => void go(place, true) }: { done?: string | undefined; offered?: true | undefined; again?: () => void } = {}): boolean {
    const filled = goesWith(main);
    const by = pressing();
    if (filled !== undefined && !by) {
      led.replaceChildren(`${done ? `${done} ` : ""}${unsent(filled)}`, ...(offered ? [] : [" ", button(wayTo(place), again)]));
      return false;
    }
    if (filled !== undefined && by) {
      const [to, now] = [JSON.stringify(place), performance.now()];
      if (leaving?.to !== to) {
        stays();
        leaving = { to, by, says: discards(filled), since: now };
        trouble.textContent = leaving.says;
        return false;
      }
      // Two presses in a row are one, as where the kernel asks.
      if (now - leaving.since < GUARD_MS) {
        leaving.by = by;
        return false;
      }
    }
    leaving = undefined;
    led.replaceChildren();
    shown?.end?.();
    threadShown = threadHere = openedOn = broughtTo = undefined;
    trouble.textContent = "";
    drawer(false);
    listed.hidden = place.page !== "thread";
    document.body.setAttribute("data-page", place.page);
    kernel.page(place.page === "settings" ? `settings.${place.section}` : place.page, place.page === "thread" ? place.thread : undefined);
    // What is put among the files is put there once: the page that is read anew puts nothing.
    [at, isUsed] = [place.page === "files" ? { page: "files", ...(place.path !== undefined && { path: place.path }) } : place, false];
    if (place.page === "thread") last = place.thread;
    shown = view(place);
    main.replaceChildren(shown.element);
    // What the page that was left said of anyone is let go of, with the page.
    people.tidy();
    for (const { place: { page }, element } of pages) mark(element, page === place.page);
    threads.show(place);
    main.scrollTop = 0;
    if (focus) focuses(main, { preventScroll: true });
    return true;
  }

  /**
   * Reads the page anew that is open. Where its person typed or pressed something, or is in it by the keyboard, that
   * stays, and only what the page lists is read anew. A thread hears of what is new by itself, but for what it says before anything was said there, and a run of all of it.
   */
  function rereads(): void {
    if (!people.me || !at || !shown || (at.page === "automation" && at.run !== undefined)) return;
    if (at.page === "thread") return void shown.anew?.();
    const [focused, top, tall] = [document.activeElement, main.scrollTop, shown.element.offsetHeight];
    if (isUsed || (focused !== main && main.contains(focused))) {
      if (!shown.anew?.()) trouble.textContent = "This page may be out of date. Open it again to see it as it is now.";
      return;
    }
    go(at);
    // Whoever had scrolled down stays there, while what was there comes again.
    if (top === 0) return;
    shown.element.style.minHeight = `${tall}px`;
    main.scrollTop = top;
  }

  /** Says at the head of the strip whose CYFR it is. Its name is the way to its person's others, where the host has no bar for that. */
  function heads(): void {
    const named = [homeTile, homeName];
    if (!hasBar) homes.replaceChildren(...named, symbol("down"));
    brand.replaceChildren(hasBar ? el("div", { class: "home-way" }, ...named) : homes, status);
  }

  /** Shows the cards that wait, once it is known that the host does not show them itself. */
  function ways(): void {
    waits.hidden = hasBar || cardsWait === 0;
    // Its number stands apart from its words, which a low strip leaves out.
    const [count, says] = [`${cardsWait}`, cardsWait === 1 ? "1 card waiting" : `${cardsWait} cards waiting`];
    waits.replaceChildren(symbol("waiting"), el("span", {}, count, el("span", {}, says.slice(count.length))));
    // Its sentence is its name whatever of it is drawn, to whoever hears the page and to whoever points at it.
    for (const name of ["aria-label", "title"]) waits.setAttribute(name, says);
  }

  /** Whether the page of the forms at `place` is the one that is shown. */
  function isAt(place: Place): boolean {
    if (at?.page === "settings") return place.page === "settings" && at.section === place.section;
    return at?.page === "automation" && at.run === undefined && place.page === "automation";
  }

  function view(place: Place): View {
    switch (place.page) {
      case "thread":
        return (threadShown = thread((threadHere = place.thread ?? threads.today), place.fresh));
      case "entries":
        return place.entry ? entry(ground, place.entry, place.file) : entries(ground);
      case "automation":
        return place.run ? run(ground, place.run) : automation(ground);
      case "files":
        return files(ground, place.path, place.puts);
      case "settings":
        return settings(ground, place.section, place.keys ? "keys" : place.sets ? "crew" : undefined);
    }
  }

  function thread(named: string | undefined, fresh?: true): ThreadView {
    // Today's is written in before it is known which thread it is.
    if (named === undefined) openedOn = day();
    const made = threadView(
      ground,
      {
        ...threads.stands(named),
        ...(fresh && { fresh }),
        known(thread) {
          if (openedOn !== undefined) drafts.binds(dayOf(openedOn), thread);
          [openedOn, threadHere] = [undefined, thread];
          threads.begun(thread);
          void threads.read();
        },
        stale: () => void threads.look(),
        sees(place) {
          if (threadHere !== undefined) threads.sees(threadHere, place);
        },
        asked(thread) {
          if (threads.today === thread) return;
          threads.begun(thread);
          void threads.read();
        },
        async update(change) {
          if (!named) return;
          await threads.change(named, change);
          if (change.archived) leaves(named);
        },
        changed({ gone, over }) {
          if (over && named) return threads.over(named);
          if (over === false && named) {
            threads.sitsAgain(named);
            if (threadHere === named) go({ page: "thread", thread: named }, main.contains(focused()));
            return;
          }
          if (!gone || !named) return void threads.read();
          // Nothing of it is kept from then on, whether or not a list ever said who sits there.
          drafts.keeps((thread) => thread !== named);
          threads.left(named);
          leaves(named);
        },
      },
      named,
      live,
      drafts.at(named ?? dayOf(day())),
    );
    const tools = el(
      "nav",
      { class: "tools", "aria-label": "Tools" },
      button("Add a credential", () => void kernel.form("secret_form").catch(says)),
      button("Connect a chat", () => void kernel.form("pair_form").catch(says)),
    );
    made.element.append(tools);
    return made;
  }

  /** `thread` is open no more, if it is still: its person may be elsewhere by now. */
  function leaves(thread: string): void {
    if (threadHere !== thread) return;
    // What they pressed for it may be gone by now, and the keyboard with it: nobody has gone elsewhere then.
    const at = focused();
    go({ page: "thread" }, at === null || at === document.body || main.contains(at));
  }

  /**
   * Whose the day `of` is: its thread's, once that is known. Where none came of it, it goes on as today, and is today's
   * thread's if there is one. By this one rule goes what was written on a day, and the page that was opened on it.
   */
  function whose(of: number): { thread: string } | { day: number } {
    const thread = threads.daily(of);
    if (typeof thread === "string") return { thread };
    if (thread === undefined || of >= day()) return { day: of };
    return threads.today === undefined ? { day: day() } : { thread: threads.today };
  }

  /** The home said how the threads stand, or the day is another: which thread a day's page is, and how the one that is open stands. */
  function known(): void {
    for (const of of drafts.days()) {
      const is = whose(of);
      drafts.binds(dayOf(of), "thread" in is ? is.thread : dayOf(is.day));
    }
    drafts.keeps((thread) => threads.sits(thread));
    // Whoever is brought back to where they sit no more is at today's: they chose nothing that could be told them as gone.
    const isTheirs = broughtTo === undefined || threads.has(broughtTo.thread, broughtTo.since);
    if (isTheirs === false) return void go({ page: "thread" }, main.contains(focused()));
    if (isTheirs && broughtTo !== undefined) {
      const { thread, since, isToAnswer } = broughtTo;
      broughtTo = undefined;
      // It was opened as one where they sit no more, and is opened anew.
      if (since > 0) {
        const isHere = main.contains(focused());
        go({ page: "thread", thread }, isHere);
        if (isToAnswer && isHere) threadShown?.answers();
        return;
      }
    }
    if (openedOn !== undefined) {
      const is = whose(openedOn);
      if ("thread" in is) {
        [openedOn, threadHere] = [undefined, is.thread];
        threadShown?.adopt(is.thread);
      } else openedOn = is.day;
    }
    if (threadHere !== undefined) threads.opens(threadHere);
    threadShown?.stands(threads.stands(threadHere));
  }

  /** At the end of each day whatever says "today" is of another thread, and says so. */
  function turns(): void {
    const next = setTimeout(() => {
      if (live && people.me) void threads.read();
      else known();
      turns();
    }, (day() + 1) * DAY_MS + 1000 - Date.now());
    (next as { unref?(): void }).unref?.();
  }

  /** In a hand, the thread list overlays the work until it is dismissed. */
  function drawer(open: boolean, focus = false): void {
    const wasOpen = threads.element.classList.contains("open");
    threads.element.classList.toggle("open", open);
    listed.setAttribute("aria-expanded", String(open));
    outside.hidden = !open;
    main.inert = open || !dimmed.hidden;
    if (open && focus) threads.focuses();
    else if (wasOpen && focus) focuses(listed);
    if (wasOpen && !open) uncovers();
  }

  addEventListener("resize", () => {
    if (posture() === "desk") drawer(false);
  });
  addEventListener("keydown", (event) => void (event.key === "Escape" && drawer(false, true)));

  /** This computer is let in no more, and nothing its person wrote or read is shown since. */
  let isOut = false;
  /**
   * The home lets this computer in no more. Nothing its person wrote or read
   * stays on it: what they were writing and what did not go are forgotten,
   * here and at the host, the page they were on is taken away with whatever
   * was typed in it, and nothing in the strip is shown or pressed.
   */
  function putOut(): void {
    drafts.forget();
    forgetsFaces();
    forgetsCanvases();
    threads.forgets();
    handed = undefined;
    if (isOut) return;
    isOut = true;
    document.body.setAttribute("data-out", "");
    for (const part of pressable) part.inert = true;
    drawer(false);
    shown?.end?.();
    // A page that is left keeps what was typed of a source: not here.
    forgetsSource(kernel);
    shown = threadShown = threadHere = undefined;
    trouble.textContent = "";
    main.replaceChildren();
    people.tidy();
  }

  /** How the home stands. */
  let stands: Home["state"] = "live";
  /** Says over every page why nothing goes on, if it does not. */
  function holdsUp(now = stands): void {
    stands = now;
    heldUp.textContent = (now === "lost" ? away(shown !== undefined) : HELD_UP[now]) ?? "";
  }

  /** Its person is let in, and the strip is theirs to press: they are shown `place`. */
  function letIn(place: Place): void {
    isOut = false;
    document.body.removeAttribute("data-out");
    for (const part of pressable) part.inert = false;
    brings(place, isLed);
    holdsUp();
    isLed = false;
    around.offers();
  }

  let beginning = false;
  /** The page the workspace opens on: the one its person was on, where the host says one. */
  let first: Place = { page: "thread" };
  /** Whether they come there by a notice of what somebody wrote, and so to answer. */
  let isLed = false;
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
      main.replaceChildren(el("p", { class: "trouble", role: "alert" }, why(error, "This CYFR didn’t say who you are here, so nothing is shown yet.")), button("Try again", () => void begin()));
      return;
    } finally {
      beginning = false;
    }
    // Put out again while that was read, nothing is opened.
    if (isOut && !live) return;
    letIn(first);
    goesOn();
    threads.follow();
    // What each of the crew wears is read once: until then, and where that fails, a face is by its name.
    void dressed(kernel).catch(() => {});
    void people.refresh();
  }

  turns();
  for (const part of pressable) part.inert = true;
  globalThis.document.body.append(around.element, strip, outside, el("div", { class: "notes" }, heldUp, asking, trouble, led), main, dimmed);
  void begin();
}

const mark = (element: HTMLElement, on: boolean) => (on ? element.setAttribute("aria-current", "page") : element.removeAttribute("aria-current"));
