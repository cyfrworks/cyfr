// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Looks through all the memory of one process for some texts, in the forms
// a program would hold them in. It reads the texts, a JSON list, from its
// input, and writes how much it read and which forms it found.
//
//   node scan.mjs <pid>

import { openSync, readFileSync, readSync } from "node:fs";

const pid = process.argv[2];
const forms = JSON.parse(readFileSync(0, "utf8")).flatMap((text, at) =>
  Object.entries({
    raw: Buffer.from(text),
    base64: Buffer.from(Buffer.from(text).toString("base64").replace(/=+$/, "")),
    base64url: Buffer.from(Buffer.from(text).toString("base64url")),
    hex: Buffer.from(Buffer.from(text).toString("hex")),
    utf16: Buffer.from(text, "utf16le"),
  }).map(([form, bytes]) => ({ text: at, form, bytes })),
);
const overlap = Math.max(...forms.map(({ bytes }) => bytes.length));
const memory = openSync(`/proc/${pid}/mem`, "r");
const piece = Buffer.alloc(4 * 1024 * 1024);
const found = new Set();
const unread = [];
let read = 0;

for (const line of readFileSync(`/proc/${pid}/maps`, "utf8").trim().split("\n")) {
  const [, start, end, rights, name] = line.match(/^(\w+)-(\w+) (\S+) \S+ \S+ \S+\s*(.*)$/);
  // The kernel's own pages, which no process writes.
  if (!rights.startsWith("r") || name === "[vvar]" || name === "[vvar_vclock]" || name === "[vsyscall]") continue;
  for (let at = BigInt(`0x${start}`); at < BigInt(`0x${end}`); ) {
    const left = BigInt(`0x${end}`) - at;
    const length = left < BigInt(piece.length) ? Number(left) : piece.length;
    let took = 0;
    try {
      took = readSync(memory, piece, 0, length, at);
    } catch {
      unread.push(name || line);
      break;
    }
    read += took;
    const held = piece.subarray(0, took);
    for (const { text, form, bytes } of forms) if (held.includes(bytes)) found.add(`${text}:${form}`);
    if (took < length || BigInt(took) === left) break;
    at += BigInt(took - overlap);
  }
}
process.stdout.write(`${JSON.stringify({ read, unread, found: [...found].sort() })}\n`);
