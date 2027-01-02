// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Which address of a home's is its private link's, for the kernel and the
// application alike. It imports nothing.

/** Whether `origin` is the one a home has by its private link (`prima::link::is_private_host`): only the CYFR app reaches it there, and on its person's own computer nothing of the home answers at that name. */
export const isByLink = (origin: string): boolean => /^h-[a-z2-7]{26}\.localhost$/.test(new URL(origin).hostname);

/** Where the home at `origin` is, as its person tells it from another: its host, or the end of the name it has by its private link, which is all that it says to anybody. The app's menu has the same four letters (`told_apart`, apps/prism/host/src/realm/choosing.rs), and the account's page that lets a computer in (`calledHome`, web/account/src/pages/let_in.js). */
export const placeOf = (origin: string): string => {
  const { host, hostname } = new URL(origin);
  return isByLink(origin) ? `${hostname.slice(0, -".localhost".length).slice(-4)}, by private link` : host;
};
