// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// How a person's Prism looks to them: its theme, and how a thread is shown.

import type { Kept } from "../appearance.ts";
import { button, el } from "../dom.ts";
import { type Ground, type Page, part } from "../parts.ts";
import { LENSES, THEMES, type Theme } from "../themes.ts";

/** What is said of how the appearance is kept. While it is only being read or written, nothing is. */
const KEPT: Record<Kept, string> = {
  unread: "",
  current: "",
  saving: "",
  saved: "Saved to your CYFR",
  away: "Your CYFR is out of reach. Your choice shows here and is saved once it is back.",
  unread_error: "Your saved appearance could not be read. What you choose still shows here.",
  unsaved_error: "Your choice shows here, and could not be saved to your CYFR.",
};

/** A small Prism in a theme: the strip, a message and its answer, a note and a box on the board, and the theme's accent. */
const sample = (theme: Theme): HTMLElement =>
  el(
    "span",
    { class: "look-sample", "data-theme": theme.id, "aria-hidden": "true" },
    el("span", { class: "look-strip" }, el("span", { class: "look-here" }), el("span"), el("span")),
    el("span", { class: "look-talk" }, el("span", { class: "look-heading" }, "Today"), el("span", { class: "look-mine" }, "Plan the trip"), el("span", { class: "look-theirs" }, "Three stops, two nights."), el("span", { class: "look-send" }, "Send")),
    el("span", { class: "look-board" }, el("span", { class: "look-note" }, "Pack light"), el("span", { class: "look-box" }, "Route"), el("span", { class: "look-accent" })),
  );

export function appearance({ appearance }: Ground, page: Page): () => void {
  page.shows = true;
  const kept = el("p", { class: "look-kept quiet", role: "status" });
  const themes = THEMES.map((theme) => {
    const choice = button("", () => appearance.setTheme(theme.id), { class: "look" });
    choice.append(sample(theme), el("span", { class: "look-name" }, theme.name), el("span", { class: "look-tagline" }, theme.tagline));
    return { id: theme.id, choice };
  });
  const lenses = LENSES.map((lens) => {
    const choice = button("", () => appearance.setLens(lens.id), { class: "look look-view" });
    choice.append(el("span", { class: `look-scene look-${lens.id}`, "aria-hidden": "true" }), el("span", { class: "look-name" }, `${lens.name} (${lens.kind})`), el("span", { class: "look-tagline" }, lens.tagline));
    return { id: lens.id, choice };
  });
  const shows = () => {
    const { theme, lens } = appearance.get();
    for (const { id, choice } of themes) choice.setAttribute("aria-pressed", String(id === theme));
    for (const { id, choice } of lenses) choice.setAttribute("aria-pressed", String(id === lens));
    kept.textContent = KEPT[appearance.kept];
    kept.setAttribute("data-kept", appearance.kept);
  };
  shows();
  page.add(
    kept,
    part("Theme", el("div", { class: "looks", role: "group", "aria-label": "Theme" }, ...themes.map(({ choice }) => choice))),
    part("Thread view", el("p", { class: "quiet" }, "The same thread, shown as a board or as a place you walk through."), el("div", { class: "looks", role: "group", "aria-label": "Thread view" }, ...lenses.map(({ choice }) => choice))),
  );
  // Another device of theirs may have changed it since.
  const end = appearance.subscribe(shows);
  appearance.again();
  return end;
}
