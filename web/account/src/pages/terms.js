// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The registry's terms, drawn in the page that asks for them: at an account's
// birth, and again on every page whose request the registry refuses until the
// current ones are accepted (`#policy-again`).

import {markdown} from "../markdown.js"
import {readTerms} from "../network.js"
import {$, attempt, only} from "../view.js"

/**
 * The terms `policy.url` serves drawn into the box `ids.box`, the link
 * `ids.link` renamed to their title, and the version accepted, which is
 * `policy.version`, beside them. Until they arrive, and if they never do,
 * the link opens `policy.url`.
 */
export async function showTerms(doc, env, policy, ids) {
  const link = $(doc, ids.link)
  const box = $(doc, ids.box)
  link.href = policy.url
  // A version ends in its text's SHA-256, whose first 8 digits are enough to see.
  $(doc, ids.version).textContent = `, version ${policy.version.replace(/(-[0-9a-f]{8})[0-9a-f]{56}$/, "$1")}`
  box.hidden = true
  try {
    const {title, markdown: text} = await readTerms(policy.url, env.fetch)
    box.replaceChildren(...markdown(doc, text))
    box.hidden = false
    link.textContent = title
    link.removeAttribute("href")
  } catch (_error) {
    // The link to policy.url stays.
  }
}

/**
 * The section `policy-again`, which asks for terms that changed: the function
 * answered shows it with `policy`'s. Its box is empty each time and its button
 * waits for it, and then calls `accepted(version)`.
 */
export function askTerms(doc, env, accepted) {
  const box = $(doc, "accept-again")
  const go = $(doc, "policy-again-submit")
  const ready = () => (go.disabled = !box.checked)
  let version = null
  const empty = () => {
    box.checked = false
    ready()
  }
  box.addEventListener("change", ready)
  empty()
  go.addEventListener("click", () => attempt(doc, go, "policy-again-error", async () => (box.checked ? accepted(version) : undefined)))
  return (policy) => {
    version = policy.version
    showTerms(doc, env, policy, {box: "terms-again", link: "policy-again-link", version: "policy-again-version"})
    empty()
    only(doc, "policy-again")
  }
}
