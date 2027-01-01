// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A browser of Playwright's, for whatever opens a home in one: the proofs of
// this folder (lib.mjs), Prism's own (web/prism/test/engines.mjs) and the
// stack's (scripts/browsers.mjs).

/**
 * Starts Playwright's `type` with `options`.
 *
 * As the answer of a home's page comes, WebKit moves it into another process,
 * by its opener policy. An answer that is there before word that the load
 * began, as on one machine it may be, has WebKit drop both, and the page that
 * was left stays. So in WebKit each thing is asked for only once the browser
 * has told of it.
 */
export async function launch(type, options) {
  const browser = await type.launch(options);
  if (type.name() !== "webkit") return browser;
  const begins = browser.newContext.bind(browser);
  // A page that is asked of the browser itself is of such a context too.
  browser.newContext = async (given) => {
    const context = await begins(given);
    await context.route("**/*", (asked) => asked.continue());
    return context;
  };
  return browser;
}
