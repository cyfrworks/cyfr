// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// An invitation's QR code, as the page drew it (`PrismWeb.QR`), made a
// picture to copy or save (`PrismWeb.SettingsLive.InvitationLinks`): its
// SVG drawn on a canvas as a PNG, here, with no service asked. **Copy QR
// code** shows only where the browser can put a picture on the clipboard,
// and answers as every Copy button does (`clipboard.js`); **Save QR code**
// downloads the picture.

import {answer} from "../clipboard.js"

// The picture's side is near this many pixels, a whole number of them a
// module (`side`): enough for a phone's camera to read off a screen, and
// for a chat to show it sharp.
export const NEAR = 512

/** The picture's side for a code of `modules` a side: a whole number of pixels a module. */
export function side(modules) {
  return modules * Math.max(1, Math.floor(NEAR / modules))
}

export const FILE_NAME = "cyfr-invitation.png"

/**
 * Whether `win` can put a PNG on the clipboard: a secure page whose
 * clipboard writes items and whose `ClipboardItem` takes `image/png`
 * (where it says which types it takes).
 */
export function canCopyImage(win) {
  const Item = win.ClipboardItem
  if (!win.isSecureContext || typeof Item !== "function") return false
  if (typeof win.navigator?.clipboard?.write !== "function") return false
  return typeof Item.supports !== "function" || Item.supports("image/png") === true
}

/** The SVG element's markup as a data URL an image loads. */
export function svgUrl(svg, win = window) {
  const text = new win.XMLSerializer().serializeToString(svg)
  return "data:image/svg+xml;charset=utf-8," + encodeURIComponent(text)
}

/** A promise of the SVG drawn as a PNG blob, `side` pixels square. */
export function pngOf(svg, win = window) {
  const pixels = side(svg.viewBox.baseVal.width)
  return new Promise((resolve, reject) => {
    const image = new win.Image()
    image.onload = () => {
      const canvas = win.document.createElement("canvas")
      canvas.width = pixels
      canvas.height = pixels
      const context = canvas.getContext("2d")
      context.imageSmoothingEnabled = false
      context.fillStyle = "#fff"
      context.fillRect(0, 0, pixels, pixels)
      context.drawImage(image, 0, 0, pixels, pixels)
      canvas.toBlob((blob) => (blob ? resolve(blob) : reject(new Error("no picture"))), "image/png")
    }
    image.onerror = () => reject(new Error("the QR code did not draw"))
    image.src = svgUrl(svg, win)
  })
}

const InvitationQr = {
  mounted() {
    this.el.addEventListener("click", (event) => this.clicked(event))
    this.shown()
  },
  updated() {
    this.shown()
  },
  shown() {
    if (!canCopyImage(window)) return
    for (const copy of this.el.querySelectorAll("[data-qr-copy]")) copy.classList.remove("hidden")
  },
  // The code of the way the pressed button is in (a box offers the CYFR
  // app's and a browser's), or the box's one code.
  svg(target) {
    const panel = target.closest("[data-qr-panel]")
    return (panel ?? this.el).querySelector("[data-qr] svg")
  },
  clicked(event) {
    const svg = this.svg(event.target)
    if (!svg) return
    if (event.target.closest("[data-qr-copy]")) {
      // The item takes the promise, so the write starts inside the click.
      const item = () => new window.ClipboardItem({"image/png": pngOf(svg)})
      answer(event.target, () => navigator.clipboard.write([item()]))
    } else if (event.target.closest("[data-qr-save]")) {
      pngOf(svg)
        .then((blob) => {
          const url = URL.createObjectURL(blob)
          const link = document.createElement("a")
          link.href = url
          link.download = FILE_NAME
          link.click()
          setTimeout(() => URL.revokeObjectURL(url), 0)
        })
        .catch(() => {})
    }
  },
}

export default InvitationQr
