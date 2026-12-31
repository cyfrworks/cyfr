// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The last of what a program writes, as fast as it writes it. What has come is
// drawn once a frame, and only what is new of it is laid out: the page has its
// turns for whoever presses or scrolls something meanwhile.

import { el } from "./dom.ts";

/** How much of it is kept: a program may write for days. */
const KEPT = 200_000;
/** How much one block holds before the next line begins another. A block that is full is laid out no more. */
const BLOCK = 4_000;

/** Has `element` show the last of what is written to it, and stay at its end until its person scrolls away from there. */
export function written(element: HTMLElement): { write(text: string): void; clear(): void } {
  let blocks: { element: HTMLElement; length: number; isEnded: boolean }[] = [];
  let [waits, isAsked, isAtEnd] = ["", false, true];
  /** Where it stood when it was last looked at, and where its end was. */
  let stood = { top: 0, end: 0 };
  const stands = () => ({ top: element.scrollTop, end: element.scrollHeight - element.clientHeight });
  element.addEventListener("scroll", () => {
    const now = stands();
    // One step up is enough to leave the end, unless it was the end that came nearer.
    isAtEnd = now.end - now.top < 2 && !(now.top < stood.top && now.end >= stood.end);
    stood = now;
  });
  // A wheel and a key glide: following the end as they begin would end that before anything moved.
  const leaves = () => (isAtEnd &&= element.scrollTop <= 0);
  element.addEventListener("wheel", ({ deltaY }) => void (deltaY < 0 && leaves()), { passive: true });
  element.addEventListener("keydown", ({ key }) => void (["ArrowUp", "PageUp", "Home"].includes(key) && leaves()));

  /** Puts `text` last. A block that is full ends with a line, however long that is. */
  function adds(text: string): void {
    for (let rest = text; rest !== ""; ) {
      let last = blocks.at(-1);
      if (!last || (last.length >= BLOCK && last.isEnded)) {
        last = { element: el("span"), length: 0, isEnded: false };
        blocks.push(last);
        element.append(last.element);
      }
      const ends = rest.indexOf("\n", Math.max(0, BLOCK - last.length - 1)) + 1;
      const next = rest.slice(0, ends || rest.length);
      last.element.append(next);
      last.length += next.length;
      last.isEnded = next.endsWith("\n");
      rest = rest.slice(next.length);
    }
  }

  /** Lets go of what is past keeping, from the first. */
  function trims(): void {
    let over = blocks.reduce((all, { length }) => all + length, 0) - KEPT;
    for (let first = blocks[0]; first && over > 0; first = blocks[0]) {
      if (first.length > over) {
        first.element.textContent = (first.element.textContent ?? "").slice(over);
        first.length -= over;
        return;
      }
      over -= first.length;
      first.element.remove();
      blocks.shift();
    }
  }

  function draws(): void {
    isAsked = false;
    const text = waits;
    waits = "";
    adds(text);
    trims();
    if (!isAtEnd) return;
    element.scrollTop = element.scrollHeight;
    stood = stands();
  }

  return {
    write(text) {
      waits = (waits + text).slice(-KEPT);
      if (isAsked || waits === "") return;
      isAsked = true;
      requestAnimationFrame(draws);
    },
    clear() {
      for (const block of blocks) block.element.remove();
      [blocks, waits, isAtEnd] = [[], "", true];
    },
  };
}
