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
// handshake on the frame's load always finds them, and every uncaught error
// of the page is heard.

import {createClient} from "./client.js"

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
window.cyfr = client.api
