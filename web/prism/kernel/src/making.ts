// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// An account that is made in the desktop app: the recovery code that its
// person keeps, and what is left for whoever stopped halfway. Each is a page
// of the app's own frame: one heading, at most one line, and the key that
// goes on. What a press does is the host's to decide, as of every page.

import { el } from "./dom.ts";
import type { FormDialog } from "./form.ts";
import type { Draws } from "./signin.ts";
import type { FromSurface, HostPage, Submission } from "./wire/surface.ts";
import { aqua } from "./yours.ts";

type Act = Extract<Submission, { page: "making" }>["act"];
/** Which of the desktop app's own pages these are, for how they are laid out: the column in the middle of the window. */
const FACE = "signin";
/** What the code is for, and how it is kept: whoever has it has the account, and a copy that is on this computer alone goes with the computer. */
const KEEP = "If you lose your passkeys, this code is the only way back. Anyone who has it can open your account, so keep it safe, and not only on this computer.";
/** What is left to whoever comes back, by how often the system asks for their passkey: each touch is said, so that the second is no sign that the first failed. */
const TOUCHES = { two: "Two touches of your passkey finish it: one for the terms, one for your name.", one: "One touch of your passkey finishes it." };

export function making<Mine extends { no: FromSurface }>(by: Draws<Mine>, mine: Mine, form: FormDialog, page: Extract<HostPage, { page: "making" }>): void {
  const { guard, sends, goes, aside } = by;
  const does = (act: Act): Submission => ({ page: "making", act });
  const key = (label: string, act: Act, look: string) => {
    const made = goes(mine, form, label, does(act));
    made.setAttribute("class", look);
    return made;
  };
  if (page.step === "code") {
    // The word that every code begins with is the first of its groups, in their letters and ink: a code that is written down without it is refused. Each group has its hyphen, as the code is spelled.
    const groups = page.code.split("-");
    const code = el("p", { class: "recovery", role: "group", "aria-label": "Recovery code" }, ...groups.map((group, nth) => el("span", {}, nth < groups.length - 1 ? `${group}-` : group)));
    // That it is saved is its person's word alone, and is asked for once more: nothing shows the code again after it.
    const saved = guard.button("I saved it", () => aside(mine, form, () => making(by, mine, form, page), "Did you save it?", "Once you press Yes, CYFR can’t show it again.", [], () => does({ saved: {} }), "Yes", "Show it"), { class: "approve wide" });
    void form.ask("Your recovery code", KEEP, [code, key("Copy", { copy: {} }, "quiet wide"), ...(page.copied ? [el("p", { class: "quiet-line", role: "status" }, "Copied.")] : []), saved], undefined, { face: FACE, callsOff: true });
    return;
  }
  void form.ask(`Finish getting @${page.name}`, TOUCHES[page.terms ? "two" : "one"], [], () => sends(mine, does({ finish: {} })), { face: FACE, sends: "Continue", closes: "Close", onward: true, above: [aqua()], below: [el("p", { class: "quiet-line" }, "Not you? ", key("Get a different @name", { rename: {} }, "plain"))] });
}
