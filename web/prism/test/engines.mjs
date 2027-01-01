// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A page in the engine that ENGINE names: this machine's Chrome, or
// Playwright's Firefox or WebKit, whose installation and browsers the lane
// that asks for them supplies (scripts/rings.sh).

import { browser, until, within } from "./browser.mjs";

export const ENGINE = process.env.ENGINE ?? "chromium";

/** Where a person goes from page to page: the home's own pages, and the account's that signs. */
const PAGES = ["/", "/login", "/account/sign"];

/** A page of Playwright's `engine`, driven as browser.mjs drives Chrome: every frame is reached by the address of its page. */
async function playwright(engine) {
  const { [engine]: type } = await import("playwright");
  const launched = await type.launch();
  const page = await launched.newPage();
  // As the answer of one of these comes, WebKit moves the page into another process, by its opener policy. An answer that is there before word that the load began, as on one machine it may be, has WebKit drop both, and the page that was left stays. So each is asked for only once the browser has told of it.
  if (engine === "webkit") await page.route(({ pathname }) => PAGES.includes(pathname), (asked) => asked.continue());
  const framed = (where) => page.frames().find((frame) => where.test(frame.url()));
  const run = (frame, fn, args) => within(frame.evaluate(`(${fn})(...${JSON.stringify(args)})`), "the answer of what was called in a page");
  return {
    goto: (url) => page.goto(url),
    call: async (where, fn, ...args) => run(await until(`a page at ${where}`, () => framed(where)), fn, args),
    waitFor: (where, what, fn, ...args) => until(`${what} at ${where}`, () => (framed(where) ? run(framed(where), fn, args).catch(() => false) : false)),
    press: (x, y) => page.mouse.click(x, y),
    async turns(x, y, by) {
      await page.mouse.move(x, y);
      await page.mouse.wheel(0, by);
    },
    type: (text) => page.keyboard.type(text, { delay: 40 }),
    key: (name) => page.keyboard.press(name),
    resize: (width, height) => page.setViewportSize({ width, height }),
    close: () => launched.close(),
  };
}

/** A page of that engine. Chrome alone is begun with `options`. */
export const engine = (options) => (ENGINE === "chromium" ? browser(options) : playwright(ENGINE));
