// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import "phoenix_html"
import {Socket} from "phoenix"
import {LiveSocket} from "phoenix_live_view"
import IframeBridge from "./hooks/iframe_bridge"
import CommandPalette from "./hooks/command_palette"
import ShellPage from "./hooks/shell_page"
import {copy} from "./clipboard"
import Door from "./hooks/door"
import PageLoadingIndicator from "./hooks/page_loading_indicator"
import Thread from "./hooks/thread"
import AquaChat from "./hooks/aqua_chat"
import {AquaFloat, AquaPanel, AquaPanelKeys, AquaStrip} from "./aqua_panel"
import MarkdownContent from "./hooks/markdown_content"
import Brew from "./hooks/brew"
import FlashAutoHide from "./hooks/flash_auto_hide"
import Terminal from "./hooks/terminal"
import WorkspaceStream from "./hooks/workspace_stream"
import Sheet from "./hooks/sheet"
import SettingsWindow from "./hooks/settings_window"
import HoldStill from "./hooks/hold_still"
import InvitationQr from "./hooks/invitation_qr"
import RestoreFold from "./hooks/restore_fold"
import ScrollBottom from "./hooks/scroll_bottom"
import AquaPage from "./hooks/aqua_page"
import Canvas from "./canvas/index"
import SystemLayer, {LocalTimes, Menu} from "./system_layer/index"
import Walkthrough from "./system_layer/walkthrough"
import {completeUnlock} from "./device_unlock"

// A protected device's unlock page posts the ticket its fragment carries,
// and nothing else on it starts.
completeUnlock(window)

// Optional-chained: this runs at module top level, so a page rendered without
// the root layout (an error page, a minimal page) would otherwise throw here
// and take the whole bundle with it — including the parts that page does use.
// A missing token means no LiveView socket to authenticate, which the socket
// setup below handles on its own.
let csrfToken = document.querySelector("meta[name='csrf-token']")?.getAttribute("content")

let Hooks = {}
Hooks.IframeBridge = IframeBridge
Hooks.CommandPalette = CommandPalette
Hooks.ShellPage = ShellPage
Hooks.Door = Door
Hooks.PageLoadingIndicator = PageLoadingIndicator
Hooks.Thread = Thread
Hooks.AquaChat = AquaChat
Hooks.AquaPanel = AquaPanel
Hooks.Sheet = Sheet
Hooks.SettingsWindow = SettingsWindow
Hooks.HoldStill = HoldStill
Hooks.InvitationQr = InvitationQr
Hooks.RestoreFold = RestoreFold
Hooks.AquaPage = AquaPage
Hooks.AquaPanelKeys = AquaPanelKeys
Hooks.AquaStrip = AquaStrip
Hooks.AquaFloat = AquaFloat
Hooks.MarkdownContent = MarkdownContent
Hooks.Canvas = Canvas
Hooks.SystemLayer = SystemLayer
Hooks.Walkthrough = Walkthrough
Hooks.LocalTimes = LocalTimes
Hooks.Menu = Menu

Hooks.Brew = Brew
Hooks.ScrollBottom = ScrollBottom
Hooks.FlashAutoHide = FlashAutoHide
Hooks.Terminal = Terminal
Hooks.WorkspaceStream = WorkspaceStream

// What the person's browser says of how they read the screen, which the
// shell tells a desktop in its handshake (`Prism.Appearance`): the
// language, the time zone, the safe-area insets and whether the system
// shows light or dark (which decides the mode where the person left it to
// the system), read when the socket connects and held to their grammar on
// the server.
function appearance() {
  const {locale, timeZone} = Intl.DateTimeFormat().resolvedOptions()
  return {locale: navigator.language || locale, time_zone: timeZone, safe_areas: safeAreas(), scheme: scheme()}
}

function scheme() {
  return window.matchMedia("(prefers-color-scheme: light)").matches ? "light" : "dark"
}

function safeAreas() {
  const probe = document.createElement("div")
  probe.style.cssText =
    "position:fixed;visibility:hidden;pointer-events:none;" +
    "padding:env(safe-area-inset-top) env(safe-area-inset-right) env(safe-area-inset-bottom) env(safe-area-inset-left)"
  document.body.appendChild(probe)
  const style = getComputedStyle(probe)
  const inset = (side) => Math.round(parseFloat(style.getPropertyValue(`padding-${side}`)) || 0)
  const areas = {top: inset("top"), right: inset("right"), bottom: inset("bottom"), left: inset("left")}
  probe.remove()
  return areas
}

// This tab, the same across its reconnects and its loads: what a page asked
// for and still waits on comes back to it (`PrismWeb.SystemLayer.Askers`).
// Storage that refuses leaves an id for this load alone.
const tab = (() => {
  const fresh = Array.from(crypto.getRandomValues(new Uint8Array(16)), (b) => b.toString(16).padStart(2, "0")).join("")
  try {
    const kept = sessionStorage.getItem("cyfr:tab") || fresh
    sessionStorage.setItem("cyfr:tab", kept)
    return kept
  } catch {
    return fresh
  }
})()

let liveSocket = new LiveSocket("/live", Socket, {
  // `_path`, the page's address at each join, tells the desktop whether a
  // Dashboard page is drawn over it (PrismWeb.ShellLive).
  params: () => ({_csrf_token: csrfToken, _path: window.location.pathname, tab, ...appearance()}),
  hooks: Hooks
})

liveSocket.connect()

// The PWA's service worker, by its literal path: `/sw.js` is served
// undigested so the registration is stable across releases.
if ("serviceWorker" in navigator) {
  window.addEventListener("load", () => {
    navigator.serviceWorker.register("/sw.js").catch(() => {})
  })
}

window.liveSocket = liveSocket

// The one clipboard-copy listener (`clipboard.js`): a Copy button answers
// where it was pressed.
window.addEventListener("phx:clipboard", (e) => {
  copy(e)
})

// An element drawn with JS.dispatch("phx:reveal") is brought into view as
// it arrives, in every box that scrolls it, by the least scroll that
// shows it: a pull's receipt added above receipts scrolled to the oldest.
window.addEventListener("phx:reveal", (e) => {
  e.target.scrollIntoView({block: "nearest", inline: "nearest"})
})

// A page whose content comes after it opened (Settings' pages) is brought
// to the section its address names as that content is drawn: the browser
// looked for it before it was there.
window.addEventListener("phx:to-section", (e) => {
  const id = location.hash.slice(1)
  const section = id && document.getElementById(id)
  if (section && e.target.contains(section)) section.scrollIntoView()
})
