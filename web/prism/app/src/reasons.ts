// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a person is told where something ended for a reason of a closed set:
// why, and what they can do about it.

import type { Why } from "./gen/build.ts";

/** Why a build made no version. */
export const BUILT_NOTHING: Record<Why, string> = {
  failed: "The source doesn’t build. Its log says why: fix it, and build again.",
  reagent_invalid: "What it made is not a component. Check that src/lib.rs exports its world, as the example does, and build again.",
  reagent_feature_refused: "It uses a WebAssembly feature that CYFR doesn’t run. A library in Cargo.toml may need it: build without that library.",
  reagent_import_refused: "It uses something CYFR doesn’t give a reagent, such as a socket or the disk. Use what cyfr:host offers instead, and build again.",
  wit_invalid: "Its WIT couldn’t be read. Check the files under wit/, and build again.",
  wit_mismatch: "It doesn’t match its WIT. Make src/lib.rs and wit/world.wit agree, and build again.",
  tincture_invalid: "The page it opens with is missing. Name a page it has in cyfr-manifest.json, and build again.",
  scroll_empty: "It has nothing a program reads. Add a SKILL.md, and build again.",
  scroll_path_invalid: "One of its files has a path that is too long or too deep. Shorten it, and build again.",
  scroll_name_reserved: "It has a file named .cyfr-pack.json, a name CYFR keeps for itself. Rename it, and build again.",
  entry_too_large: "What it made is too large. Leave out what it doesn’t need, and build again.",
  version_immutable: "This version already exists, and it is different. Raise the version in cyfr-manifest.json, and build again.",
  library_invalid: "Something it builds in is no longer here. Get it again, or build without it.",
  storage_depleted: "This CYFR is almost out of disk space. Build again once there is room.",
  storage_quota_reached: "Your storage is full. Remove something you don’t need, and build again.",
  capacity: "The builder is busy. Build again in a while.",
  timeout: "The build took too long. Make it smaller or build less into it, and build again.",
  memory: "The build needed too much memory. Make it smaller or build less into it, and build again.",
  no_memory: "The builder is short of memory right now. Build again in a while.",
  unavailable: "This CYFR can’t build right now. Ask an administrator to check the builder, then build again.",
  unauthorized: "The builder refused this CYFR. Ask an administrator to check the builder.",
  malformed: "The builder and this CYFR don’t understand each other. Ask an administrator to bring both to the same release.",
  protocol_mismatch: "The builder is on a different release than this CYFR. Ask an administrator to bring both to the same one.",
  output_invalid: "The builder gave an answer CYFR didn’t expect. Build again, and if it happens again, tell an administrator.",
  abandoned: "The build stopped before it finished. Build again.",
  other: "The build made no version. Its log may say why.",
};
