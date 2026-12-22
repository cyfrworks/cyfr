// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Reload, on a page whose CYFR was updated under it
// (PrismWeb.CoreComponents, `updated_bar`). The link alone loads the page
// afresh, on a page whose script does not know it; followed, it leaves the
// address's fragment behind, an invitation's code, and what the history
// entry keeps, the thread under Settings. A reload keeps both.
export function reload(event, {location} = globalThis) {
  if (!event.target?.closest?.("[data-reload]")) return
  event.preventDefault()
  location.reload()
}
