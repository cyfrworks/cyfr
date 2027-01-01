// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Which address of a home's is its private link's, for the kernel and the
// application alike. It imports nothing.

/** Whether `origin` is the one a home has by its private link (`prima::link::is_private_host`): only the CYFR app reaches it there, and on its person's own computer nothing of the home answers at that name. */
export const isByLink = (origin: string): boolean => /^h-[a-z2-7]{26}\.localhost$/.test(new URL(origin).hostname);
