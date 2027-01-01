// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A stream as a page shows it: what comes, and, where it stops before it is
// over, why, with a way to read it again.

import type { Streams } from "./catalog.ts";
import { button, el } from "./dom.ts";
import type { Kernel } from "./kernel.ts";
import { stopped } from "./stopped.ts";

export interface Shows<Item> {
  item(item: Item): void;
  /** What was read is said anew: it is dropped. */
  reread(): void;
  /** Whether all of it has come. One that stops then has done what it was for. */
  over?(): boolean;
  /** Its person has it read again where it stopped: what was read before is shown until something comes in its place. */
  retried?(): void;
  /** Whether it is being read. */
  live?(is: boolean): void;
}

/** Reads `stream`, which a person knows as `what`, until `end` is called, and from its beginning each time `again` is. `element` says why it stopped, and is empty while it goes on. */
export function reading<Name extends keyof Streams>(kernel: Pick<Kernel, "follow">, what: string, stream: Name, subject: Streams[Name]["subject"], on: Shows<Streams[Name]["item"]>): { element: HTMLElement; again(): void; end(): void } {
  const element = el("div", { class: "acts", role: "status" });
  /** Whether what was read before is still shown: it stays until something comes in its place. */
  let stale = false;
  let stop = () => {};
  /** The page that it is read for is gone: nothing is read for it again, whatever still comes. */
  let isOver = false;
  const read = () => {
    element.replaceChildren();
    on.live?.(true);
    stop = kernel.follow(stream, subject, {
      item(item) {
        if (stale) on.reread();
        stale = false;
        on.item(item);
      },
      reread: () => on.reread(),
      end(reason, message) {
        on.live?.(false);
        if (on.over?.()) return;
        stale = true;
        element.replaceChildren(stopped(reason, what, message), button("Try again", () => (read(), on.retried?.())));
      },
    });
  };
  read();
  return {
    element,
    again() {
      if (isOver) return;
      stop();
      stale = false;
      on.reread();
      read();
    },
    end() {
      isOver = true;
      stop();
    },
  };
}
