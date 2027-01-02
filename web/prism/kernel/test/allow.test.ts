// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { readFileSync, readdirSync } from "node:fs";
import { test } from "node:test";

import { may } from "../src/allow.ts";
import { ONCE } from "../src/confirm.ts";
import { families, files } from "./gathered.ts";

const catalog = new URL("../../../../contracts/catalog/", import.meta.url);

/** Every operation and stream of the catalog, with whether it is the kernel's alone, and whether HTTP's door alone takes it. */
function declared(): { name: string; stream: boolean; kernelOnly: boolean; http: boolean }[] {
  const names: { name: string; stream: boolean; kernelOnly: boolean; http: boolean }[] = [];
  for (const file of readdirSync(catalog)) {
    let stream = false;
    let name: string | undefined;
    for (const line of readFileSync(new URL(file, catalog), "utf8").split("\n")) {
      if (/^\S/.test(line)) stream = line.startsWith("streams:");
      name = /^ {2}([a-z_]+\.[a-z_]+):$/.exec(line)?.[1] ?? name;
      const kept = /^ {4}kernel_only: (true|false)$/.exec(line)?.[1];
      if (name && kept) names.push({ name, stream, kernelOnly: kept === "true", http: false });
      // It is written beneath who may call it, which names it.
      const last = names.at(-1);
      if (last && last.name === name && /^ {4}door: http$/.test(line)) last.http = true;
    }
  }
  return names;
}

test("the application may name exactly what the catalog does not keep to the kernel", () => {
  const names = declared();
  assert.deepEqual(
    names.filter(({ kernelOnly }) => kernelOnly).map(({ name }) => name).sort(),
    [
      "channel.create",
      "channel.pair",
      "channel.update",
      "door.allow",
      "door.expect",
      "invitation.create",
      "pairing.expect",
      "pairing.refuse",
      "session.changes",
      "session.end",
      "session.lock",
      "session.revoke",
      "session.revoke_others",
      "session.unlock",
      "session.whose",
      "share.audience",
      "share.create",
      "system.answers",
      "system.broaden",
      "system.card",
      "system.cards",
      "system.forget",
      "system.reenable",
      "system.settle",
      "vault.authorize",
      "vault.intake",
      "vault.put",
    ],
  );
  assert.equal(names.length, 163);
  for (const { name, stream, kernelOnly, http } of names) {
    assert.equal(stream ? may("streams", name) : may("operations", name), !kernelOnly, name);
    // Of those the application may name, the ones that no socket carries.
    assert.equal(may("http", name), http && !kernelOnly, name);
    // A stream is no operation, and an operation no stream.
    assert.equal(stream ? may("operations", name) : may("streams", name), false, name);
  }
});

test("a name the catalog has none of is refused", () => {
  for (const name of ["", "vault", "vault.read", "system.settle ", "SYSTEM.SETTLE", "constructor", "__proto__", "toString"]) {
    assert.equal(may("operations", name), false, name);
    assert.equal(may("streams", name), false, name);
  }
});

test("every family's list is gathered, and nothing is forwarded before they are", async () => {
  // One list for each file of the catalog, by its name.
  assert.deepEqual(files, readdirSync(catalog).map((file) => file.replace(/\.yaml$/, ".ts")).sort());
  assert.equal(families.length, files.length);
  const listed = families.flatMap((family) => [...(family.operations ?? []), ...(family.streams ?? [])]);
  assert.deepEqual(listed.toSorted(), declared().filter(({ kernelOnly }) => !kernelOnly).map(({ name }) => name).sort());

  // A kernel that was handed no list yet forwards nothing at all.
  const fresh: typeof import("../src/allow.ts") = await import(`${new URL("../src/allow.ts", import.meta.url).href}?before`);
  for (const name of listed) assert.equal(fresh.may("operations", name) || fresh.may("streams", name), false, name);
  fresh.gather(families);
  assert.ok(listed.every((name) => fresh.may("operations", name) || fresh.may("streams", name)));
});

test("what the home takes at HTTP's door alone is on a list of its own among those the application may name", async () => {
  const fresh: typeof import("../src/allow.ts") = await import(`${new URL("../src/allow.ts", import.meta.url).href}?http`);
  fresh.gather([{ operations: ["note.piece", "note.read"], http: ["note.piece"] }]);
  const on = (kind: "operations" | "http") => ["note.read", "note.piece"].map((name) => fresh.may(kind, name));
  assert.deepEqual([on("operations"), on("http")], [[true, true], [false, true]]);
  assert.equal(fresh.may("streams", "note.piece"), false);
});

test("every operation the catalog says is never replayed is sent once by the kernel", () => {
  const never: string[] = [];
  for (const file of readdirSync(catalog)) {
    let name: string | undefined;
    for (const line of readFileSync(new URL(file, catalog), "utf8").split("\n")) {
      name = /^ {2}([a-z_]+\.[a-z_]+):$/.exec(line)?.[1] ?? name;
      if (name && /^ {4}replay: never$/.test(line)) never.push(name);
    }
  }
  assert.deepEqual(never.toSorted(), [...ONCE].sort());
  // The application is forwarded none whose answer holds what is said once. What is typed into a program is answered with nothing.
  assert.deepEqual(never.filter((name) => may("operations", name)), ["program.input"]);
  // A pairing's code is drawn once.
  assert.ok(ONCE.has("channel.pair"));
});
