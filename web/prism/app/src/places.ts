// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import type { PickedFile } from "./kernel.ts";

export const SECTIONS = ["appearance", "credentials", "shares", "chats", "devices", "aqua", "servers", "registries", "usage", "people", "home"] as const;
export type Section = (typeof SECTIONS)[number];

/** Files that were picked for a message and are too large for one, and the shared thread they are to be offered in, where they were for one. */
export interface Puts {
  files: readonly PickedFile[];
  thread?: string;
}

export type Place =
  /** Today's thread, where none is named. What was just begun here (`begun`) opens with the keyboard in its message, and is `fresh` where nothing can have been said in it. */
  | { page: "thread"; thread?: string; begun?: true; fresh?: true }
  /** Of a scroll, with the file of its that is to be read. */
  | { page: "entries"; entry?: string; file?: string }
  | { page: "automation"; run?: string }
  /** With files that were picked elsewhere, which are put in the folder as it opens. */
  | { page: "files"; path?: string; puts?: Puts }
  | { page: "settings"; section: Section };
