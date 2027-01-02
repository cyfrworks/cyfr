// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a credential's kind and a chat's app are called, in the kernel's forms
// and in the application alike: by the catalog's words, and by these for the
// two that it has none for.

import { channelPlatform, vaultCredentialKind } from "./gen/words.ts";

/** What each kind of credential is called. An account is none that is typed: its person signs in at its provider. */
export const CREDENTIALS = { ...vaultCredentialKind, oauth: "Account you sign in to" } as const;
/** The kinds that go in requests, each in the one place it says. */
const PLACED: readonly string[] = ["api_key", "oauth", "registry", "chat"];
/** Whether a credential of `kind` goes in requests, and so says where. */
export const isPlaced = (kind: string): boolean => PLACED.includes(kind);

/** What the chat app `platform` is called. One that CYFR has no bridge to has no word: its person calls it something themselves. */
export const chatApp = (platform: string): string => (channelPlatform as Record<string, string>)[platform] ?? "Another chat app";
