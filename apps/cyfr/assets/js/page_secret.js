// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What proves this page is the one that asked for a change that waits, when
// its connection drops and it joins again (`PrismWeb.SystemLayer.Askers`). It
// is in this page's memory alone: a page loaded again, a duplicated tab and
// another browser each have one of their own.
const secret = Array.from(crypto.getRandomValues(new Uint8Array(16)), (b) => b.toString(16).padStart(2, "0")).join("")

// LiveView asks for its params with the view's element as a view joins, and
// with nothing for the socket's address, which logs print: it goes in the
// first alone.
export function pageSecret(view) {
  return view ? {page_secret: secret} : {}
}
