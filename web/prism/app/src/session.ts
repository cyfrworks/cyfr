// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A program at its terminal, as its person sees it and types there: on the
// page of the programs, and in the window that sets one up.

import { fromBase64, toBase64 } from "./blobs.ts";
import { el } from "./dom.ts";
import type { Ground, Page } from "./parts.ts";
import { reading } from "./reading.ts";
import { written } from "./written.ts";

/** How large a terminal is opened. */
export const SIZE = { columns: 100, rows: 30 };

/** A session of a program as it is watched. */
export interface Watched {
  element: HTMLElement;
  /** What the program wrote. */
  shown: HTMLElement;
  /** Ends the session. Resolves to whether it was, and says there why it was not. */
  ends(): Promise<boolean>;
  /** Watches no more: the session goes on. */
  leaves(): void;
}

/** Shows the terminal `session` of `program`, which its person calls `called`, and tells `over` once that ended by itself. */
export function watched({ kernel }: Ground, page: Page, { program, session, called = program, over = () => {} }: { program: string; session: string; called?: string; over?(): void }): Watched {
  const shown = el("pre", { class: "log", "aria-label": `What ${called} writes`, tabindex: "0" });
  const typed = el("input", { "aria-label": `Type to ${called}`, autocomplete: "off", autocorrect: "off", autocapitalize: "none", spellcheck: "false", placeholder: "Type a line, and press Enter" });
  let reads = new TextDecoder();
  // Said here, beside what was pressed: the head of the page may be out of view.
  const trouble = el("p", { class: "trouble", role: "alert" });
  const act = (act: object) => page.does(() => kernel.call("program.session", { program, act: act as never }), undefined, (sentence) => void (trouble.textContent = sentence));
  typed.addEventListener("keydown", (event) => {
    if (event.key !== "Enter" || event.isComposing) return;
    void act({ write: { session, base64: toBase64(new TextEncoder().encode(`${typed.value}\r`)) } });
    typed.value = "";
  });
  let begun = "";
  const log = written(shown);
  const write = (text: string) => {
    const whole = begun + text;
    // What moves the cursor, or ends a line, may come in two pieces: its beginning waits for the rest.
    begun = /(?:\u001b(?:\[[0-?]*[ -/]*|\][^\u0007\u001b]{0,4096})?|\r)$/.exec(whole)?.[0] ?? "";
    log.write(plain(whole.slice(0, whole.length - begun.length)));
  };
  let isOver = false;
  /** Whether the home says its output anew. What is shown goes as the first of that comes: of a session that is over it holds none, and says the end alone. */
  let anew = false;
  const output = reading(kernel, "this terminal", "program.output", { program, session }, {
    item(said) {
      if (anew && !("ended" in said)) {
        log.clear();
        begun = "";
        reads = new TextDecoder();
      }
      anew = false;
      if ("base64" in said) write(reads.decode(fromBase64(said.base64), { stream: true }));
      else if ("missed" in said) write(`\n[${said.missed} bytes were written too fast to show]\n`);
      else {
        write(`\n[It ended${said.ended.reason ? `: ${said.ended.reason}` : ""}]\n`);
        isOver = typed.disabled = true;
        over();
      }
    },
    reread() {
      anew = true;
    },
    over: () => isOver,
    live(is) {
      typed.disabled = !is;
    },
  });
  return {
    element: el("div", { class: "session" }, log.element, output.element, typed, trouble),
    shown,
    ends: async () => (await act({ close: { session } })) !== undefined,
    leaves: () => output.end(),
  };
}

/** What a terminal is told, without what moves its cursor and colours its letters: this shows lines, and is no terminal. */
export const plain = (text: string): string => text.replace(/\u001b(?:\[[0-?]*[ -/]*[@-~]|\][^\u0007\u001b]*(?:\u0007|\u001b\\)?|[@-Z\\-_])/g, "").replace(/\r(?!\n)/g, "\n").replace(/[\u0000-\u0008\u000b-\u001f\u007f]/g, "");
