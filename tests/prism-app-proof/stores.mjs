// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A credential, sealed in the app's own form and signed for, for proof.mjs.

import { until } from "../../web/prism/test/browser.mjs";

/** What the app says of a change that its home was too slow for. */
export const TOO_SLOW = "That took too long.";

/** Has its person fill in the form for the credential `name`, and send it. */
export async function asks(desk, name, secret) {
  await desk.presses("button", "Add a credential");
  await desk.types("entry", "Name", name);
  await desk.types("password text", "Secret", secret);
  await desk.types("entry", "Hosts it may be sent to", "api.openai.com");
  await desk.keys("Return");
  await desk.sees("Store this credential");
}

/**
 * Has it stored: asked for, signed for, and said to be done. A home gives each
 * change a quarter of a second, which one whose processors are emulated may
 * not keep to the first time. There its person does it again, as they are told.
 */
export async function stores(desk, name, secret, said) {
  for (let tries = 1; ; tries++) {
    await asks(desk, name, secret);
    await desk.answers("Sign");
    await desk.isThere();
    const [, how] = await until("how it ended", async () => /^heading: (Stored|That was not done)$/m.exec(await desk.shows()));
    const why = await desk.shows();
    // The window that asks has the keyboard again as the system's question
    // goes. Where it has not, a press only brings it to the front.
    await desk.presses("button", "Close");
    await until("what says so to close by one press", async () => !new RegExp(`^heading: ${how}$`, "m").test(await desk.shows()));
    if (how === "Stored") return;
    if (!desk.isEmulated || tries === 3 || !why.includes(TOO_SLOW)) throw new Error(`${name} was not stored: ${why.slice(0, 400)}`);
    said("the emulated home was too slow for that, and its person does it again");
  }
}
