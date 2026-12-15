// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Which processes the installed app's smoke takes for the app's
// (tests/desktop-proof/native/processes.sh), over a Windows machine's list
// given as it prints it: `PID PARENT STARTED NAME: COMMAND LINE`.

import assert from "node:assert/strict"
import {spawnSync} from "node:child_process"
import {test} from "node:test"
import {fileURLToPath} from "node:url"

const script = fileURLToPath(new URL("../../../../tests/desktop-proof/native/processes.sh", import.meta.url))

// Windows' own bash may be another system's; the rule is the same there.
const options = {skip: process.platform === "win32"}

// Its input is nothing: a bash whose input is a socket, as Node's pipe is,
// reads the account's .bashrc.
const stdio = ["ignore", "pipe", "pipe"]

// `call` of the script's functions, with `table` as the system's list, or
// with a list that fails where there is none.
function ask(call, table, env = {}) {
  const list = table ? 'printf "%s\\n" "$TABLE"' : "false"
  const r = spawnSync("bash", ["-c", `set -uo pipefail; . "$SCRIPT"; procs() { ${list}; }; ${call}`],
    {env: {PATH: process.env.PATH, SCRIPT: script, TABLE: (table ?? []).join("\n"), ...env}, encoding: "utf8", stdio})
  assert.equal(r.stderr, "")
  return {status: r.status, rows: r.stdout.split("\n").filter(Boolean).sort()}
}

// The app was given 8000, the id of the session manager that had started
// Windows' own sign-in processes and ended.
const SYSTEM = [
  "4 0 0 System: ",
  "8016 8000 1000 csrss.exe: ",
  "8064 8000 1001 winlogon.exe: winlogon.exe {F481E059}",
  "8136 8064 1002 dwm.exe: \"dwm.exe\"",
  // Its parent ended too, and the app's renderer was given that id.
  "1524 8200 1003 wsl.exe: C:\\Windows\\system32\\wsl.exe --update"
]
const APP = [
  "8200 8000 5001 CYFR.exe: C:\\CYFR\\CYFR.exe --type=renderer",
  "8300 8000 5000 cyfr.exe: C:\\CYFR\\resources\\cyfr.exe desktop-serve",
  "8400 8300 5002 docker.exe: docker version"
]
const ROOT = "8000 7000 5000 CYFR.exe: C:\\CYFR\\CYFR.exe"

test("the processes below the app are those it started, never ones an ended process of its id did", options, () => {
  const r = ask("descendants 8000", [...SYSTEM, ROOT, ...APP])
  assert.deepEqual(r, {status: 0, rows: [...APP].sort()})
})

test("an app that is not in the list, or a list that failed, names no process and fails", options, () => {
  assert.deepEqual(ask("descendants 8000", SYSTEM), {status: 1, rows: []})
  assert.deepEqual(ask("descendants 8000", null), {status: 1, rows: []})
  assert.deepEqual(ask('still "$ROWS"', null, {ROWS: APP[0]}), {status: 1, rows: []})
})

test("a process of the app still runs while its id and its start do, and is named with its parent and command line", options, () => {
  const ROWS = APP.join("\n")
  const reused = "8200 600 9000 svchost.exe: svchost.exe -k netsvcs"
  assert.deepEqual(ask('still "$ROWS"', [...SYSTEM, reused, APP[1]], {ROWS}), {status: 0, rows: [APP[1]]})
  assert.deepEqual(ask('still "$ROWS"', [...SYSTEM, reused], {ROWS}), {status: 0, rows: []})
  assert.deepEqual(ask('still ""', SYSTEM), {status: 0, rows: []})
})

test("the system's own list reads as rows, a child below the process that started it", options, () => {
  const r = spawnSync("bash", ["-c", 'set -uo pipefail; OS=unix; . "$SCRIPT"; sleep 30 & echo "$! $$ 0"; descendants $$ | grep "^$! "; kill $!'],
    {env: {PATH: process.env.PATH, SCRIPT: script}, encoding: "utf8", stdio})
  const [child, row] = r.stdout.split("\n")
  assert.ok(row.startsWith(child + " "), r.stdout)
})
