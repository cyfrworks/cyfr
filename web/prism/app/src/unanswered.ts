// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Why a person's Aqua gave no answer, in words, and what they can do next.
// The reasons are the catalog's, and each has one entry here.

import type { Offered } from "./gen/share.ts";
import type { Unanswered } from "./gen/thread.ts";
import type { Place } from "./places.ts";
import { quoted } from "../../shared/src/names.ts";

/** Where a person does something about it: a page, or the kernel's form for a credential. */
export type Way = [label: string, to: Place | "credential"];

interface Told {
  /** What happened, and what its person can do about it. Where nothing is at fault it says all there is to say, of `who` would have answered and by which `program`, and nothing says before it that they could not. */
  says: string | ((who: string, program?: string) => string);
  /** The same for whoever does not run this CYFR, where they can do another thing about it. A chat cannot tell who reads it, and has words of its own for such a reason. */
  guest?: string | ((who: string) => string);
  way?: Way;
}

/** That nothing was lost and nothing failed, where an Aqua has no key that fits its model: none yet, or none any more since one was removed or a share of one ended. */
const KEPT = (who: string) => `Your message is in the thread. ${who} doesn’t have a key it can use for this model.`;

/** A program as its person calls it. */
const named = (program: string | undefined) => (program === undefined ? "The program it uses" : quoted(program));

const THE_CREW: Way = ["Open Your Aqua", { page: "settings", section: "aqua" }];
const PROGRAMS: Way = ["Open your programs", { page: "automation" }];

const UNANSWERED: Record<Unanswered, Told> = {
  key_missing: { says: (who) => `${KEPT(who)} Add one from the model’s provider, then ask again.`, guest: (who) => `${KEPT(who)} Add your own key, or ask someone with a key for this model to share access in Settings → Shares. Then ask again.`, way: ["Add a credential", "credential"] },
  key_elsewhere: { says: "No key fitted where this model was asked, at the address you set for it. If somebody shared a key with you, they may have ended that. Add one for that address, or undo the change on the reagent’s page under Entries.", way: ["Add a credential", "credential"] },
  key_refused: { says: "The model’s provider did not take the key. Replace it with one that works, then ask again.", way: ["Open Credentials", { page: "settings", section: "credentials" }] },
  model_unknown: { says: "The model chosen for it does not exist where it was asked for. Choose another.", way: THE_CREW },
  not_taken: { says: "Its model did not take what it was asked. Ask in fewer words or without a file, or choose another model.", way: THE_CREW },
  too_much: { says: "What it was asked, with all it has looked at, is more than its model takes at once. Ask for less at once." },
  model_unsure: { says: "It is not known whether its model was asked this: the request may have gone through. Look at the run under Automation before you ask again.", way: ["Open Automation", { page: "automation" }] },
  told_to_wait: { says: "The model’s provider asks to wait: too much was asked of it, or a plan is used up. Ask again later." },
  provider_silent: { says: "The model’s provider did not answer. Ask again in a few minutes." },
  nothing_said: { says: "Its model gave no answer that could be read. Ask again, or choose another model.", way: THE_CREW },
  reagent_missing: { says: "The reagent that asks its model is not here. Get it under Entries, or choose another.", way: ["Open Entries", { page: "entries" }] },
  reagent_off: { says: "The reagent that asks its model is switched off. Choose a version of it under Entries, then ask again.", way: ["Open Entries", { page: "entries" }] },
  program_missing: { says: "There is no program here that it can think with under the name chosen. Add that program, or choose another.", way: PROGRAMS },
  program_not_ready: { says: "The program it thinks with is not installed, does not start, or is too old to be used here. Install it or bring it up to date, or have it think with something else until then.", way: THE_CREW },
  program_installing: { says: (_who, program) => `Your message is in the thread. ${named(program)} is being installed or updated. Write again once that’s done.`, way: PROGRAMS },
  program_signed_out: { says: "The program it thinks with is not signed in. Give it a key of its provider under Programs, or have it think with something else.", way: PROGRAMS },
  program_denied: { says: "The program it thinks with asked for something nobody can allow while it answers, and went no further. Ask for it another way, or have it think with something else.", way: THE_CREW },
  folder_full: { says: "The folder of the program it thinks with is full. Give it more room under Programs, then ask again.", way: PROGRAMS },
  program_failed: { says: "The program it thinks with could not go on. Ask again. If that does not help, see how it stands under Programs.", way: PROGRAMS },
  program_unsure: { says: "It is not known whether the program it thinks with was asked this: it may have done it already. Look at what it has changed before you ask again." },
  nobody_allowed: { says: "It needed your OK and did not have it. Ask again, and answer the card that comes." },
  said_no: { says: "You said no to what it needed to ask its model. Ask again, and allow it this time." },
  run_stopped: { says: "The run that asked its model was stopped. Ask again if you like." },
  no_room: { says: "The disk of this CYFR is nearly full. Delete files that are not needed, then ask again.", way: ["Open Files", { page: "files" }] },
  nothing_runs: { says: "This CYFR cannot run anything just now. Ask again in a few minutes. If that does not help, tell whoever looks after it." },
  spent: { says: "It took as many steps as one answer may. Ask it to go on from here." },
  too_long: { says: "It took longer than one answer may. Ask it to go on, or for less at once." },
  fault: { says: "Something went wrong in this CYFR. Ask again. If that does not help, tell whoever looks after it." },
};

/**
 * That it has no key where its model is asked, at `asked`, though one is shared with its person: which, by whom where
 * `called` knows their name, and where that one goes. Said to anybody, in the place of what a missing key says: whoever
 * reads it was given a key already, and is told what stands between that and their Aqua.
 */
export function lent(asked: string, shares: readonly Offered[], called: (person: string) => string | undefined): { says: string; way: Way } {
  const [one, ...more] = shares as [Offered, ...Offered[]];
  const by = called(one.owner);
  const hosts = [...new Set(shares.flatMap(({ hosts }) => hosts))].join(", ");
  const theirs = more.length > 0 ? `What is shared with you (${shares.map(({ name }) => quoted(name)).join(", ")}) is for ${hosts}.` : `${quoted(one.name)}, which ${by === undefined ? "is shared" : `${by} shares`} with you, is for ${hosts}.`;
  return { says: `It has no key for ${asked}, where its model is asked. ${theirs} Choose a model at that address under Your Aqua, or get a key for ${asked}.`, way: THE_CREW };
}

/** Why `who` gave no answer, said to who reads it: `runs` where they run this CYFR. It is of `program` where that is being installed. It is `whole` where nothing is at fault: nothing is said before it. */
export const unanswered = (why: Unanswered, runs: boolean, who: string, program?: string): { says: string; way?: Way; whole?: true } => {
  const { says, guest, way } = UNANSWERED[why];
  const said = runs ? says : (guest ?? says);
  return typeof said === "string" ? { says: said, ...(way && { way }) } : { says: said(who, program), whole: true, ...(way && { way }) };
};
