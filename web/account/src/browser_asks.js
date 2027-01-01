// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a page says of the question a browser asks before it hands a link to the
// app, on each page that hands one over. It names CYFR, or on Linux "xdg-open":
// where no app takes the link, and in a Chromium that is a Snap or a Flatpak
// where one does. So what it names does not tell whether the app is there, and
// only its person knows.

export const ASKS = "If you have the app, let your browser open it. On Linux it may ask about “xdg-open” instead of CYFR."
/** Of a link that holds what a passkey signed: with no app there, another browser might show it. */
export const ASKS_WITH_SIGNED = `${ASKS} If the app is not on this computer, press Cancel.`
