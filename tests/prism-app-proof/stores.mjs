// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A credential, sealed in the app's own form and signed for, for proof.mjs.

import { until } from "./waits.mjs";
import { pages, SAYS } from "./pages.mjs";

/**
 * Has it stored: asked for, signed for, and said to be done. At first they call
 * the system's question off, which signs nothing and leaves the card. A home gives each
 * change a quarter of a second, which one whose processors are emulated may
 * not keep to the first time. There its person does it again, as they are told.
 * It is the first thing they do there, which the page before them leads to.
 */
export async function stores(desk, name, secret, said) {
  const app = pages(desk);
  const ends = new RegExp(`^heading: (${SAYS.stored}|${SAYS.notDone})$`, "m");
  for (let tries = 1; ; tries++) {
    await app.asksToStore(name, secret, "Add a key");
    await app.signs();
    if (tries === 1) {
      await desk.callsOff();
      await desk.sees(SAYS.unanswered);
      await app.signs();
    }
    await desk.isThere();
    const [, how] = await until("how it ended", async () => ends.exec(await desk.shows()));
    const why = await desk.shows();
    // The window that asks has the keyboard again as the system's question
    // goes. Where it has not, a press only brings it to the front.
    await app.closes();
    await until("what says so to close by one press", async () => !ends.test(await desk.shows()));
    if (how === SAYS.stored) return;
    if (!desk.isEmulated || tries === 3 || !why.includes(SAYS.tooSlow)) throw new Error(`${name} was not stored: ${why.slice(0, 400)}`);
    said("the emulated home was too slow for that, and its person does it again");
  }
}
