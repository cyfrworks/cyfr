// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The Cyfr tincture SDK, built into `priv/static/sdk/cyfr.js`: injected into
// a tincture's entry page, and loaded by a canvas's page as a classic script
// after its `<base>`, so `window.cyfr` is there before the page's own
// scripts run:
//
//   cyfr.ready()
//   const result = await cyfr.invoke("r:local.weather:1.0.0", "api#forecast", {city: "Lisbon"})
//
// Its listeners are registered here, before the page loads, so the shell's
// handshake on the frame's load always finds them, every uncaught error of
// the page is heard, and the person's thread keys reach the shell.

import {createClient} from "./client.js"
import {PAGE_EVENT} from "./wire.js"

const Socket = window.WebSocket
const client = createClient({
  win: window,
  fetchFn: window.fetch.bind(window),
  socketFn: (url) => new Socket(url),
  base: document.baseURI
})

window.addEventListener("message", client.onWindowMessage)
window.addEventListener("error", client.onPageError)
window.addEventListener("unhandledrejection", client.onPageError)
// In the capture phase, so no handler of the page's stops the key first.
window.addEventListener("keydown", client.onKeydown, true)
// A run's events Aqua's browser pushes to its page.
window.addEventListener(PAGE_EVENT, client.onPageEvent)
window.cyfr = client.api
