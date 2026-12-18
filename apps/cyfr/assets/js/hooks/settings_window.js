// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Settings' window, on `#settings-overlay` (PrismWeb.Layouts), drawn while
// any of its pages is open. It covers all of Prism and holds the keyboard
// while it does (hooks/cover.js); Escape presses its close.

import {hold, settingsOpen} from "./cover.js"

const SettingsWindow = {
  mounted() {
    this._release = hold(this.el, {
      open: settingsOpen,
      first: "a[href], button",
      beside: "#canvas-dock-waits button, #canvas-dock-waits a",
      close: () => this.el.querySelector("#settings-close")?.click()
    })
  },

  destroyed() {
    this._release()
  }
}

export default SettingsWindow
