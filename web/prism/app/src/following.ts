// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What goes on at its end, as what a program writes: its person has the end in
// sight, or reads further up and is left there.

import { button, el, focuses, onceScrolled } from "./dom.ts";

/** How long nothing moves before the next scroll is one of its own. */
const STILL_MS = 300;

export interface Following {
  /** The log, with what takes its person back to its end. */
  element: HTMLElement;
  /** There is more in it: its end is in sight, or there is a way to it. */
  grows(): void;
  /** Runs `run`, which takes from its beginning. Where its person reads on above the end, the browser keeps what they read in its place, and so are the places kept here. */
  shortens(run: () => void): void;
  /** Its end is in sight again, wherever its person was. */
  comes(): void;
}

/**
 * Has `log` follow its end until its person scrolls away from there, and again once they are back, or press what stands
 * over its lower edge meanwhile.
 */
export function following(log: HTMLElement): Following {
  let follows = true;
  const back = button("To the end", () => {
    comes();
    // What was pressed is gone.
    focuses(log, { preventScroll: true });
  }, { class: "to-end", hidden: "" });

  /** Where it stood when it was last looked at, and where its end was. */
  let stood = { top: 0, end: 0 };
  const stands = () => {
    const end = log.scrollHeight - log.clientHeight;
    // Some browsers bounce past the end, and back.
    return { top: Math.min(log.scrollTop, end), end };
  };
  /** Where the end was as whoever scrolls began to: by the time they are there it is further on. It is there until they leave it, since a bar that is held goes back to an end that was. */
  let goal: number | undefined;
  let movedAt = 0;
  /** A hand begins to scroll, or goes on. */
  function moves(isNew = performance.now() - movedAt > STILL_MS): void {
    movedAt = performance.now();
    if (isNew || goal === undefined) goal = stands().end;
  }
  function leaves(): void {
    if (log.scrollTop <= 0) return;
    [follows, goal] = [false, undefined];
    back.hidden = false;
  }
  function comes(from?: number): void {
    [follows, goal] = [true, from];
    back.hidden = true;
    back.textContent = "To the end";
    ends();
  }
  /** Puts the last line in sight. */
  function ends(): void {
    log.scrollTop = log.scrollHeight;
    stood = stands();
  }
  /** Whether it was scrolled, and nobody looked where to yet. */
  let isScrolled = false;
  function looks(): void {
    if (!isScrolled) return;
    isScrolled = false;
    const [was, now] = [stood, stands()];
    stood = now;
    // One step up is enough to leave the end, unless it was the end that came nearer.
    if (was.top - now.top >= 1 && now.end >= was.end && (goal === undefined || now.top < goal - 2)) return leaves();
    if (follows) return;
    if (now.top > was.top) moves();
    if (now.top >= Math.min(goal ?? now.end, now.end) - 2) comes(goal);
  }
  const looksSoon = onceScrolled(looks);
  log.addEventListener("scroll", () => {
    isScrolled = true;
    looksSoon();
  });
  // A wheel and a key glide: following the end as they begin would end that before anything moved. With Control a wheel zooms.
  log.addEventListener("wheel", ({ deltaY, ctrlKey }) => {
    if (ctrlKey || deltaY === 0) return;
    if (deltaY < 0) leaves();
    else if (!follows) moves();
  }, { passive: true });
  log.addEventListener("pointerdown", () => moves(true));
  log.addEventListener("keydown", (event) => {
    if (["ArrowUp", "PageUp", "Home"].includes(event.key)) leaves();
    else if (["ArrowDown", "PageDown", " "].includes(event.key) && !follows) moves();
    else if (event.key === "End") {
      event.preventDefault();
      comes();
    }
  });

  return {
    element: el("div", { class: "following" }, log, back),
    grows() {
      looks();
      if (follows) ends();
      else back.textContent = "There is more. To the end";
    },
    shortens(run) {
      // Whoever has just left the end is not taken back to it.
      looks();
      // At the end nobody asks where anything was, unless they hold it there.
      if (follows && goal === undefined) return run();
      const high = log.scrollHeight;
      run();
      const less = high - log.scrollHeight;
      stood.top -= less;
      if (goal !== undefined) goal -= less;
    },
    comes: () => comes(),
  };
}
