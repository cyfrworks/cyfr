// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The desktop app's system surface over a host that a test speaks for, by
// the vectors the real one is held to (contracts/vectors/system_port.json).

import { readFileSync } from "node:fs";

import { GUARD_MS, Guard } from "../src/guard.ts";
import { surface } from "../src/surface.ts";
import type { HomeFace, ToSurface } from "../src/wire/surface.ts";
import { type FakeElement, type Json, fakeDocument, hand, settle as now, watchedBy } from "./fakes.ts";

export const vectors: Json = JSON.parse(readFileSync(new URL("../../../../contracts/vectors/system_port.json", import.meta.url), "utf8"));
export const [alice, bob] = vectors.homes as [HomeFace, HomeFace];

/** Once what a step set going is over, also that a form its person is done with is said to be: that is a moment later, since another may follow it at once. */
export const settle = async () => {
  await now();
  await new Promise((resolve) => setTimeout(resolve));
};

/** The surface over a host that hears what is answered and says what a test has it say, `ms` apart. */
export function surfaced(answers: (answer: Json) => void = () => {}) {
  const document = fakeDocument();
  let now = 0;
  const guard = new Guard(() => now);
  const page = document.createElement("window");
  const window = watchedBy(page);
  guard.watch(window);
  const answered: Json[] = [];
  /** Under which arming each of them was said. */
  const arms: number[] = [];
  const { tell, looks } = surface(guard, ({ token, arm }, answer) => void (arms.push(arm), answered.push({ ...answer, token }), answers({ ...answer, token })));
  const [card] = document.body.elements as [FakeElement];
  let seen = card;
  /** The form that stands there, or the last that did. */
  const form = () => (seen = document.body.elements.find((made) => made !== card) ?? seen);
  let last = 0;
  const showing = (home: HomeFace | null) => ({ token: `t${++last}`, seq: last, home });
  const armed = new Map<string, number>();
  /** What the host says, and each time that it takes an answer with the next number for that. */
  const says = (message: Json) => {
    if (message.t !== "arm") return tell(message as ToSurface);
    const nth = message.nth ?? (armed.get(message.token) ?? 0) + 1;
    armed.set(message.token, nth);
    tell({ ...message, nth } as ToSurface);
  };
  const wait = (ms: number) => void (now += ms);
  const dialogs = () => [...new Set([card, form()])];
  return {
    document, answered, arms, form, card, guard, page, window, wait, looks,
    says,
    /** Presents something, and has the host's guard and the page's own be over. */
    shows(message: Json, home: HomeFace | null = alice): string {
      const its = showing(home);
      tell({ ...message, showing: its } as ToSurface);
      wait(GUARD_MS);
      says({ t: "arm", token: its.token });
      return its.token;
    },
    hand: hand(page),
    button: (label: string) => dialogs().flatMap((dialog) => dialog.querySelectorAll("button")).find((made) => made.textContent === label) as FakeElement,
    labels: () => dialogs().filter(({ open }) => open).flatMap((dialog) => dialog.querySelectorAll("button")).map((made) => made.textContent),
  };
}
