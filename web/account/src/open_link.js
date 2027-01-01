// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What stands behind the `#` of /open: a CYFR's private link, one to one with
// `cyfr://link/…` and with a slash where that has its `#`
// (contracts/vectors/link.json). The page looks at its form alone, to say what
// it is and to hand on nothing else. What the link leads to, the app reads.

import {unb64} from "./encoding.js"

const VERSION = "1"
/** The most bytes a link has without what it brings, as `cyfr://link/…`. */
const MAX_BYTES = 1024
const SCHEME = "cyfr://link/"

const isPort = (text) => /^[1-9][0-9]{0,4}$/.test(text) && Number(text) <= 65535
/** 32 bytes in their one spelling: a CYFR's lasting key, and an invitation's code. */
const is32 = (text) => unb64(text, 32) !== null

/**
 * What `text` is: an `invitation`, a link that `reaches` a CYFR, one that is
 * `newer` than this page, or none (`broken`). One that makes somebody a CYFR's
 * first administrator is `setup`, whatever else is wrong with it.
 */
export function kindOf(text) {
  if (/\/setup(?:[/#]|$)/.test(text)) return "setup"
  const [version, port, address, key, role, code, ...more] = text.split("/")
  if (/^[1-9][0-9]*$/.test(version) && version !== VERSION && port !== undefined) return "newer"
  const reaches =
    version === VERSION &&
    isPort(port ?? "") &&
    /^tc[A-Za-z0-9_-]+$/.test(address ?? "") &&
    is32(key ?? "") &&
    `${SCHEME}${version}/${port}/${address}/${key}`.length <= MAX_BYTES
  if (!reaches || more.length > 0) return "broken"
  if (role === undefined) return "reaches"
  return role === "invite" && is32(code ?? "") ? "invitation" : "broken"
}

/** The link that `text` stands for, which the system hands to the app: one that `reaches` or an `invitation`, whose code is behind a `#` there. */
export const appLink = (text) => SCHEME + text.replace("/invite/", "/invite#")
