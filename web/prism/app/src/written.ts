// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The last of what a program writes, as fast as it writes it. What has come is
// drawn once a frame, and only what is new of it is laid out: the page has its
// turns for whoever presses or scrolls something meanwhile.

import { button, el, focuses, onceScrolled } from "./dom.ts";

/** How much of it is kept: a program may write for days. */
const KEPT = 200_000;
/** How much one block holds before the next line begins another. A block that is full is laid out no more. */
const BLOCK = 4_000;

/** How long nothing moves before the next scroll is one of its own. */
const STILL_MS = 300;

/**
 * Has `log` show the last of what is written to it. It follows the end until its person scrolls away from there, and
 * again once they are back, or press what stands over its lower edge meanwhile. `element` is the log with that.
 */
export function written(log: HTMLElement): { element: HTMLElement; write(text: string): void; clear(): void } {
  let blocks: { element: HTMLElement; length: number; isEnded: boolean }[] = [];
  let [waits, isAsked, follows] = ["", false, true];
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

  /** Puts `text` last. A block that is full ends with a line, however long that is. */
  function adds(text: string): void {
    for (let rest = text; rest !== ""; ) {
      let last = blocks.at(-1);
      if (!last || (last.length >= BLOCK && last.isEnded)) {
        last = { element: el("span"), length: 0, isEnded: false };
        blocks.push(last);
        log.append(last.element);
      }
      const ends = rest.indexOf("\n", Math.max(0, BLOCK - last.length - 1)) + 1;
      const next = rest.slice(0, ends || rest.length);
      last.element.append(next);
      last.length += next.length;
      last.isEnded = next.endsWith("\n");
      rest = rest.slice(next.length);
    }
  }

  /** Lets go of what is past keeping, from the first. Where its person reads on above the end, the browser keeps what they read in its place, and so are the places kept here. */
  function trims(): void {
    let over = blocks.reduce((all, { length }) => all + length, 0) - KEPT;
    if (over <= 0) return;
    // At the end nobody asks where anything was, unless they hold it there.
    const isNeeded = !follows || goal !== undefined;
    const high = isNeeded ? log.scrollHeight : 0;
    for (let first = blocks[0]; first && over > 0; first = blocks[0]) {
      if (first.length > over) {
        first.element.textContent = (first.element.textContent ?? "").slice(over);
        first.length -= over;
        break;
      }
      over -= first.length;
      first.element.remove();
      blocks.shift();
    }
    if (!isNeeded) return;
    const less = high - log.scrollHeight;
    stood.top -= less;
    if (goal !== undefined) goal -= less;
  }

  function draws(): void {
    isAsked = false;
    // Whoever has just left the end is not taken back to it.
    looks();
    const text = waits;
    waits = "";
    adds(text);
    trims();
    if (follows) ends();
    else back.textContent = "There is more. To the end";
  }

  return {
    element: el("div", { class: "written" }, log, back),
    write(text) {
      waits = (waits + text).slice(-KEPT);
      if (isAsked || waits === "") return;
      isAsked = true;
      requestAnimationFrame(draws);
    },
    clear() {
      for (const block of blocks) block.element.remove();
      [blocks, waits] = [[], ""];
      comes();
    },
  };
}
