// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Check every form the custody proof looks for, including base64 at
// each offset. File names and logs count too. No contents on failure.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { execFileSync } from "node:child_process";
import { pathToFileURL } from "node:url";
import { inventory } from "../../crates/teller/tests/custody-proof/scan.mjs";

export function clean(buffer, wanted, where) {
  for (const [name, bytes] of Object.entries(wanted)) {
    assert.ok(!buffer.includes(bytes), where + " contains " + name);
  }
}
export function files(dir, wanted) {
  const data = execFileSync("tar", ["-cf", "-", "-C", dir, "."], { maxBuffer: 128 << 20 });
  assert.ok(data.includes("./home.db\0"));
  clean(data, wanted, "home");
}

if (import.meta.url === pathToFileURL(process.argv[1]).href) {
  const dir = process.argv[2];
  const wanted = inventory(JSON.parse(readFileSync(dir + "/canaries")));
  files(dir + "/cell/home", wanted);
  for (const file of ["boot.log", "locus.log"]) clean(readFileSync(dir + "/cell/" + file), wanted, file);
}
