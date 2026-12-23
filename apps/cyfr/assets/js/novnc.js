// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What the console takes from noVNC, built as a module of its own
// (`mix esbuild novnc`): noVNC awaits as it loads, which app.js, a plain
// script, cannot hold, and only a page that shows Aqua's browser
// (hooks/browser_screen.js) loads it.
export {default as RFB} from "../vendor/novnc-1.7.0/core/rfb.js"
export {default as Keyboard} from "../vendor/novnc-1.7.0/core/input/keyboard.js"
