// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { readFileSync, readdirSync } from "node:fs";
import { test } from "node:test";

import { mayCall, mayRead } from "../src/allow.ts";
import { ONCE } from "../src/confirm.ts";

const catalog = new URL("../../../../contracts/catalog/", import.meta.url);

/** Every operation and stream of the catalog, with whether it is the kernel's alone. */
function declared(): { name: string; stream: boolean; kernelOnly: boolean }[] {
  const names = [];
  for (const file of readdirSync(catalog)) {
    let stream = false;
    let name: string | undefined;
    for (const line of readFileSync(new URL(file, catalog), "utf8").split("\n")) {
      if (/^\S/.test(line)) stream = line.startsWith("streams:");
      name = /^ {2}([a-z_]+\.[a-z_]+):$/.exec(line)?.[1] ?? name;
      const kept = /^ {4}kernel_only: (true|false)$/.exec(line)?.[1];
      if (name && kept) names.push({ name, stream, kernelOnly: kept === "true" });
    }
  }
  return names;
}

test("a lower ring may name exactly what the catalog does not keep to the kernel", () => {
  const names = declared();
  assert.deepEqual(
    names.filter(({ kernelOnly }) => kernelOnly).map(({ name }) => name).sort(),
    [
      "channel.pair",
      "key.create",
      "pairing.readmit",
      "session.end",
      "session.lock",
      "share.audience",
      "share.create",
      "system.answers",
      "system.cards",
      "system.forget",
      "system.settle",
      "vault.authorize",
      "vault.intake",
      "vault.put",
    ],
  );
  assert.equal(names.length, 38);
  for (const { name, stream, kernelOnly } of names) {
    assert.equal(stream ? mayRead(name) : mayCall(name), !kernelOnly, name);
    // A stream is no operation, and an operation no stream.
    assert.equal(stream ? mayCall(name) : mayRead(name), false, name);
  }
});

test("a name the catalog has none of is refused", () => {
  for (const name of ["", "vault", "vault.read", "system.settle ", "SYSTEM.SETTLE", "constructor", "__proto__", "toString"]) {
    assert.equal(mayCall(name), false, name);
    assert.equal(mayRead(name), false, name);
  }
});

test("every generated list is read", () => {
  const source = readFileSync(new URL("../src/allow.ts", import.meta.url), "utf8");
  for (const file of readdirSync(new URL("../src/gen/allow/", import.meta.url))) {
    const family = file.replace(/\.ts$/, "");
    assert.ok(source.includes(`import * as ${family} from "./gen/allow/${file}";`), file);
    assert.match(source, new RegExp(`const families = \\[[^\\]]*\\b${family}\\b`), file);
  }
});

test("every operation the catalog says is never replayed is sent once by the kernel", () => {
  for (const file of readdirSync(catalog)) {
    let name: string | undefined;
    for (const line of readFileSync(new URL(file, catalog), "utf8").split("\n")) {
      name = /^ {2}([a-z_]+\.[a-z_]+):$/.exec(line)?.[1] ?? name;
      if (name && /^ {4}replay: never$/.test(line)) assert.ok(ONCE.has(name), name);
    }
  }
  // A pairing's code is drawn once, whatever this checkout's catalog says of it yet.
  assert.ok(ONCE.has("channel.pair"));
});
