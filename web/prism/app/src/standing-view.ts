// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// How a program stands and what is next about it, as a row of any page has it.

import { button, el, focuses } from "./dom.ts";
import type { Program } from "./gen/program.ts";
import { type Ground, pill } from "./parts.ts";
import { type Act, nextOf, says } from "./standing.ts";
import type { Standings } from "./standings.ts";

/** A program's state and its next step as they stand in a row, drawn anew as they change. `does` is what the step does. */
export function stand(standings: Standings, program: Program, isUsed: () => boolean, does: (act: Act) => unknown): { state: HTMLElement; version: HTMLElement; next: HTMLElement; why: HTMLElement; draws(): void } {
  const state = el("div", { role: "status" });
  const version = el("div", {});
  const next = el("span", { class: "next-step" });
  const why = el("p", { class: "row-says quiet", role: "status", hidden: "" });
  let [drawn, pressed]: [string, HTMLButtonElement | undefined] = ["", undefined];
  const draws = () => {
    const is = standings.of(program);
    // What came of the last install is said first: its person waits for that.
    const now = is && { ...says(is, program), version: is.version, why: is.came?.says ?? is.why };
    // What is there already stays, with whatever is pointed at in it.
    if (JSON.stringify(now) !== drawn) {
      drawn = JSON.stringify(now);
      state.replaceChildren(...(now ? [pill(now.word, now.tone)] : []));
      version.textContent = now?.version ? `Version ${now.version}` : "";
      why.textContent = now?.why ?? "";
      why.hidden = !now?.why;
    }
    // While it is asked the button stays that stood there, and takes no press.
    if ((is?.isAsked || is?.state === "installing") && pressed) return void (pressed.disabled = true);
    const step = is && !is.isAsked ? nextOf(is, program, isUsed()) : undefined;
    if (step && pressed?.textContent === step.says) return void (pressed.disabled = false);
    const isAt = pressed !== undefined && document.activeElement === pressed;
    pressed = step && button(step.says, () => does(step.act));
    next.replaceChildren(...(pressed ? [pressed] : []));
    if (isAt) focuses(pressed);
  };
  draws();
  return { state, version, next, why, draws };
}

/** Why nothing of a program can be done here now. */
export const AWAY = "This CYFR can’t run programs right now. Try again in a few minutes.";
/** Says once, at the top of a page of programs, that none runs here now, for as long as that is so. `tries` asks them again, where the page has no other way to. */
export function away({ people }: Ground, standings: Standings, tries?: () => unknown): { element: HTMLElement; draws(): void } {
  const tell = people.me?.administrator ? ["run ", el("code", {}, "cyfr access status"), " on the computer CYFR runs on."] : ["tell an administrator."];
  const element = el("div", { class: "handed", role: "status", hidden: "" });
  const draws = () => {
    if (element.hidden === !standings.isAway) return;
    element.hidden = !standings.isAway;
    element.replaceChildren(...(standings.isAway ? [el("p", { class: "trouble" }, `${AWAY} If that doesn’t help, `, ...tell), ...(tries ? [el("div", { class: "acts" }, button("Refresh", tries))] : [])] : []));
  };
  draws();
  return { element, draws };
}
