// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The pages there are, and which of them a tincture means when it asks for
// one by name.

import { isShared } from "./thread.ts";

export const SECTIONS = ["credentials", "shares", "chats", "devices", "aqua", "servers", "registries", "usage", "people", "home"] as const;
export type Section = (typeof SECTIONS)[number];

export type Place =
  /** Today's thread, where none is named. */
  | { page: "thread"; thread?: string }
  /** A thread as a tincture draws it: `entry`, which was asked for on it, or the canvas the layout names. */
  | { page: "canvas"; thread: string; entry?: string }
  | { page: "entries"; entry?: string }
  | { page: "automation"; run?: string }
  | { page: "files"; path?: string }
  | { page: "settings"; section: Section };

const NAMES: Record<string, Section> = { vault: "credentials", secrets: "credentials", channels: "chats", tool_servers: "servers", connections: "servers", pairing: "devices", crew: "aqua" };

/** Where a tincture's `settings(page, ref)` leads. A page there is none of is the settings themselves. */
export function asked(page: string, ref?: string): Place {
  if (ref?.startsWith("thr_") || isShared(ref)) return { page: "thread", thread: ref as string };
  if (["executions", "runs", "schedules", "feeds", "webhooks", "programs"].includes(page)) return { page: "automation", ...(ref?.startsWith("run_") ? { run: ref } : {}) };
  if (["entries", "components", "tinctures", "reagents"].includes(page)) return { page: "entries", ...(ref && /^[rt]:/.test(ref) ? { entry: ref } : {}) };
  if (page === "files") return { page: "files", ...(ref ? { path: ref } : {}) };
  const section = NAMES[page] ?? page;
  return { page: "settings", section: (SECTIONS as readonly string[]).includes(section) ? (section as Section) : "credentials" };
}
