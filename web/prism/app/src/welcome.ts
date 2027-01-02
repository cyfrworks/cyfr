// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The first page of whoever sets a CYFR up: a greeting, and the one thing to
// do first. What else there is to run here is in the settings.

import { aquaFace } from "../../shared/src/aqua.ts";
import { KNOWN } from "../../shared/src/setups.ts";
import { TAGLINE } from "../../shared/src/tagline.ts";
import { el } from "./dom.ts";
import type { People } from "./people.ts";

/** The program that answers by free models of its own, by its maker's name: the way for whoever has neither a plan nor a key. */
export const FREE = KNOWN.find(({ isFree }) => isFree)?.title ?? "";
/** That this way to an Aqua that answers costs nothing and asks for no account. */
export const FREE_WAY = `${FREE} is free and needs no account`;
/** What their Aqua lacks before it has anything to answer by. */
export const UNSET = `Connect a program or an API key so your Aqua can reply. ${FREE_WAY}.`;

/** Greets its person by the name that everyone here reads, once the home has one. */
export function greeting(people: People): HTMLElement {
  const greets = el("h2", {});
  people.says(greets, () => void (greets.textContent = people.mine === undefined ? "Welcome." : `Welcome, ${people.mine}.`));
  return greets;
}

/** `stands` says how it is with their Aqua, `ways` lead on from there, and `trouble` says what one of them could not do. */
export const welcome = (people: People, stands: HTMLElement, trouble: HTMLElement, ...ways: HTMLElement[]): HTMLElement =>
  el("div", { class: "first welcome" }, aquaFace(), greeting(people), el("p", {}, TAGLINE), stands, el("div", { class: "acts" }, ...ways), trouble);
