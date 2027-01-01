// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The first page of whoever sets a CYFR up: a greeting, and the one thing to
// do first. What else there is to run here is in the settings.

import { aquaFace } from "../../shared/src/aqua.ts";
import { el } from "./dom.ts";

/** What their Aqua lacks before it has a key. */
export const KEYLESS = "Add a model key so your Aqua can reply, or choose another model under Your Aqua.";

/** `stands` says how it is with their Aqua, and `ways` lead on from there. */
export const welcome = (stands: HTMLElement, ...ways: HTMLElement[]): HTMLElement =>
  el("div", { class: "first welcome" },
    aquaFace(),
    el("p", {}, "Dear Alchemist…"),
    el("h2", {}, "Welcome to CYFR,", el("br"), "your secure personal foundry."),
    stands,
    el("div", { class: "acts" }, ...ways),
  );
