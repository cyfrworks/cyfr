// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {mkdtempSync, readFileSync, rmSync} from "node:fs"
import {tmpdir} from "node:os"
import path from "node:path"
import {test} from "node:test"

import {Refused} from "../scripts/check-package.mjs"
import {APPLE, APP_ID, REHEARSAL, checkProfile, entitlements, ignoring, kindOf, signingInputs} from "../scripts/mac-sign.mjs"
import {run} from "../scripts/run.mjs"

const team = "AB12CD34EF"
const der = Buffer.from([0x30, 0x82, 0x01, 0x00]).toString("base64")
const secret = "s3cret-value-never-printed"
const p8 = "-----BEGIN PRIVATE KEY-----\nTUlHVEFnRUFNQk1HQnlxR1NNNDlBZ0VHQ0NxR1NNNDlBd0VIQkhrd2R3SUJBUVFn\n-----END PRIVATE KEY-----\n"
const keyId = "2X9R4HXF34"
const issuer = "57246542-96fe-1a63-e053-0824d011072a"
const real = {APPLE_CERTIFICATE: der, APPLE_CERTIFICATE_PASSWORD: secret, APPLE_SIGNING_IDENTITY: `Developer ID Application: CYFR Works Inc. (${team})`,
  APPLE_TEAM_ID: team, APPLE_PROVISIONING_PROFILE: der, APPLE_API_KEY: Buffer.from(p8).toString("base64"),
  APPLE_API_KEY_ID: keyId, APPLE_API_ISSUER: issuer}
const rehearsal = {CYFR_REHEARSAL_CERTIFICATE: der, CYFR_REHEARSAL_CERTIFICATE_PASSWORD: secret,
  CYFR_REHEARSAL_SIGNING_IDENTITY: `Developer ID Application: CYFR Rehearsal (${team})`, CYFR_REHEARSAL_TEAM_ID: team,
  CYFR_REHEARSAL_PROVISIONING_PROFILE: der}

// A refusal that names `name` and none of the inputs' values.
const refusal = (name) => (e) => e instanceof Refused && e.message.includes(name) &&
  !Object.values({...real, ...rehearsal}).some((v) => e.message.includes(v))

test("a distribution build takes every Apple input", () => {
  const got = signingInputs(real)
  assert.equal(got.identity, `CYFR Works Inc. (${team})`)
  assert.equal(got.team, team)
  assert.deepEqual(got.notary, {key: p8, keyId, issuer})
  assert.equal(got.rehearsed, false)
  assert.deepEqual(got.profile, Buffer.from(der, "base64"))
})

test("a distribution build refuses each missing Apple input, naming it and no value", () => {
  for (const name of APPLE) {
    for (const value of [undefined, ""]) {
      assert.throws(() => signingInputs({...real, [name]: value}), refusal(name), `${name}=${JSON.stringify(value)}`)
    }
  }
  assert.throws(() => signingInputs({...real, APPLE_TEAM_ID: "ab12-cd34"}),
    (e) => refusal("APPLE_TEAM_ID")(e) && !e.message.includes("ab12-cd34"))
  assert.throws(() => signingInputs({...real, APPLE_PROVISIONING_PROFILE: Buffer.from("<plist/>").toString("base64")}),
    refusal("APPLE_PROVISIONING_PROFILE"))
  assert.throws(() => signingInputs({...real, APPLE_CERTIFICATE: Buffer.from("PEM").toString("base64")}), refusal("APPLE_CERTIFICATE"))
  assert.throws(() => signingInputs({...real, APPLE_API_KEY: Buffer.from("not a key").toString("base64")}), refusal("APPLE_API_KEY"))
  assert.throws(() => signingInputs({...real, APPLE_API_KEY_ID: "short"}), refusal("APPLE_API_KEY_ID"))
  assert.throws(() => signingInputs({...real, APPLE_API_ISSUER: "not-a-uuid"}), refusal("APPLE_API_ISSUER"))
  // The Apple ID and its password are read by nothing.
  assert.deepEqual(signingInputs({...real, APPLE_ID: "someone@example.com", APPLE_PASSWORD: secret}).notary, {key: p8, keyId, issuer})
})

// The app's identifier is the company's, cyfrworks.com, for CYFR.
test("the app's identifier is com.cyfrworks.cyfr", () => {
  assert.equal(APP_ID, "com.cyfrworks.cyfr")
})

// The Apple inputs, exactly: the notary's team key, and no Apple ID.
test("the Apple inputs are the identity, the profile and the notary's team key", () => {
  assert.deepEqual(APPLE, ["APPLE_CERTIFICATE", "APPLE_CERTIFICATE_PASSWORD", "APPLE_SIGNING_IDENTITY", "APPLE_TEAM_ID",
    "APPLE_PROVISIONING_PROFILE", "APPLE_API_KEY", "APPLE_API_KEY_ID", "APPLE_API_ISSUER"])
})

test("a rehearsal takes its own inputs, refuses any Apple input beside them and notarises with nothing", () => {
  const got = signingInputs(rehearsal, {rehearse: true})
  assert.equal(got.rehearsed, true)
  assert.equal(got.notary, null)
  for (const name of REHEARSAL) assert.throws(() => signingInputs({...rehearsal, [name]: ""}, {rehearse: true}), refusal(name))
  for (const name of APPLE) {
    // Present at all, even empty, as a workflow sets a missing secret.
    assert.throws(() => signingInputs({...rehearsal, [name]: ""}, {rehearse: true}), refusal(name), name)
  }
  assert.throws(() => signingInputs({...rehearsal, ...real}, {rehearse: true}), (e) => APPLE.every((n) => refusal(n)(e)), "every Apple input")
  // Nor does a release build take a rehearsal's inputs for its own.
  assert.throws(() => signingInputs(rehearsal), refusal("APPLE_CERTIFICATE"))
})

const DOMAINS = "com.apple.developer.associated-domains"
const profile = (change = {}) => ({
  ProvisionsAllDevices: true, TeamIdentifier: [team], ExpirationDate: new Date("2027-11-23T00:00:00Z"),
  ...change,
  Entitlements: {"com.apple.application-identifier": `${team}.${APP_ID}`, "com.apple.developer.team-identifier": team,
    [DOMAINS]: "*", ...change.Entitlements}
})
const now = new Date("2026-11-23T00:00:00Z")

test("the app's Developer ID profile passes, authorising any domain, as Apple writes it, or the passkeys' own", () => {
  checkProfile(profile(), {team, now})
  for (const domains of [["*"], ["webcredentials:cyfr.run"]]) checkProfile(profile({Entitlements: {[DOMAINS]: domains}}), {team, now})
})

// The profile alpha.20 was signed with, and one made before the capability
// was turned on: whoever builds reads what to do about it.
test("a profile that does not authorise the passkeys' domain is refused, saying what to turn on and where the new one goes", () => {
  for (const domains of [undefined, [], ["webcredentials:example.com"], ["applinks:cyfr.run"]]) {
    assert.throws(() => checkProfile(profile({Entitlements: {"keychain-access-groups": [`${team}.*`], [DOMAINS]: domains}}), {team, now}),
      (e) => e instanceof Refused && /Associated Domains for com\.cyfrworks\.cyfr under Identifiers/.test(e.message) &&
        /APPLE_PROVISIONING_PROFILE/.test(e.message), String(domains))
  }
})

test("a wrong profile is refused", () => {
  const cases = {
    "a development profile": profile({ProvisionsAllDevices: undefined, ProvisionedDevices: ["00008103-000A"]}),
    "another team's": profile({TeamIdentifier: ["ZZ99ZZ99ZZ"]}),
    "another team's entitlement": profile({Entitlements: {"com.apple.developer.team-identifier": "ZZ99ZZ99ZZ"}}),
    "another app's": profile({Entitlements: {"com.apple.application-identifier": `${team}.com.cyfrworks.other`}}),
    "expired": profile({ExpirationDate: new Date("2026-11-22T23:59:59Z")}),
    "no expiry": profile({ExpirationDate: undefined})
  }
  for (const [name, p] of Object.entries(cases)) assert.throws(() => checkProfile(p, {team, now}), Refused, name)
  assert.throws(() => checkProfile(undefined, {team, now}), Refused, "nothing decoded")
})

test("only the app holds the passkeys' domain and the camera; the helpers hold V8's JIT; nothing holds another device", () => {
  const want = entitlements(team)
  assert.deepEqual(want.main, {"com.apple.security.cs.allow-jit": true, "com.apple.application-identifier": `${team}.${APP_ID}`,
    "com.apple.developer.team-identifier": team, [DOMAINS]: ["webcredentials:cyfr.run"], "com.apple.security.device.camera": true})
  assert.deepEqual(want.helper, {"com.apple.security.cs.allow-jit": true})
  assert.deepEqual(want.none, {})
  for (const dict of Object.values(want)) {
    assert.ok(!Object.keys(dict).some((k) => k !== "com.apple.security.device.camera" &&
      /device|personal-information|disable-library-validation|unsigned-executable/.test(k)))
  }
})

test("each signed file is the kind its place makes it", () => {
  const app = "/out/mac-arm64/CYFR.app"
  const kinds = {
    [app]: "main",
    [`${app}/Contents/MacOS/CYFR`]: "main",
    [`${app}/Contents/Frameworks/CYFR Helper.app`]: "helper",
    [`${app}/Contents/Frameworks/CYFR Helper (GPU).app/Contents/MacOS/CYFR Helper (GPU)`]: "helper",
    [`${app}/Contents/Frameworks/CYFR Helper (Plugin).app`]: "helper",
    [`${app}/Contents/Frameworks/CYFR Helper (Renderer).app/Contents/MacOS/CYFR Helper (Renderer)`]: "helper",
    [`${app}/Contents/Resources/cyfr`]: "none",
    [`${app}/Contents/Frameworks/Electron Framework.framework`]: "none",
    [`${app}/Contents/Frameworks/Electron Framework.framework/Versions/A/Helpers/chrome_crashpad_handler`]: "none",
    [`${app}/Contents/Frameworks/Squirrel.framework/Versions/A/Resources/ShipIt`]: "none",
    [`${app}/Contents/Frameworks/CYFR Helper (GPU).app/Contents/Info.plist`]: "none",
    [`${app}/Contents/Frameworks/CYFR Helper (Evil).app`]: "none"
  }
  for (const [file, kind] of Object.entries(kinds)) assert.equal(kindOf(app, file), kind, file)
  // The app as a temporary folder spelled with "//" names it, its files
  // as a walk joins them.
  for (const [file, kind] of Object.entries(kinds)) {
    assert.equal(kindOf("/out//mac-arm64/CYFR.app", file), kind, `${file} under an unnormalised app`)
    assert.equal(kindOf(app, file.replace("/out/", "/out//")), kind, `${file} unnormalised`)
  }
})

// Each step that could wait on a person, or on Apple, ends in a sentence
// within its bound, and what it started ends with it.
test("a tool that outlives its bound is refused, and everything it started is stopped", {skip: process.platform === "win32"}, async (t) => {
  const dir = mkdtempSync(path.join(tmpdir(), "cyfr-bound-"))
  t.after(() => rmSync(dir, {recursive: true, force: true}))
  const pid = path.join(dir, "pid")
  const started = Date.now()
  await assert.rejects(run("sh", ["-c", `sleep 30 & echo $! > ${pid}; wait`], {what: "the tool", seconds: 1}),
    (e) => e instanceof Refused && e.message === "the tool: did not finish in 1 seconds")
  assert.ok(Date.now() - started < 10000, "the bound held")
  assert.ok(gone(Number(readFileSync(pid, "utf8"))), "the tool's own child was stopped with it")
})

// A failed call has no output: its refusal is the sentence and the exit,
// and only an exit 0 gives anything back.
test("a call gives its output back only from an exit 0, and a call handed a secret gives back only what is read", {skip: process.platform === "win32"}, async () => {
  assert.deepEqual(await run("sh", ["-c", "echo said; echo told >&2"], {what: "x"}), {out: "said\n", err: "told\n"})
  await assert.rejects(run("sh", ["-c", "echo the secret; exit 3"], {what: "the call failed"}),
    (e) => e instanceof Refused && e.message === "the call failed: exit 3")
  assert.equal(await run("sh", ["-c", "echo the secret"], {what: "x", secret: true}), undefined)
  assert.equal(await run("sh", ["-c", "echo '{\"status\":\"ok\"}'"], {what: "x", secret: true, read: (out) => JSON.parse(out).status}), "ok")
  await assert.rejects(run("sh", ["-c", "echo not json"], {what: "the answer", secret: true, read: (out) => JSON.parse(out)}),
    (e) => e instanceof Refused && e.message === "the answer: its answer is not in the form it gives")
  await assert.rejects(run("cyfr-no-such-tool", [], {what: "the missing tool"}), (e) => e instanceof Refused && /could not be run$/.test(e.message))
})

// Electron's signing skips the cyfr the recipe signed first, and what
// electron-builder skips, through one function: an array would be dropped.
test("Electron's signing skips the signed cyfr and what electron-builder skips", () => {
  const app = "/out/mac-arm64/CYFR.app"
  const helper = `${app}/Contents/Resources/cyfr`
  const builders = (file) => file.endsWith(".kext")
  for (const given of [builders, [builders], undefined]) {
    const skip = ignoring(given, helper)
    assert.equal(typeof skip, "function")
    assert.equal(skip(helper), true)
    assert.equal(skip(`${app}/Contents/MacOS/CYFR`), false)
    assert.equal(skip(`${app}/Contents/Resources/cyfr.other`), false)
    if (given) assert.equal(skip(`${app}/Contents/Library/x.kext`), true)
  }
  assert.equal(ignoring(/\.kext$/, helper)(`${app}/a.kext`), true)
  // However either path is spelled.
  assert.equal(ignoring(undefined, "/out//mac-arm64/CYFR.app/Contents/Resources/cyfr")(helper), true)
  assert.equal(ignoring(undefined, helper)("/out/mac-arm64//CYFR.app/Contents/./Resources/cyfr"), true)
})

// Whether the process `pid` has ended within five seconds: a killed child
// lingers until whoever adopted it collects it, so this waits for that.
function gone(pid) {
  const until = Date.now() + 5000
  for (;;) {
    try {
      process.kill(pid, 0)
      const state = (() => { try { return readFileSync(`/proc/${pid}/stat`, "utf8").split(") ")[1]?.[0] } catch { return null } })()
      if (state === "Z") return true
    } catch (e) {
      if (e.code === "ESRCH") return true
      throw e
    }
    if (Date.now() > until) return false
    Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 50)
  }
}
