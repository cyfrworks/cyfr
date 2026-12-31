// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// How whoever sets a CYFR up is greeted, at the head of their first page.

import { aquaFace } from "../../shared/src/aqua.ts";
import { el } from "./dom.ts";

export const welcome = (): HTMLElement =>
  el("header", { class: "welcome" }, aquaFace("welcome-face"), el("p", {}, "Dear Alchemist…"), el("h2", {}, "Welcome to CYFR,", el("br"), "your secure personal foundry."));
