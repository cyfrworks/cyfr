// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The accounts of a proof's people: who each is at the account directory, and
// the keys they sign with, which their platform keeps for real people and a file
// of the proof's keeps here. An account begins with a recovery key, which adds a
// passkey, what its person signs in at a browser with, and a device's key.
//
// The file is one object, for this user alone: { directory, accounts }, each
// account by what the proof calls it, as { identifier, recovery, passkey,
// device, log }. Every key is unpadded base64url, a passkey as an authenticator
// is given one. `cyfr-fixture seed` reads it for whom to put in a home, and
// home.mjs signs with it. No home hears of an account from here: it is written to
// the directory's stand-in, as an account's own page writes it to a directory,
// and a home reads it there and verifies it.
//
//   node tests/lib/accounts.mjs < { file, directory, names, stand_in? }
//
// makes the accounts `names` where the file has none, writes them to the
// stand-in at `stand_in` if one is given, and answers one line, each name with
// its identifier.

import { createHash, createPrivateKey, generateKeyPairSync, randomBytes, sign } from "node:crypto";
import { existsSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

import { canonical } from "./home.mjs";

/** When every entry says it was made: nothing is decided by it. */
const MADE_AT = 1_790_000_000_000;
const WITHIN_MS = 10_000;

const b64 = (bytes) => Buffer.from(bytes).toString("base64url");
const sha256 = (bytes) => createHash("sha256").update(bytes).digest("hex");
const kidOf = (point) => `sha256:${sha256(Buffer.from(point, "base64url"))}`;

/** An Ed25519 key: what the file keeps of it, and what signs with it. */
function seeded() {
  const { privateKey } = generateKeyPairSync("ed25519");
  const { d: seed, x } = privateKey.export({ format: "jwk" });
  return { held: { kid: kidOf(x), seed, public: x }, key: privateKey };
}

function passkey() {
  const { d, x, y } = generateKeyPairSync("ec", { namedCurve: "P-256" }).privateKey.export({ format: "jwk" });
  const point = b64(Buffer.concat([Buffer.from([4]), Buffer.from(x, "base64url"), Buffer.from(y, "base64url")]));
  return { kid: kidOf(point), credential_id: b64(randomBytes(32)), private: d, public: point };
}

/** `log` with `changes` after it, each signed by the recovery key `signer`. */
function grown(log, signer, changes) {
  const all = [...log];
  for (const change of changes) {
    const entry = { protocol: "cyfr-identity/v2", seq: all.length, at: MADE_AT, signer: `recovery:${signer.held.kid}`, ...change };
    if (all.length > 0) entry.prev = `sha256:${sha256(all.at(-1))}`;
    entry.sig = b64(sign(null, Buffer.from(canonical(entry)), signer.key));
    all.push(canonical(entry));
  }
  return all;
}

const listsPasskey = (it) => ({ kid: it.kid, alg: "es256", kind: "passkey", pub: it.public, credential_id: it.credential_id });
const listsDevice = ({ held }) => ({ kid: held.kid, alg: "ed25519", kind: "device", pub: held.public });

/** A new account at `directory`, with its log as the directory is to serve it. */
export function draw(directory) {
  const [recovery, device, browser] = [seeded(), seeded(), passkey()];
  const log = grown([], recovery, [
    { kind: "genesis", directory, recovery: [recovery.held.public] },
    { kind: "add_key", key: listsPasskey(browser) },
    { kind: "add_key", key: listsDevice(device) },
  ]);
  return { identifier: `per_${sha256(log[0])}`, recovery: recovery.held, passkey: browser, device: device.held, log };
}

/** Every account `file` holds, by its name, each with its directory; none for a file that is not there. */
export function accountsIn(file) {
  if (!existsSync(file)) return {};
  const { directory, accounts } = JSON.parse(readFileSync(file, "utf8"));
  return Object.fromEntries(Object.entries(accounts).map(([name, account]) => [name, { ...account, name, directory }]));
}

/** The accounts `names` at `directory`, made and kept in `file` where it has none of that name. */
export function accountsOf(file, directory, names) {
  const held = existsSync(file) ? JSON.parse(readFileSync(file, "utf8")) : { directory, accounts: {} };
  if (held.directory !== directory) throw new Error(`the accounts of ${file} are at ${held.directory}`);
  const wrong = names.find((name) => !/^[a-z0-9-]{1,64}$/.test(name));
  if (wrong !== undefined) throw new Error(`${JSON.stringify(wrong)} is no name of an account`);
  const missing = names.filter((name) => !Object.hasOwn(held.accounts, name));
  for (const name of missing) held.accounts[name] = draw(directory);
  if (missing.length > 0) keep(file, held);
  const all = accountsIn(file);
  return names.map((name) => all[name]);
}

/** Writes `held` to `file`: whole or not at all, and before anybody hears of the accounts in it, for a log whose keys are lost is nobody's. */
function keep(file, held) {
  const part = `${file}.part-${process.pid}`;
  writeFileSync(part, JSON.stringify(held), { mode: 0o600, flag: "wx" });
  renameSync(part, file);
}

/** The account `name` of `file` once its person replaced everything of it, by its recovery key: with another of that, another passkey and another device's key, and with none of those before. */
export function replaced(file, name) {
  const held = JSON.parse(readFileSync(file, "utf8"));
  const before = held.accounts[name];
  const signer = { held: before.recovery, key: createPrivateKey({ key: { kty: "OKP", crv: "Ed25519", d: before.recovery.seed, x: before.recovery.public }, format: "jwk" }) };
  const [recovery, device, browser] = [seeded(), seeded(), passkey()];
  const anew = grown(before.log, signer, [{ kind: "recover", keys: [], recovery: [recovery.held.public] }]);
  const log = grown(anew, recovery, [
    { kind: "add_key", key: listsPasskey(browser) },
    { kind: "add_key", key: listsDevice(device) },
  ]);
  held.accounts[name] = { ...before, recovery: recovery.held, passkey: browser, device: device.held, log };
  keep(file, held);
  return accountsIn(file)[name];
}

/** Has the stand-in at `url` hold the whole log of `account`. What it holds already it answers as it did before. */
export async function published(url, account) {
  const { protocol, hostname, origin } = new URL(url);
  // cyfr.run holds real people's accounts, and is never written to.
  if (protocol !== "http:" || !/^127(\.\d{1,3}){3}$/.test(hostname)) throw new Error(`the stand-in ${url} is not on this machine`);
  for (const [seq, entry] of account.log.entries()) {
    const path = seq === 0 ? "register" : `${account.identifier}/append`;
    // What was looked at above is all that is written to, wherever it points.
    const asked = { method: "POST", redirect: "error", headers: { "content-type": "application/json" }, body: entry, signal: AbortSignal.timeout(WITHIN_MS) };
    const answer = await fetch(`${origin}/directory/v1/${path}`, asked);
    const said = await answer.text();
    if (answer.status !== 200) throw new Error(`the stand-in did not take entry ${seq} of ${account.identifier}: ${answer.status} ${said}`);
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try {
    const { file, directory, names, stand_in } = JSON.parse(readFileSync(0, "utf8"));
    const accounts = accountsOf(file, directory, names);
    if (stand_in) for (const account of accounts) await published(stand_in, account);
    console.log(JSON.stringify(Object.fromEntries(accounts.map(({ name, identifier }) => [name, identifier]))));
  } catch (why) {
    console.error(`accounts: ${why.message}`);
    process.exit(1);
  }
}
