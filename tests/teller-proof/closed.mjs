// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Check every form the custody proof looks for, including base64 at
// each offset. File names and logs count too. No contents on failure.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { pathToFileURL } from "node:url";
import { inventory } from "../../crates/teller/tests/custody-proof/scan.mjs";

export function clean(buffer, wanted, where) {
  for (const [name, bytes] of Object.entries(wanted)) {
    assert.ok(!buffer.includes(bytes), where + " contains " + name);
  }
}
// `kept`, {name: bytes}, is what the home's folder has to hold for the search
// to be one of what the home keeps: its files by their names, and a row it
// wrote that is no secret.
export function files(dir, wanted, kept) {
  const { error, status, stdout: data, stderr } = spawnSync("tar", ["-cf", "-", "-C", dir, "."], { maxBuffer: 128 << 20 });
  // A home that runs writes on as it is read, which tar says with 1. Nothing else may be missing.
  const went = (line) => /: (file changed as we read it|File removed before we read it)$/.test(line);
  const said = stderr?.toString().split("\n").filter(Boolean) ?? [];
  assert.ok(!error && (status === 0 || (status === 1 && said.every(went))), "home cannot be read: " + (error ?? said.join("; ")));
  for (const [name, bytes] of Object.entries(kept)) assert.ok(data.includes(bytes), "home holds no " + name);
  clean(data, wanted, "home");
}

if (import.meta.url === pathToFileURL(process.argv[1]).href) {
  const dir = process.argv[2];
  const wanted = inventory(JSON.parse(readFileSync(dir + "/canaries")));
  // A home that closed well may have removed its write-ahead log.
  files(dir + "/cell/home", wanted, { "home.db": "./home.db\0", "planted row": readFileSync(dir + "/planted") });
  let firstActivation;
  for (const pass of ["first", "second"]) {
    for (const role of ["boot", "teller", "locus"]) {
      const file = role + "-" + pass + ".log";
      const data = readFileSync(dir + "/cell/" + file);
      const lines = data.toString().split("\n");
      const start = lines.findLastIndex((line) => role === "boot"
        ? line.startsWith('{"t":"ready",')
        : line === "custody " + pass + " " + role + " start");
      const stop = lines.findLastIndex((line) => role === "boot"
        ? line.startsWith('{"t":"exit",')
        : line === "custody " + pass + " " + role + " stop");
      assert.ok(start >= 0, file + " lacks its start line");
      assert.ok(stop > start, file + " lacks its stop line");
      if (role === "boot") {
        let ready;
        try {
          ready = JSON.parse(lines[start]);
        } catch {
          assert.fail(file + " has a malformed ready line");
        }
        assert.ok(typeof ready.activation === "string" && ready.activation.length > 0,
          file + " lacks its activation");
        if (pass === "first") {
          firstActivation = ready.activation;
        } else {
          assert.ok(ready.activation !== firstActivation, file + " repeats the first activation");
        }
      } else if (role === "locus") {
        assert.ok(lines.slice(start + 1, stop).some((line) => line.startsWith("[Locus] runtime ready on ")),
          file + " lacks its readiness line");
      }
      clean(data, wanted, file);
    }
  }
}
