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
  /** Its program did not answer as it stands: whatever that said of itself before may be so no more. */
  ofProgram?: true;
}

/** What whoever reads that this CYFR itself is at fault does about it: whoever administers it looks at it, and anybody else tells them. */
export const toldTo = (administrator: boolean): string => (administrator ? "run cyfr access status on the computer CYFR runs on" : "tell an administrator");
/** That nothing was lost and nothing failed, where an Aqua has no key that fits its model: none yet, or none any more since one was removed or a share of one ended. */
const KEPT = (who: string) => `Your message is in the thread. ${who} doesn’t have a key for this model.`;

const named = (program = "The program") => program;

const THE_CREW: Way = ["Open Your Aqua", { page: "settings", section: "aqua" }];
const PROGRAMS: Way = ["Open Programs", { page: "settings", section: "programs" }];

const SET_UP: Way = ["Set up your Aqua", { page: "settings", section: "aqua", sets: true }];

const UNANSWERED: Record<Unanswered, Told> = {
  nobody: { says: () => "Your Aqua isn’t set up yet. Set it up under Settings → Your Aqua. Your message is kept, and is answered then.", way: SET_UP },
  not_begun: { says: () => "This isn’t answered yet: something it needs to start couldn’t be read. Your message is kept. Ask in another thread for now, and if that doesn’t help, tell an administrator of this CYFR." },
  key_missing: { says: (who) => `${KEPT(who)} Connect a program or a key, then ask again.`, guest: (who) => `${KEPT(who)} Connect a program or a key of your own, or ask someone with a key for this model to share access in Settings → Shares. Then ask again.`, way: SET_UP },
  key_elsewhere: { says: "No key fits the address you set for this model. If someone shared a key with you, they may have stopped. Add a key for that address, or undo the change on the reagent’s page under Entries.", way: ["Add a credential", "credential"] },
  key_refused: { says: "The model’s provider didn’t accept the key. Check it under Settings → Credentials, or ask the person who shared it with you to check it. Then ask again.", way: ["Open Credentials", { page: "settings", section: "credentials" }] },
  model_unknown: { says: "The model doesn’t exist at the provider. Choose another under Settings → Your Aqua.", way: THE_CREW },
  not_taken: { says: "The model didn’t accept the request. Ask in fewer words or without a file, or choose another model under Settings → Your Aqua.", way: THE_CREW },
  too_much: { says: "Your request, with everything that was read for it, is more than the model takes at once. Ask for less at once." },
  model_unsure: { says: "It isn’t known whether the request reached the model. Look at the run under Automation before you ask again.", way: ["Open Automation", { page: "automation" }] },
  told_to_wait: { says: "The model’s provider says to wait: it was asked too much, or a plan is used up. Ask again later." },
  provider_silent: { says: "The model’s provider didn’t answer. Ask again in a few minutes." },
  nothing_said: { says: "The model gave no answer that could be read. Ask again, or choose another model under Settings → Your Aqua.", way: THE_CREW },
  reagent_missing: { says: "The reagent that asks the model isn’t on this CYFR. Get it under Entries, or choose another.", way: ["Open Entries", { page: "entries" }] },
  reagent_off: { says: "The reagent that asks the model is switched off. Choose a version of it under Entries, then ask again.", way: ["Open Entries", { page: "entries" }] },
  reagent_unusable: { says: "This CYFR can’t use the chosen version of the reagent that asks the model any more. Choose another version of it under Entries, then ask again.", way: ["Open Entries", { page: "entries" }] },
  program_missing: { says: "There is no program with the chosen name. Add it under Settings → Programs, or choose another under Settings → Your Aqua.", way: PROGRAMS },
  program_not_ready: { says: "The program isn’t installed, doesn’t start, or is too old. Install or update it under Settings → Programs, or choose a model or another program under Settings → Your Aqua until then.", way: PROGRAMS, ofProgram: true },
  program_installing: { says: (_who, program) => `Your message is in the thread. ${named(program)} is being installed or updated. Write again once that’s done.`, way: PROGRAMS, ofProgram: true },
  program_signed_out: { says: "The program isn’t signed in. Sign in to it under Settings → Programs, or choose a model or another program under Settings → Your Aqua.", way: PROGRAMS, ofProgram: true },
  program_denied: { says: "The program asked for something that can’t be allowed while it answers, and stopped. Ask another way, or choose a model or another program under Settings → Your Aqua.", way: THE_CREW },
  folder_full: { says: "The program’s folder is full. Give it more room under Settings → Programs, then ask again.", way: PROGRAMS },
  program_failed: { says: "The program couldn’t continue. Ask again. If that doesn’t help, check it under Settings → Programs.", way: PROGRAMS, ofProgram: true },
  program_unsure: { says: "It isn’t known whether the request reached the program, which may have done it already. Look at what changed before you ask again." },
  nobody_allowed: { says: "A card needed your answer and didn’t get one. Ask again, and answer the card." },
  said_no: { says: "You said no to what was needed to ask the model. Ask again, and allow it this time." },
  run_stopped: { says: "The run that asked the model was stopped. Ask again if you like." },
  no_room: { says: "This CYFR’s disk is nearly full. Delete files you don’t need, then ask again. If that isn’t enough, an administrator has to free space on the computer it runs on.", way: ["Open Files", { page: "files" }] },
  nothing_runs: { says: `This CYFR can’t run anything right now. Ask again in a few minutes. If that doesn’t help, ${toldTo(true)}.`, guest: `This CYFR can’t run anything right now. Ask again in a few minutes. If that doesn’t help, ${toldTo(false)}.` },
  spent: { says: "This answer used all the steps one answer allows. Ask to continue." },
  too_long: { says: "This answer took longer than one answer allows. Ask to continue, or ask for less at once." },
  fault: { says: `Something went wrong in this CYFR. Check what changed before you ask again. If it happens again, ${toldTo(true)}.`, guest: `Something went wrong in this CYFR. Check what changed before you ask again. If it happens again, ${toldTo(false)}.` },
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
  return { says: `There is no key for ${asked}, the address of the model. ${theirs} Choose a model at that address under Your Aqua, or get a key for ${asked}.`, way: THE_CREW };
}

/** Whether a turn that failed for `why` says that its program stands in another way than it may have said before. */
export const isOfProgram = (why: Unanswered): boolean => UNANSWERED[why].ofProgram === true;

/** Why `who` gave no answer, said to who reads it: `runs` where they run this CYFR. It is of `program`, as that is called in a sentence, where that is being installed. It is `whole` where nothing is at fault: nothing is said before it. */
export const unanswered = (why: Unanswered, runs: boolean, who: string, program?: string): { says: string; way?: Way; whole?: true } => {
  const { says, guest, way } = UNANSWERED[why];
  const said = runs ? says : (guest ?? says);
  return typeof said === "string" ? { says: said, ...(way && { way }) } : { says: said(who, program), whole: true, ...(way && { way }) };
};

/** Why a program did not answer, where the `home` has words of its own for what kept it from that. */
export const inHomesWords = (home: string): { says: string; way: Way } => ({ says: `${home} If asking again doesn’t help, check the program under Settings → Programs.`, way: PROGRAMS });
