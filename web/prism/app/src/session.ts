// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A session of a program at its terminal, as its person watches it: on the
// page of the programs, and in the window that sets one up.

import { el } from "./dom.ts";
import type { Ground, Page } from "./parts.ts";
import { standingsOf } from "./standings.ts";
import { type Shown, type Terminal, terminal } from "./terminal.ts";

/** A session of a program as it is watched. */
export interface Watched {
  element: HTMLElement;
  terminal: Terminal;
  /** Ends the session. Resolves to whether it was, and says there why it was not. */
  ends(): Promise<boolean>;
}

type Does = <Made>(run: () => Promise<Made>) => Promise<Made | undefined>;
/** Ends `session` of `program`, whoever watches it, as `does` has it done. Resolves to whether it was. */
export async function closes({ kernel }: Pick<Ground, "kernel">, does: Does, program: string, session: string): Promise<boolean> {
  const isDone = (await does(() => kernel.call("program.session", { program, act: { close: { session } } }))) !== undefined;
  if (isDone) void standingsOf(kernel).ended(program, session);
  return isDone;
}

/** Shows the terminal of a session, and tells `over` once that ended, with when its program was `asked` how it stands since. */
export function watched(ground: Ground, page: Page, { over, ...shown }: Shown & { over(asked: Promise<void>): void }): Watched {
  const { kernel, asks } = ground;
  const { program, session } = shown;
  // Said here, beside what was pressed: the head of the page may be out of view.
  const trouble = el("p", { class: "trouble", role: "alert" });
  const does: Does = (run) => page.does(run, undefined, (sentence) => void (trouble.textContent = sentence));
  const made = terminal(kernel, shown, {
    gives: (input) => does(() => kernel.call("program.input", { program, session, input })),
    opens: (address) => asks.open(address),
    over: () => over(standingsOf(kernel).ended(program, session)),
  });
  return { element: el("div", { class: "session" }, made.element, trouble), terminal: made, ends: () => closes(ground, does, program, session) };
}
