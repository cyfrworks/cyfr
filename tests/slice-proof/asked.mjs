// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What the world was asked: each request with something to say of it, in
// order, with the SHA-256 of the credential it came with and never the
// credential. Each of those is held here for as long as the world runs, so
// that a search of its memory finds every one.

import { createHash } from "node:crypto";

export const sha256 = (text) => createHash("sha256").update(text).digest("hex");

export const asked = [];
const credentials = new Set();

/** One request, kept as the proof may read it. */
export function keep(host, request, path, credential, body) {
  const about = { host, method: request.method, path, credential: null, body: body === "" ? null : JSON.parse(body) };
  if (credential) {
    credentials.add(credential);
    about.credential = sha256(credential);
  }
  asked.push(about);
  return about;
}

export const json = (response, value, status = 200, more = {}) =>
  response.writeHead(status, { "content-type": "application/json", ...more }).end(JSON.stringify(value));
