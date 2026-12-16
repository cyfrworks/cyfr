// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The account pages' one script. Each page's <body data-page> names the
// page it runs; the browser's own capabilities are handed to it as one
// environment, which the tests replace with canned material. The service
// worker keeps the pages for a visit with no network.

import {passkeys} from "./ceremony.js"
import * as add from "./pages/add.js"
import * as devices from "./pages/devices.js"
import * as created from "./pages/new.js"
import * as recover from "./pages/recover.js"
import * as sign from "./pages/sign.js"

const PAGES = {new: created, sign, add, recover, devices}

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
  navigate: (url) => window.location.assign(url),
  // The address alone changes: the page goes on showing what it shows.
  end: (fragment) => window.history.replaceState(null, "", `#${fragment}`),
  userAgent: navigator.userAgent,
  print: () => window.print()
}

// A page reads its address once, as it loads, and what it shows and its
// buttons act on is that address's alone: a device's code above all, which
// a person compares. So when the address changes in place (another link
// opened in this tab, or Back), the page shows nothing more, ends what it
// was doing and loads again.
window.addEventListener("hashchange", () => {
  document.body.hidden = true
  window.location.reload()
})

PAGES[document.body.dataset.page]?.run(document, env)

if ("serviceWorker" in navigator) navigator.serviceWorker.register("sw.js", {scope: "./"}).catch(() => {})
