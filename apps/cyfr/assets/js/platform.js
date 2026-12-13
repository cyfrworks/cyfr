// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Shared Mac detection for keyboard-shortcut hooks (Cmd on Mac, Ctrl
// elsewhere). navigator.platform is deprecated, so prefer the User-Agent
// Client Hints platform ("macOS", "iOS") where the browser provides it
// (Chromium) and fall back to navigator.platform ("MacIntel", "iPhone",
// ...) on Safari and Firefox, which still ship it, in either case. The
// final "" keeps the regex off `undefined` in an environment that exposes
// neither.
export const isMac = /mac|ip(od|hone|ad)|ios/i.test(
  navigator.userAgentData?.platform ?? navigator.platform ?? ""
)

// The page's root carries the mark too, so a shortcut's label is drawn
// for the person's keyboard: Ctrl+Shift+K elsewhere, ⌘⇧K on a Mac.
globalThis.document?.documentElement?.toggleAttribute("data-mac", isMac)
