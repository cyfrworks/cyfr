// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// An update, for proof.mjs: an app of the same sources that says it is of an
// older version, and trusts the test key of the updates, becomes the package
// that is proven, and keeps its account and its homes. What is not signed as
// that release's app for this system is not taken, and what is no newer is not
// offered. GitHub is stood in for (`releases.mjs`), and nothing else.

import assert from "node:assert/strict";
import { createHash, createPrivateKey, generateKeyPairSync, sign } from "node:crypto";
import { mkdir, readFile, rm, writeFile } from "node:fs/promises";
import { basename, extname, join } from "node:path";
import { fileURLToPath } from "node:url";

import { until } from "./waits.mjs";
import { run } from "../slice-proof/stack.mjs";
import { pages, SAYS } from "./pages.mjs";

const ROOT = fileURLToPath(new URL("../..", import.meta.url));
const NAMES = JSON.parse(await readFile(join(ROOT, "contracts/vectors/app_packages.json"), "utf8"));
const HERE = { linux: { x64: "linux-amd64", arm64: "linux-arm64" }, darwin: { arm64: "macos-arm64" }, win32: { x64: "windows-x64", arm64: "windows-arm64" } }[process.platform][process.arch];
const wait = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/** What the update to `version` is for `system`: its file's name, and what a release calls it. A system that installs packages of two kinds has one for each, by the ending `kind`. */
function named(version, kind, system) {
  const its = Object.entries(NAMES.systems.find((it) => it.system === system).updates);
  const [target, name] = its.find(([, name]) => name.endsWith(kind)) ?? its[0];
  return { target, file: name.replace(NAMES.version, version) };
}

/** The test key of the updates, and the id by which an app knows a signature of it, both as `scripts/release/app.py` has them. */
async function testKey() {
  const asked = `import runpy; its = runpy.run_path("scripts/release/app.py"); print(its["TEST"].hex(), its["TEST_PUBLIC"])`;
  const { stdout } = await run(process.platform === "win32" ? "python" : "python3", ["-I", "-c", asked], { cwd: ROOT });
  const [secret, half] = stdout.toString().trim().split(" ");
  const [, held] = Buffer.from(half, "base64").toString().split("\n");
  return { key: createPrivateKey({ key: Buffer.from(secret, "hex"), format: "der", type: "pkcs8" }), id: Buffer.from(held, "base64").subarray(2, 10) };
}

/** A signature as minisign makes it: that `bytes` are the file `file` of `version`. */
function signed({ key, id }, bytes, file, version) {
  const made = sign(null, createHash("blake2b512").update(bytes).digest(), key);
  const comment = `file:${file}\tversion:${version}`;
  const whole = sign(null, Buffer.concat([made, Buffer.from(comment)]), key);
  const lines = ["untrusted comment: a signature of the proof's", Buffer.concat([Buffer.from("ED"), id, made]).toString("base64"), `trusted comment: ${comment}`, whole.toString("base64"), ""];
  return Buffer.from(lines.join("\n")).toString("base64");
}

/** `package` is what the proven package's app is updated by, `older` the package of the older app, and `hosts` its person's homes. */
export async function update(desk, { packaged, older }, hosts, said) {
  const { folder, asked } = desk.releases;
  const app = pages(desk);
  const newer = await desk.version();
  const kind = extname(packaged);
  // A Windows for ARM runs the package for x64 as well, whose name says which system it is for. One made here is for this.
  const { system } = NAMES.systems.find((it) => basename(packaged, kind).endsWith(`-${it.system}`)) ?? { system: HERE };
  const bytes = await readFile(packaged.replace(/\.dmg$/, ".app.tar.gz"));
  const ours = await testKey();
  const { file, target } = named(newer, kind, system);
  /** Has GitHub's newest release be `version`, whose file for this system is `bytes`, signed so. */
  async function releases(version, bytes, signature) {
    const { file } = named(version, kind, system);
    await rm(join(folder, version), { recursive: true, force: true });
    await mkdir(join(folder, version), { recursive: true });
    await writeFile(join(folder, version, file), bytes);
    await writeFile(join(folder, version, "latest.json"), JSON.stringify({ version, platforms: { [target]: { signature, url: `${NAMES.downloads}/${version}/${file}` } } }));
    const assets = [file, "latest.json"].map((name) => ({ name, state: "uploaded" }));
    await writeFile(join(folder, "releases.json"), JSON.stringify([{ tag_name: version, draft: false, prerelease: version.includes("-"), assets }]));
  }
  const times = async (what) => (await asked()).split("\n").filter((line) => line.endsWith(what)).length;
  /** It has asked for `what` once more since there were `before`. */
  const asksFor = (what, before) => until(`the app asking for ${what}`, async () => (await times(what)) > before);
  const LIST = "/releases";
  /** Opened, it is at its home without a question, and has looked for a newer release. */
  async function comesBack(does) {
    const before = await times(LIST);
    await does();
    await asksFor(LIST, before);
  }
  const isHome = () => until("a home of its person's", async () => hosts.some((host) => shown.includes(SAYS.live(host))) || ((shown = await desk.shows()), false));
  let shown = "";

  await desk.removes?.();
  await desk.installs(older);
  const own = await desk.version();
  assert.notEqual(own, newer);
  await releases(own, await readFile(older), "");
  await comesBack(() => desk.opens());
  await isHome();
  await wait(2000);
  assert.ok(!(await desk.shows()).includes(SAYS.update), "it offers what is no newer");
  await desk.closes();

  const stranger = { key: generateKeyPairSync("ed25519").privateKey, id: ours.id };
  const other = named(newer, kind, NAMES.systems.find((it) => it.system !== system).system).file;
  const old = named(own, kind, system).file;
  const changed = Buffer.from(bytes);
  changed[changed.length >> 1] ^= 1;
  const REFUSED = {
    "signed by another key": [bytes, signed(stranger, bytes, file, newer)],
    "changed after it was signed": [changed, signed(ours, bytes, file, newer)],
    "not signed": [bytes, ""],
    "the app of another system": [bytes, signed(ours, bytes, other, newer)],
    "an older release's under the newer one's number": [bytes, signed(ours, bytes, old, own)],
  };
  const [first] = Object.values(REFUSED);
  await releases(newer, ...first);
  await comesBack(() => desk.opens());
  await desk.sees(`${SAYS.update}${newer}?`);
  await desk.picture("asks-to-update");
  for (const [what, [its, signature]] of Object.entries(REFUSED)) {
    await releases(newer, its, signature);
    const before = await times("/latest.json");
    await app.updates();
    await asksFor("/latest.json", before);
    await desk.sees(SAYS.notTaken);
    await desk.sees(SAYS.update);
    assert.equal(await desk.version(), own, `it became what is ${what}`);
  }
  await desk.picture("refuses-the-update");
  said(`an app of ${own} is offered nothing that is no newer, and takes no update to ${newer} that is ${Object.keys(REFUSED).join(", ")}`);

  await releases(newer, bytes, signed(ours, bytes, file, newer));
  await comesBack(async () => {
    await app.updates();
    await desk.updates?.();
    await until("the newer version in its place", async () => (await desk.version()) === newer, 120_000);
  });
  shown = "";
  await isHome();
  await wait(2000);
  const says = await desk.shows();
  assert.ok(![SAYS.update, SAYS.signIn, `heading: ${SAYS.signedOut}`].some((its) => says.includes(its)), "what runs is still the older one, or has lost its account");
  await app.isUpdated(newer);
  await app.looksAtHomes();
  for (const host of hosts) await desk.sees(host);
  await desk.picture("updated");
  said(`it becomes the ${newer} that its key signed, asks nobody to sign in, and has its homes`);
}
