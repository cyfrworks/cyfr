// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The restore checklist's fold, kept across pages: every page draws the
// checklist anew, open, and a checklist the person folded stays folded on
// the next page until what it lists changes or they open it again. What it
// lists is named by `data-fold-key` (`PrismWeb.SystemLayer.RestoreChecklist`),
// and the folded one's key is kept in this browser alone, never sent
// anywhere. Storage that cannot be read or written keeps nothing: the
// checklist opens as it always did.
export const STORE = "cyfr:restore-checklist-folded"

export function foldedKey(storage) {
  try {
    return storage ? storage.getItem(STORE) : null
  } catch (_error) {
    return null
  }
}

export function keep(storage, key, open) {
  try {
    if (!storage) return
    if (open) storage.removeItem(STORE)
    else storage.setItem(STORE, key)
  } catch (_error) {
    // Nothing kept: the next page opens it.
  }
}

// The page's own storage; a test hands the hook its own (`storage`).
function storageOf(hook) {
  if (hook.storage) return hook.storage
  try {
    return globalThis.window ? globalThis.window.localStorage : null
  } catch (_error) {
    return null
  }
}

const RestoreFold = {
  mounted() {
    this.key = this.el.dataset.foldKey
    if (foldedKey(storageOf(this)) === this.key) this.el.open = false
    this.onToggle = () => keep(storageOf(this), this.key, this.el.open)
    this.el.addEventListener("toggle", this.onToggle)
  },
  // A list that changed opens again, as one never folded does.
  updated() {
    const key = this.el.dataset.foldKey
    if (key === this.key) return
    this.key = key
    if (foldedKey(storageOf(this)) !== key) this.el.open = true
  },
  destroyed() {
    this.el.removeEventListener("toggle", this.onToggle)
  }
}

export default RestoreFold
