// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What the catalog has no word of its own for (`gen/words.ts`), in the
// kernel's forms and in the application alike. It imports nothing.

/** A credential that is none that is typed: its person signs in at its provider. */
export const ACCOUNT = "Account you sign in to";
/** A chat app that CYFR has no bridge to, where its person calls it nothing. */
export const ANOTHER_CHAT = "Another chat app";

/** The kinds of credential that go in requests, each in the one place it says. */
const PLACED: readonly string[] = ["api_key", "oauth", "registry", "chat"];
/** Whether a credential of `kind` goes in requests, and so says where. */
export const isPlaced = (kind: string): boolean => PLACED.includes(kind);
