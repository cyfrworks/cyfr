// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The code of a device, by which its person finds it: in a CYFR's list, in
// the app on that device, and on the account's page that asks to let it in.

/** The code of the device whose key has the id `kid`: what the app shows there, and the account's page too (`device.json`, `codes`). */
export const codeOf = (kid: string): string => kid.replace(/^sha256:/, "").slice(0, 16).match(/.{1,4}/g)?.join(" ") ?? "";
