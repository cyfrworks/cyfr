// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Looks through all the memory of one process for some bytes. It reads
// them, {"<name>": "<hex>"}, from its input, and writes how many bytes the
// process has mapped, how many of them were read, what was not and the
// names of what it found. Whoever asks holds the first two to each other.
//
//   node scan.mjs <pid>

import { openSync, readFileSync, readSync } from "node:fs";
import { pathToFileURL } from "node:url";

const PIECE = 4 * 1024 * 1024;

/**
 * Searches `mappings`, [{start, end, name}], for `wanted`, {name: bytes}.
 * `read(into, length, at)` answers how many bytes it read, which may be
 * fewer than were asked for: the rest is asked for again until there is no
 * more to have, and what was never had is said.
 */
export const scan = (mappings, read, wanted) => {
  const overlap = Math.max(...Object.values(wanted).map((bytes) => bytes.length)) - 1;
  const piece = Buffer.alloc(PIECE);
  const seen = { mapped: 0, read: 0, unread: [], found: new Set() };
  for (const { start, end, name } of mappings) {
    seen.mapped += Number(end - start);
    // The end of what came before, which a match may have begun in.
    let tail = Buffer.alloc(0);
    for (let at = start; at < end; ) {
      const left = end - at;
      let took = 0;
      let why = "nothing more was read";
      try {
        took = read(piece, left < BigInt(PIECE) ? Number(left) : PIECE, at);
      } catch (error) {
        why = error.code ?? String(error);
      }
      if (took === 0) {
        seen.unread.push({ name, bytes: Number(left), why });
        break;
      }
      const held = Buffer.concat([tail, piece.subarray(0, took)]);
      for (const [name, bytes] of Object.entries(wanted)) if (held.includes(bytes)) seen.found.add(name);
      tail = held.subarray(Math.max(0, held.length - overlap));
      seen.read += took;
      at += BigInt(took);
    }
  }
  return { ...seen, found: [...seen.found].sort() };
};

/** What the input names, as `scan` takes it. */
export const wantedOf = (text) =>
  Object.fromEntries(Object.entries(JSON.parse(text)).map(([name, hex]) => [name, Buffer.from(hex, "hex")]));

// The kernel's own pages, which no process writes.
const KERNELS = new Set(["[vvar]", "[vvar_vclock]", "[vsyscall]"]);

if (import.meta.url === pathToFileURL(process.argv[1]).href) {
  const pid = process.argv[2];
  const wanted = wantedOf(readFileSync(0, "utf8"));
  const memory = openSync(`/proc/${pid}/mem`, "r");
  const mappings = readFileSync(`/proc/${pid}/maps`, "utf8")
    .trim()
    .split("\n")
    .map((line) => line.match(/^(\w+)-(\w+) (\S+) \S+ \S+ \S+\s*(.*)$/))
    .filter(([, , , rights, name]) => rights.startsWith("r") && !KERNELS.has(name))
    .map(([, start, end, , name]) => ({ start: BigInt(`0x${start}`), end: BigInt(`0x${end}`), name }));
  const seen = scan(mappings, (into, length, at) => readSync(memory, into, 0, length, at), wanted);
  process.stdout.write(`${JSON.stringify(seen)}\n`);
}
