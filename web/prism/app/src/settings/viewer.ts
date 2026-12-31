// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a page shows by who its person is: an administrator's things for only
// as long as the home says that they are one. What it said before counts for
// nothing. Where it does not say, or refuses one of those things as it would
// anybody else, all of it goes from the page.

import { type Child, button, el } from "../dom.ts";
import type { Page } from "../parts.ts";
import type { Me, People } from "../people.ts";
import { why } from "../thread.ts";

/** What is drawn for somebody, and what reads it again where it can be read again in its place. */
export interface Drawn {
  parts: Child[];
  again?(): Promise<unknown>;
}

/** What a home says of a thing that is not for whoever asks: that it is not there. */
const NOT_THEIRS = "not_found";

/** Who the settings that are open are for, as the home last said it. Whatever goes by that goes by this one: the page, and the way to the others beside it. */
export class Viewer {
  /** What the home said as they were opened. */
  readonly first: Promise<Me>;
  readonly #people: People;
  readonly #heeds: ((me: Me | undefined) => void)[] = [];
  #asked = 0;

  constructor(people: People) {
    this.#people = people;
    this.first = this.ask();
  }

  /** Asks the home who it is by now. Whoever `heeds` is told what it says, or that it does not. */
  ask(): Promise<Me> {
    const mine = ++this.#asked;
    const said = this.#people.know();
    const tell = (me?: Me) => {
      if (mine === this.#asked) this.#tell(me);
    };
    said.then(tell, () => tell());
    return said;
  }

  /** The home refused what it had said is theirs: until it says so again, it is not known who they are. */
  refused(): void {
    this.#asked++;
    this.#tell(undefined);
  }

  heeds(tell: (me: Me | undefined) => void): void {
    this.#heeds.push(tell);
  }

  #tell(me: Me | undefined): void {
    for (const tell of this.#heeds) tell(me);
  }
}

/** What `draws` makes for the `viewer`: as the page is opened, and asked anew by `again`, after a change or a refusal. */
export function viewed(page: Page, viewer: Viewer, draws: (me: Me) => Drawn | undefined): { element: HTMLElement; again(): Promise<void> } {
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
      void read(viewer.ask());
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
    viewer.refused();
    if (isDoubted) unknown("Your CYFR did not say what you may see here.");
    else {
      isDoubted = true;
      clears();
      void read(viewer.ask());
    }
    return true;
  };
  void read(viewer.first);
  return { element, again: () => read(viewer.ask()) };
}
