// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The two checked-in components, their WIT, and functions documents
// derived from those bytes by Compendium's component::read. A real pull
// recomputes and compares every function before installing either one.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash, generateKeyPairSync, sign } from "node:crypto";
import { readFileSync } from "node:fs";
import { token, destination, confirmed } from "./home.mjs";

const PROBE = {
  caps: {
    egress: { domains: ["recipient.test"], methods: ["GET"] },
    storage: { paths: ["data/"], actions: ["delete"] },
  },
  needs: {
    bearer: { type: "api_key:recipient.test", reason: "Send the test request", fields: ["attached"],
      hosts: ["recipient.test"], attach: { in: "header", name: "Authorization", template: "Bearer {value}" } },
    size: { type: "api_key:measure", reason: "Report the size", fields: ["value"] },
  },
};
const QUESTION = { asks: ["delete_table", "delete_rows"] };
const imageType = "application/vnd.oci.image.manifest.v1+json";
const bundle = "application/vnd.dev.sigstore.bundle.v0.3+json";
const json = (body) => Buffer.from(JSON.stringify(body));
const registry = "https://registry.test";

export async function install({ alice, hosts }, ...probes) {
  const { publicKey, privateKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const signer = publicKey.export({ format: "pem", type: "spki" });
  const paths = new Map();
  const value = token();
  const { entry: credential } = await alice.stores({ name: "Registry", kind: "registry", fields: { value }, destination: destination(["registry.test"], ["GET", "HEAD"]) });
  hosts.set("registry.test", (req, res) => {
    assert.ok(req.headers.authorization === "Bearer " + value);
    const part = paths.get(req.url);
    assert.ok(part, req.url);
    res.writeHead(200, { "docker-content-digest": part.digest, "content-type": part.mediaType, "content-length": part.bytes.length });
    res.end(part.bytes);
  });
  await confirmed(alice, "registry.add", { address: registry, entry: credential });
  const { registries: { revision: seen, registries } } = await alice.call("registry.inspect", {});
  await alice.call("registry.set", { seen, registries, namespaces: [{ namespace: "proof", registry, signer }] });
  for (const probe of probes) {
    const name = probe.replaceAll("_", "-");
    const version = "1.0.0";
    const root = "/v2/proof/r/" + name + "/";
    const source = "tests/wasm/" + probe;
    const put = (mediaType, bytes, folder = "blobs/") => {
      const digest = "sha256:" + createHash("sha256").update(bytes).digest("hex");
      paths.set(root + folder + digest, { mediaType, digest, bytes });
      return { mediaType, digest, size: bytes.length };
    };
    const manifest = (spec) => put(imageType, json({ schemaVersion: 2, mediaType: imageType, ...spec }), "manifests/");
    const config = { publisher: "proof", name, version, ...(probe === "probe" ? PROBE : QUESTION) };
    const image = manifest({
      artifactType: "application/vnd.cyfr.entry.v1",
      config: put("application/vnd.cyfr.manifest.v1+json", json(config)),
      layers: [
        put("application/vnd.cyfr.reagent.v1+wasm", readFileSync(source + "/" + probe + ".wasm")),
        put("application/vnd.cyfr.wit.v1.tar+gzip", execFileSync("tar", ["-czf", "-", "-C", source + "/wit", "."])),
        put("application/vnd.cyfr.functions.v1+json", readFileSync("tests/teller-proof/" + probe + ".json")),
      ],
    });
    const tag = paths.get(root + "manifests/" + image.digest);
    paths.set(root + "manifests/" + version, tag);
    const signature = sign("sha256", tag.bytes, privateKey).toString("base64");
    const signed = manifest({
      artifactType: bundle, subject: image,
      config: put("application/vnd.oci.empty.v1+json", json({})),
      layers: [put(bundle, json({ mediaType: bundle, messageSignature: { signature } }))],
    });
    const index = json({ schemaVersion: 2, manifests: [{ ...signed, artifactType: bundle }] });
    paths.set(root + "referrers/" + image.digest, { bytes: index, digest: "sha256:" + createHash("sha256").update(index).digest("hex"), mediaType: "application/vnd.oci.image.index.v1+json" });
    const entry = "r:proof." + name + ":" + version;
    const { pulled } = await alice.call("entry.pull", { entry });
    assert.deepEqual(pulled, { entry, registry, digest: image.digest, signed: true });
    assert.ok((await alice.call("entry.activate", { entry })).activated);
    console.log("ok  verified and activated", entry);
  }
}

export const sizes = (op) => ({ entry: "r:proof.probe", function: "test:probe/api@0.1.0#sizes", input: { ops: [op] } });
export const fetchSize = sizes({ fetch: { method: "get", url: "https://recipient.test/read", headers: [], body: "", fill: 0, connection: "bearer", end: true } });
/** Reads the secret, says once that was answered, and goes on for `ms` more before it answers what it read. */
export const reads = (ms) => ({ entry: "r:proof.probe", function: "test:probe/api@0.1.0#in-turn", input: { ops: [{ secret: "value" }, { emit: JSON.stringify({ read: true }) }, { sleep: ms }] } });

export async function start({ alice, sync, cards }, args) {
  const from = cards.here;
  const { started: { run } } = await alice.call("run.start", args);
  const events = sync.sub("run.events", { run });
  return {
    async pending() {
      const state = await events.until(({ state }) => state?.card || state?.state === "failed" ? state : undefined);
      assert.ok(state.card, state.reason || state.state);
      return cards.until((it) => it.card === state.card ? it : undefined, { from });
    },
    /** The first thing the run said that `finds` answers something for. */
    said(finds) {
      return events.until(({ said }) => (said === undefined ? undefined : finds(said) || undefined));
    },
    /** How the home says the run stands now. */
    async stands() {
      return (await alice.call("run.get", { run })).run.run.state;
    },
    async output() {
      const state = await events.until(({ state }) => ["completed", "failed", "stopped", "lapsed", "uncertain"].includes(state?.state) ? state.state : undefined);
      assert.equal(state, "completed");
      return JSON.parse((await alice.call("run.get", { run })).run.output);
    },
  };
}
