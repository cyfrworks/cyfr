// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import {pageSecret} from "./page_secret.js"

// What a page says of itself each time it joins. LiveView asks with the
// page's element, `view`, as it joins, and with none for the socket's own
// address. `_path` tells the desktop whether a Dashboard page is drawn over
// it (PrismWeb.ShellLive); `appearance` says how the person reads the screen.
export const joinParams = (csrfToken, appearance) => (view) => ({
  _csrf_token: csrfToken,
  _path: window.location.pathname,
  ...pageSecret(view),
  ...appearance(),
  ...signingIn(view)
})

// The sign-in the page's Set up window shows
// (PrismWeb.SetUpComponent.returning/1): a page that joins again after its
// connection dropped is still drawn as it was, and one opened anew names none.
function signingIn(view) {
  const session = view?.querySelector("[data-signing-in]")?.dataset.signingIn
  return session ? {_signing_in: session} : {}
}
