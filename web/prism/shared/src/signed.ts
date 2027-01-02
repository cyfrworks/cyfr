// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What is said of a sign-in, for the kernel and the application alike. It imports
// nothing.

/** When a sign-in ends on a computer that its person said isn't theirs (`AWAY_MS`, crates/sanctum/src/people.rs), and by when at the latest: within hours, so the time of day says it. */
export const endsByItself = (atLatest: number): string => `Ends about ten minutes after its last page closes, by ${new Date(atLatest).toLocaleTimeString(undefined, { timeStyle: "short" })} at the latest`;
