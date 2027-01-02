// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The clock of a browser's proof. Today's thread is a UTC day's, and is
// another one once the day turns, so a proof that ran over midnight would
// look for what was said at a place it is no longer at. Its clock is set to
// noon as it begins, and with it that of each page it opens: what the home it
// runs says of a time, and what a page makes of it, stay of one clock.

const DAY_MS = 86_400_000;

/** Sets the clock of wherever it is called `ahead` ms ahead. */
function sets(ahead) {
  globalThis.Date = class extends Date {
    constructor(...at) {
      super(...(at.length > 0 ? at : [Date.now()]));
    }
    static now() {
      return super.now() + ahead;
    }
  };
}

/** What sets a page's clock as this process's is, before any script of its own runs: nothing, until that is set. */
export let clock;

/** Sets this process's clock to noon of its UTC day. */
export function beginsAtNoon() {
  const ahead = DAY_MS / 2 - (Date.now() % DAY_MS);
  sets(ahead);
  clock = `(${sets})(${ahead})`;
}
