// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a page shows by who its person is: an administrator's things for only
// as long as the home says that they are one. What it said before counts for
// nothing. Where it does not say, or refuses one of those things as it would
// anybody else, all of it goes from the page.

import { type Child, button, el } from "../dom.ts";
import type { Page, Ground } from "../parts.ts";
import type { Me } from "../people.ts";
import { why } from "../thread.ts";

/** What is drawn for somebody, and what reads it again where it can be read again in its place. */
export interface Drawn {
  parts: Child[];
  again?(): Promise<unknown>;
}

/** What a home says of a thing that is not for whoever asks: that it is not there. */
const NOT_THEIRS = "not_found";

/** What `draws` makes for whoever the home says its person is: `known` as the page is opened, and asked anew by `again`, after a change or a refusal. */
export function viewed({ people }: Ground, page: Page, known: Promise<Me>, draws: (me: Me) => Drawn | undefined): { element: HTMLElement; again(): Promise<void> } {
  const element = el("div", { class: "setting-panels" });
  let drawn: Drawn | undefined;
  let reading = 0;
  /** A refusal had it asked anew, and nothing was read since: another is not answered by asking once more. */
  let isDoubted = false;
  const clears = (...parts: Child[]) => {
    drawn = undefined;
    element.replaceChildren(...parts.filter((part) => part !== undefined && part !== false));
  };
  const unknown = (sentence: string) => clears(
    el("p", { class: "trouble", role: "alert" }, sentence),
    el("div", {}, button("Try again", () => {
      isDoubted = false;
      void read(people.know());
    })),
  );
  const read = async (asked: Promise<Me>) => {
    const mine = ++reading;
    let me: Me;
    try {
      me = await asked;
    } catch (error) {
      if (mine === reading) unknown(why(error, "How you stand here could not be read."));
      return;
    }
    if (mine !== reading) return;
    if (drawn?.again && me.administrator) {
      await drawn.again();
      if (mine === reading) isDoubted = false;
      return;
    }
    const next = draws(me);
    clears(...(next?.parts ?? []));
    drawn = next;
  };
  page.refused = ({ refusal }) => {
    if (refusal.reason !== NOT_THEIRS || drawn === undefined) return false;
    if (isDoubted) unknown("Your CYFR did not say what you may see here.");
    else {
      isDoubted = true;
      clears();
      void read(people.know());
    }
    return true;
  };
  void read(known);
  return { element, again: () => read(people.know()) };
}
