// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Why what a page reads stopped before it was over, in words, and what its
// person can do. The reasons are those a home ends a stream or a session with,
// and the kernel's own, and each has one entry here. What went with its session
// has none: nobody is told that it stopped.

/** What a person is told of each, of `what` they were reading. */
export const STOPPED = {
  ended: (what) => `Your CYFR stopped sending ${what}. Read it again.`,
  refused: (what) => `Your CYFR has nothing to show for ${what}. It may be gone, or you may not have access to it.`,
  revoked: (what) => `You can no longer read ${what}. Ask someone who can to give you access again.`,
  too_many: (what) => `Too much is open at once to read ${what}. Close a tab or a page, then read it again.`,
  busy: (what) => `Too much is open at once to read ${what}. Close a tab or a page, then read it again.`,
  expired: (what) => `Your session ended. Sign in, then open ${what} again.`,
  no_session: (what) => `Your session ended. Sign in, then open ${what} again.`,
  activation_changed: (what) => `Your CYFR restarted. Read ${what} again.`,
  mismatch: () => "This page is from a different release than your CYFR. Reload it.",
} satisfies Record<string, (what: string) => string>;

/** Whether what stopped for `reason` went with the session it was read in, or was asked for when that was over: it is read again in the next one, and how the home stands says all there is to say until then. */
export const isWithSession = (reason: string): boolean => reason === "session" || reason === "session_changed" || reason === "epoch_over";

/** What a person is told of a thread that did not open: that alone says nothing of whether they may read it. */
export const UNOPENED = "This thread cannot be read just now. Open it again in a moment.";
/** The same of one several sit in, where the home says that they sit there no more. */
export const UNSEATED = "This thread is gone, or you are no longer in it. Someone who is can add you.";

/** Why `what` stopped, for `reason`. One that came with a sentence of the home's own is told by that. */
export const stopped = (reason: string, what: string, message?: string): string =>
  message ?? (Object.hasOwn(STOPPED, reason) ? STOPPED[reason as keyof typeof STOPPED] : STOPPED.ended)(what);
