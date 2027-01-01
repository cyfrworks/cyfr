// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A session of a program at its terminal, as its person watches it: on the
// page of the programs, and in the window that sets one up.

import { el } from "./dom.ts";
import type { Ground, Page } from "./parts.ts";
import { type Shown, type Terminal, terminal } from "./terminal.ts";

/** A session of a program as it is watched. */
export interface Watched {
  element: HTMLElement;
  terminal: Terminal;
  /** Ends the session. Resolves to whether it was, and says there why it was not. */
  ends(): Promise<boolean>;
}

/** Shows the terminal of a session, and tells `over` once that ended. */
export function watched({ kernel, asks }: Ground, page: Page, { over, ...shown }: Shown & { over(): void }): Watched {
  const { program, session } = shown;
  // Said here, beside what was pressed: the head of the page may be out of view.
  const trouble = el("p", { class: "trouble", role: "alert" });
  const does = <T>(run: () => Promise<T>) => page.does(run, undefined, (sentence) => void (trouble.textContent = sentence));
  const made = terminal(kernel, shown, {
    gives: (input) => does(() => kernel.call("program.input", { program, session, input })),
    opens: (address) => asks.open(address),
    over,
  });
  return { element: el("div", { class: "session" }, made.element, trouble), terminal: made, ends: async () => (await does(() => kernel.call("program.session", { program, act: { close: { session } } }))) !== undefined };
}
