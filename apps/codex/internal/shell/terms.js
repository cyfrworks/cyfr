// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The terms a page shows, sent as their markdown's text, drawn by the
// account pages' own reading of it (markdown.js, above). A page of a
// machine's own screen opens no link, so there each is its words and its
// address.
for (const terms of document.querySelectorAll(".terms")) {
  terms.replaceChildren(...markdown(document, terms.textContent))
  if (terms.hasAttribute("data-links")) continue
  for (const a of terms.querySelectorAll("a")) a.replaceWith(...a.childNodes, ` (${a.getAttribute("href")})`)
}
