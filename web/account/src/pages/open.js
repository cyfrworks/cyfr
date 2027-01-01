// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// /open#<link>: a CYFR's private link as people send it to each other. A
// browser makes nothing of `cyfr://link/…` and may look it up at a search
// engine, secret and all. This page opens instead, hands the link to the app,
// and says where that is to be had.
//
// Whoever has the link may come to that CYFR, and one that invites lets in
// whoever uses it first. So it stays behind the `#`, which no browser sends to
// a server, and goes two ways alone, each by a press: to the app, and to the
// clipboard. The page says it nowhere, and both are buttons, over which no
// browser shows where they lead. It asks nothing of any network, and what it is
// served with lets it (`default-src 'none'`). The address stays as it was: whoever
// installs the app first comes back to it. So it stands in the browser's history
// too, which no page can help.
//
// There is no app for a phone. Whoever opens the link on one is told so first,
// and has the copy alone, to take it to their computer.
//
// A link that makes somebody a CYFR's first administrator goes no such way: it
// is pasted into the app where that CYFR was set up. The page takes none.

import {ASKS} from "../browser_asks.js"
import {appLink, kindOf} from "../open_link.js"
import {$, only, say} from "../view.js"

const TITLES = {
  invitation: "You've been invited to a CYFR",
  reaches: "Open this CYFR in the app"
}

/** Whether `navigator` is a phone's or a tablet's. An iPad calls itself a Mac, which has no touch. */
export const isPhone = ({userAgent, maxTouchPoints}) => /Android|iPhone|iPad|iPod/.test(userAgent) || (userAgent.includes("Macintosh") && maxTouchPoints > 1)

/** Shows what the address's link is. Again with each that comes in its place. */
export function shows(doc, env) {
  $(doc, "phone").hidden = !env.isPhone
  for (const id of ["go", "computer", "get"]) $(doc, id).hidden = env.isPhone
  const text = env.location.hash.slice(1)
  const shown = () => env.location.hash.slice(1) === text
  const kind = kindOf(text)
  for (const id of ["copied", "copy-error"]) say(doc, id, "")
  if (!TITLES[kind]) return only(doc, kind)
  $(doc, "link-title").textContent = TITLES[kind]
  say(doc, "opens", ASKS)
  $(doc, "go").onclick = () => env.navigate(appLink(text))
  $(doc, "copy").onclick = async () => {
    for (const id of ["copied", "copy-error"]) say(doc, id, "")
    try {
      // As it came, so that a browser it is pasted into opens this page again.
      await env.copy(`${env.location.origin}/open#${text}`)
      // It may be written once another link is shown, of which nothing is copied then.
      say(doc, "copied", shown() ? "Copied." : "")
    } catch (_error) {
      if (shown()) say(doc, "copy-error", "The link could not be copied. Copy this page's whole address instead.")
    }
  }
  only(doc, "link")
}
