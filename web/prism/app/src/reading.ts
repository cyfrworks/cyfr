// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A stream as a page shows it: what comes, and, where it stops before it is
// over, why, with a way to read it again.

import { button, el } from "./dom.ts";
import type { Kernel, Streams } from "./kernel.ts";

export interface Shows<Item> {
  item(item: Item): void;
  /** What was read is said anew: it is dropped. */
  reread(): void;
  /** Whether all of it has come. One that stops then has done what it was for. */
  over?(): boolean;
  /** Whether it is being read. */
  live?(is: boolean): void;
}

/** Reads `stream` until `end` is called. `element` says where it stopped, and is hidden while it goes on. */
export function reading<Name extends keyof Streams>(kernel: Kernel, stream: Name, subject: Streams[Name]["subject"], on: Shows<Streams[Name]["item"]>): { element: HTMLElement; end(): void } {
  const why = el("span", {});
  const element = el("div", { class: "acts", role: "status", hidden: "" }, why, button("Try again", () => read()));
  /** Whether what was read before is still shown: it stays until something comes in its place. */
  let stale = false;
  let stop = () => {};
  const read = () => {
    element.hidden = true;
    on.live?.(true);
    stop = kernel.follow(stream, subject, {
      item(item) {
        if (stale) on.reread();
        stale = false;
        on.item(item);
      },
      reread: () => on.reread(),
      end(_, message) {
        on.live?.(false);
        if (on.over?.()) return;
        stale = true;
        why.textContent = message ?? "What comes here has stopped.";
        element.hidden = false;
      },
    });
  };
  read();
  return { element, end: () => stop() };
}
