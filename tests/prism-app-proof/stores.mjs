// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A credential, sealed in the app's own form and signed for, for proof.mjs.

import { until } from "./waits.mjs";
import { pages, SAYS } from "./pages.mjs";

/**
 * Has it stored: asked for, signed for, and done, which no page says: the app's
 * own window goes, and the page it was asked from shows it. The system's first
 * question is called off, which signs nothing and leaves the card. A home gives
 * each change a quarter of a second, which one whose processors are emulated may
 * not keep to the first time. There its person does it again, as they are told.
 */
export async function stores(desk, name, secret, said) {
  const app = pages(desk);
  const failed = new RegExp(`^heading: ${SAYS.notDone}$`, "m");
  // A card whose end was read has its heading out of sight.
  const stands = new RegExp(`^(dialog|heading): (${SAYS.store}|${SAYS.atWork})$`, "m");
  /** How it ended, once it has: not done, which a page says, or done, as nothing of it stands there, looked at twice. */
  const ended = async () => {
    const shows = await desk.shows();
    if (failed.test(shows)) return SAYS.notDone;
    if (stands.test(shows)) return undefined;
    await new Promise((resolve) => setTimeout(resolve, 500));
    const again = await desk.shows();
    return failed.test(again) ? SAYS.notDone : stands.test(again) ? undefined : "stored";
  };
  for (let tries = 1; ; tries++) {
    await app.asksToStore(name, secret);
    await app.signs();
    if (tries === 1) {
      await desk.callsOff();
      await desk.sees(SAYS.unanswered);
      await app.signs();
    }
    await desk.isThere();
    const how = await until("how it ended", ended);
    if (how === "stored") return;
    const why = await desk.shows();
    // The window that asks has the keyboard again as the system's question
    // goes. Where it has not, a press only brings it to the front.
    await app.closes();
    await until("what says so to close by one press", async () => !failed.test(await desk.shows()));
    if (!desk.isEmulated || tries === 3 || !why.includes(SAYS.tooSlow)) throw new Error(`${name} was not stored: ${why.slice(0, 400)}`);
    said("the emulated home was too slow for that, and its person does it again");
  }
}
