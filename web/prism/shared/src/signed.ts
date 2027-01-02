// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What is said of a sign-in, for the kernel and the application alike. It imports
// nothing.

/** When a sign-in ends on a computer that its person said isn't theirs, by when that is at the latest: within hours, so the time of day says it. */
export const endsWithItsBrowser = (atLatest: number): string => `Ends when its browser closes, by ${new Date(atLatest).toLocaleTimeString(undefined, { timeStyle: "short" })} at the latest`;
