// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The script of /open, and all of it: the page is no account's, so it runs none
// of theirs, and no service worker keeps it.

import {isOfThisBuild, showChanged} from "./build_mark.js"
import {isPhone, shows} from "./pages/open.js"

const env = {
  isPhone: isPhone(navigator),
  location: window.location,
  navigate: (url) => window.location.assign(url),
  copy: (text) => navigator.clipboard.writeText(text)
}

if (isOfThisBuild(document)) {
  shows(document, env)
  // Another link that is opened in this tab takes the place of the one before.
  window.addEventListener("hashchange", () => shows(document, env))
} else {
  showChanged(document, () => window.location.reload())
}
