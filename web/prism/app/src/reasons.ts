// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a person is told where something ended for a reason of a closed set:
// why, and what they can do about it.

import type { Why } from "./gen/build.ts";

/** Why a build made no version. */
export const BUILT_NOTHING: Record<Why, string> = {
  failed: "The source does not build. Its log says why: mend it, and build again.",
  reagent_invalid: "What it made is no component. Look whether src/lib.rs exports its world, as the example does, and build again.",
  reagent_feature_refused: "It uses something of WebAssembly that CYFR does not run. A library in Cargo.toml may ask for that: build without it.",
  reagent_import_refused: "It reaches for something CYFR does not offer a reagent, such as a socket or the disk. Use what cyfr:host offers instead, and build again.",
  wit_invalid: "Its WIT cannot be read. Look at the files under wit/, and build again.",
  wit_mismatch: "It does something else than its WIT says. Bring src/lib.rs and wit/world.wit into line, and build again.",
  tincture_invalid: "It does not hold the page it opens with. Name that page in cyfr-manifest.json, and build again.",
  scroll_empty: "It holds nothing a program reads. Add a SKILL.md, and build again.",
  scroll_path_invalid: "One of its files has too long or too deep a path. Give it a shorter one, and build again.",
  scroll_name_reserved: "It has a file .cyfr-pack.json, a name that CYFR keeps. Call it something else, and build again.",
  entry_too_large: "What it made is too large. Leave out what it does not need, and build again.",
  version_immutable: "This version is stored already, and it is not this one. Raise the version in cyfr-manifest.json, and build again.",
  library_invalid: "Something that was to be built in is not here any more. Get it again, or build without it.",
  storage_depleted: "This CYFR is almost out of disk space, and has no room for what it made. Build again once there is room.",
  storage_quota_reached: "There is no room left in your storage for what it made. Remove something you do not need, and build again.",
  capacity: "The builder is busy. Build again in a while.",
  timeout: "It took longer than a build may. Make it smaller or build less into it, and build again.",
  memory: "It needed more memory than a build may use. Make it smaller or build less into it, and build again.",
  no_memory: "The builder is short of memory just now. Build again in a while.",
  unavailable: "This CYFR has nothing to build it with just now. Whoever runs it can see to its Locus. Then build again.",
  unauthorized: "The builder does not take orders of this CYFR. Whoever runs it can see to its Locus.",
  malformed: "The builder does not understand this CYFR. Whoever runs it can bring both to the same release.",
  protocol_mismatch: "The builder is of another release than this CYFR. Whoever runs it can bring both to the same one.",
  output_invalid: "The builder answered something it was not asked for. Build again, and if it stays so, tell whoever runs this CYFR.",
  abandoned: "It was given up before it ended. Build again.",
  other: "It made no version. Its log may say why. Build again once you looked.",
};
