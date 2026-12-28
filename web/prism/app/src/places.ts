// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

export const SECTIONS = ["appearance", "credentials", "shares", "chats", "devices", "aqua", "servers", "registries", "usage", "people", "home"] as const;
export type Section = (typeof SECTIONS)[number];

export type Place =
  /** Today's thread, where none is named. */
  | { page: "thread"; thread?: string; fresh?: true }
  | { page: "entries"; entry?: string }
  | { page: "automation"; run?: string }
  | { page: "files"; path?: string }
  | { page: "settings"; section: Section };
