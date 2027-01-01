// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A picture that its person sends, for proof.mjs. They pick it in the system's
// own window for files, and nothing but its name says what it is. The thread
// shows it at once, and shows it again when it is read from the home.

import assert from "node:assert/strict";
import { crc32, deflateSync } from "node:zlib";

import { pages } from "./pages.mjs";

const NAME = "cat.png";
const [WIDE, HIGH] = [320, 200];

/** A PNG that goes from red at its top to blue at its foot. */
function drawn() {
  const number = (value) => {
    const bytes = Buffer.alloc(4);
    bytes.writeUInt32BE(value);
    return bytes;
  };
  const part = (kind, bytes) => {
    const held = Buffer.concat([Buffer.from(kind), bytes]);
    return Buffer.concat([number(bytes.length), held, number(crc32(held))]);
  };
  const lines = Array.from({ length: HIGH }, (_, at) => {
    const blue = Math.round((255 * at) / (HIGH - 1));
    return Buffer.concat([Buffer.of(0), Buffer.alloc(3 * WIDE, Buffer.of(255 - blue, 0, blue))]);
  });
  // Eight bits for each of red, green and blue.
  const head = Buffer.concat([number(WIDE), number(HIGH), Buffer.of(8, 2, 0, 0, 0)]);
  return Buffer.concat([Buffer.from("\x89PNG\r\n\x1a\n", "latin1"), part("IHDR", head), part("IDAT", deflateSync(Buffer.concat(lines))), part("IEND", Buffer.alloc(0))]);
}

/** Sees it drawn in the width of a message: one that is not drawn has a name too, and not its shape. */
async function sees(desk) {
  const [, , wide, high] = await desk.measures("image", NAME);
  assert.ok(wide > WIDE / 2 && Math.abs(wide / high - WIDE / HIGH) < 0.05, `the picture is drawn ${wide} by ${high}`);
}

export async function sendsPicture(desk, said) {
  const app = pages(desk);
  await app.attaches(await desk.saves(NAME, drawn()));
  await app.sends();
  await sees(desk);
  if (desk.isThere) await desk.sees(`You said: Attached file: "${NAME}".`);
  // It has its height after the thread went to its end, and is not left half behind the box that is written in, nor is what is said to it.
  const [[, above, , high], [, foot]] = [await desk.measures("image", NAME), await desk.measures("entry", "Message")];
  await desk.picture("the-picture-that-is-sent");
  assert.ok(above + high < foot, `the picture ends at ${above + high}, and the box begins at ${foot}`);
  assert.doesNotMatch(await desk.shows(), /New messages further down/);
  said("a picture is picked in the system's own window, sent, and shown at once, with what is said to it");
}

export async function readsPicture(desk, said) {
  await pages(desk).looksAt(NAME);
  await sees(desk);
  await desk.picture("the-picture-read-again");
  said("the picture that was sent is shown as one in the thread, read from the home");
}
