// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Which build a page, its script and what a browser keeps of them are of. The
// service worker answers each of them by itself, from the network or from what
// it kept, so after a change a page may meet the script of another build: it
// would look as ever, and its buttons do nothing, or not what it says.

/** The mark of this build. In the source it stands for itself; `build.mjs` writes the build's own into every file. */
export const BUILD = "@build"

/** Whether the page in `doc` is of the build this script is of. One of before the mark is of another. */
export const isOfThisBuild = (doc) => doc.querySelector('meta[name="build"]')?.content === BUILD

/** Says in place of the whole page, whatever it holds, that it is of another build, and has `reload` beside it. */
export function showChanged(doc, reload) {
  const made = (tag, props) => Object.assign(doc.createElement(tag), props)
  const key = made("button", {type: "button", className: "primary", textContent: "Load it again"})
  key.addEventListener("click", reload)
  const title = made("h1", {textContent: "This page was changed meanwhile"})
  doc.querySelector("main").replaceChildren(title, key)
}
