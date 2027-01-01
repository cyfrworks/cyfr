// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The account pages' one script. Each page's <body data-page> names the
// page it runs; the browser's own capabilities are handed to it as one
// environment, which the tests replace with canned material. The service
// worker keeps the pages for a visit with no network.

import {isOfThisBuild, showChanged} from "./build_mark.js"
import {passkeys} from "./ceremony.js"
import * as device from "./pages/device.js"
import * as devices from "./pages/devices.js"
import * as created from "./pages/new.js"
import * as publishing from "./pages/publishing.js"
import * as recover from "./pages/recover.js"
import * as sign from "./pages/sign.js"

const PAGES = {new: created, sign, device, recover, devices, publishing}

function storage() {
  try {
    return window.localStorage
  } catch (_error) {
    return null
  }
}

const env = {
  origin: window.location.origin,
  location: window.location,
  passkeys: passkeys(navigator.credentials, window.location.hostname),
  fetch: (url, init) => window.fetch(url, init),
  storage: storage(),
  now: () => Date.now(),
  random: (size) => crypto.getRandomValues(new Uint8Array(size)),
  navigate: (url) => window.location.replace(url),
  // The address alone changes: the page goes on showing what it shows, and
  // loaded again it is the page of its new address.
  readdress: (address) => window.history.replaceState(null, "", address),
  print: () => window.print(),
  after: (ms, does) => window.setTimeout(does, ms),
  // The page is left, though a browser may show it again as it was.
  leaving: (does) => window.addEventListener("pagehide", does)
}

// A page reads its address once, as it loads, and what it shows and its
// buttons act on is that address's alone: the key that is let in above all.
// So when the address changes in place (another link
// opened in this tab, or Back), the page shows nothing more, ends what it
// was doing and loads again.
window.addEventListener("hashchange", () => {
  document.body.hidden = true
  window.location.reload()
})

// What a CYFR asks here is one entry in the tab's history, however many of
// the pages it takes: each way on, `navigate` and a link marked
// `data-in-place`, takes the page's place, so Back from the CYFR never opens
// a request it has done with. A link opened in another tab is left alone.
document.addEventListener("click", (event) => {
  const link = event.target.closest("a[data-in-place]")
  if (!link || event.ctrlKey || event.metaKey || event.shiftKey || event.altKey) return
  event.preventDefault()
  env.navigate(link.href)
})

if (isOfThisBuild(document)) PAGES[document.body.dataset.page]?.run(document, env)
else showChanged(document, () => window.location.reload())

if ("serviceWorker" in navigator) navigator.serviceWorker.register("sw.js", {scope: "./"}).catch(() => {})
