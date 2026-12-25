// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Looks through all the memory of one process for some bytes. It reads
// them, {"<name>": "<hex>"}, from its input, and writes how many bytes the
// process has mapped, how many of them were read, how many are guard pages,
// what was neither, whether that is the whole of it and the names of what it
// found.
//
//   node scan.mjs <pid>
//
// It also names what to look for: every form the secrets in its input,
// {"<name>": "<text>"}, could be held or written in, as it reads them.
//
//   node scan.mjs forms

import { openSync, readFileSync, readSync } from "node:fs";
import { pathToFileURL } from "node:url";

const PIECE = 4 * 1024 * 1024;
const PAGE = 4096n;

/**
 * Searches `mappings`, [{start, end, name}], for `wanted`, {name: bytes}.
 * `read(into, length, at)` answers how many bytes it read, which may be
 * fewer than were asked for: the rest is asked for again until there is no
 * more to have, and what was never had is said. A page `isGuard` says is a
 * guard is stepped over: the kernel keeps nothing in one, for the process
 * either.
 */
export const scan = (mappings, read, wanted, isGuard = () => false) => {
  const overlap = Math.max(...Object.values(wanted).map((bytes) => bytes.length)) - 1;
  const piece = Buffer.alloc(PIECE);
  const seen = { mapped: 0, read: 0, guarded: 0, unread: [], found: new Set() };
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
      if (took === 0 && isGuard(at)) {
        seen.guarded += Number(PAGE);
        at += PAGE;
        tail = Buffer.alloc(0);
        continue;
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
  const whole = seen.mapped > 0 && seen.read + seen.guarded === seen.mapped && seen.unread.length === 0;
  return { ...seen, whole, found: [...seen.found].sort() };
};

/** Every form each of `texts`, {name: text}, could be held or written in, each by its name: {name: bytes}. */
export const inventory = (texts) => {
  const forms = {};
  for (const [name, text] of Object.entries(texts)) {
    const raw = Buffer.from(text);
    const percent = encodeURIComponent(text);
    Object.assign(forms, {
      [`${name} as it is`]: raw,
      [`${name} in UTF-16`]: Buffer.from(text, "utf16le"),
      [`${name} in hex`]: Buffer.from(raw.toString("hex")),
      [`${name} in upper-case hex`]: Buffer.from(raw.toString("hex").toUpperCase()),
      [`${name} percent encoded`]: Buffer.from(percent),
      [`${name} percent encoded in lower case`]: Buffer.from(percent.replace(/%../g, (found) => found.toLowerCase())),
    });
    // Base64 of a text that has the secret in it depends on how many bytes
    // come before: these are the characters that are its own.
    for (const before of [0, 1, 2]) {
      const encoded = Buffer.concat([Buffer.alloc(before), raw]).toString("base64").replace(/=+$/, "");
      const whole = encoded.slice([0, 2, 3][before], encoded.length - Number((before + raw.length) % 3 !== 0));
      forms[`${name} in base64 after ${before}`] = Buffer.from(whole);
      forms[`${name} in URL base64 after ${before}`] = Buffer.from(whole.replaceAll("+", "-").replaceAll("/", "_"));
    }
  }
  return forms;
};

/** `wanted` as text that `wantedOf` reads. */
export const written = (wanted) =>
  JSON.stringify(Object.fromEntries(Object.entries(wanted).map(([name, bytes]) => [name, bytes.toString("hex")])));

/** What the input names, as `scan` takes it. */
export const wantedOf = (text) =>
  Object.fromEntries(Object.entries(JSON.parse(text)).map(([name, hex]) => [name, Buffer.from(hex, "hex")]));

// The kernel's own pages, which no process writes.
const KERNELS = new Set(["[vvar]", "[vvar_vclock]", "[vsyscall]"]);

/** Searches the memory of the process `pid` for `wanted`. */
const searched = (pid, wanted) => {
  const memory = openSync(`/proc/${pid}/mem`, "r");
  const mappings = readFileSync(`/proc/${pid}/maps`, "utf8")
    .trim()
    .split("\n")
    .map((line) => line.match(/^(\w+)-(\w+) (\S+) \S+ \S+ \S+\s*(.*)$/))
    .filter(([, , , rights, name]) => rights.startsWith("r") && !KERNELS.has(name))
    .map(([, start, end, , name]) => ({ start: BigInt(`0x${start}`), end: BigInt(`0x${end}`), name }));
  // What the kernel says of each page, 8 bytes to one: bit 58 is a guard's.
  const pages = openSync(`/proc/${pid}/pagemap`, "r");
  const isGuard = (at) => {
    const page = Buffer.alloc(8);
    readSync(pages, page, 0, 8, (at / PAGE) * 8n);
    return ((page.readBigUInt64LE() >> 58n) & 1n) === 1n;
  };
  return scan(mappings, (into, length, at) => readSync(memory, into, 0, length, at), wanted, isGuard);
};

if (import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [, , asked] = process.argv;
  const input = readFileSync(0, "utf8");
  if (asked === "forms") process.stdout.write(`${written(inventory(JSON.parse(input)))}\n`);
  else process.stdout.write(`${JSON.stringify(searched(asked, wantedOf(input)))}\n`);
}
