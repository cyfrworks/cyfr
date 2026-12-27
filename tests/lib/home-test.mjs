// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// tests/lib/home.mjs against the vectors the home and its teller are held to,
// with no home there: node --test tests/lib/home-test.mjs

import assert from "node:assert/strict";
import { createHash, createPublicKey, verify, webcrypto } from "node:crypto";
import { readFileSync } from "node:fs";
import { createServer } from "node:http";
import { createServer as listener } from "node:net";
import { test } from "node:test";

import { Home, Refused, canonical, passkeySigns, sealed, virtualCredential } from "./home.mjs";

const vectors = (path) => JSON.parse(readFileSync(new URL(`../../${path}`, import.meta.url), "utf8"));
const wire = vectors("tests/fixtures/directory_wire.json");
const passkey = wire.keys["alice-passkey"];
const sha256 = (bytes) => createHash("sha256").update(bytes).digest();
const account = {
  identifier: `per_${sha256(wire.entries["genesis-alice"]).toString("hex")}`,
  directory: "https://dir.test",
  passkey: { private: passkey.private, public: passkey.public, credential_id: passkey.credential_id },
};

test("what is signed is what an account's page signs, by its passkey and at its own origin", () => {
  const document = canonical({ return: "https://home.test/login", challenge: "c2l4dGVlbiBieXRlcw", purpose: "sign_in" });
  const answer = JSON.parse(Buffer.from(passkeySigns(account, Buffer.from(document).toString("base64url")), "base64url"));
  assert.deepEqual(Object.keys(answer), ["authenticator_data", "challenge", "client_data", "credential_id", "identifier", "signature"]);
  assert.equal(answer.challenge, "c2l4dGVlbiBieXRlcw");
  const [client, data] = [answer.client_data, answer.authenticator_data].map((it) => Buffer.from(it, "base64url"));
  assert.deepEqual(JSON.parse(client), { type: "webauthn.get", challenge: sha256(document).toString("base64url"), origin: "https://dir.test", crossOrigin: false });
  assert.deepEqual(data.subarray(0, 32), sha256("dir.test"));
  const point = Buffer.from(passkey.public, "base64url");
  const jwk = { kty: "EC", crv: "P-256", x: point.subarray(1, 33).toString("base64url"), y: point.subarray(33).toString("base64url") };
  const key = createPublicKey({ key: jwk, format: "jwk" });
  assert.ok(verify("sha256", Buffer.concat([data, sha256(client)]), key, Buffer.from(answer.signature, "base64url")));
  assert.throws(() => passkeySigns(account, Buffer.from("{}").toString("base64url")), /no request/);
  assert.equal(virtualCredential(account).userHandle, sha256(wire.entries["genesis-alice"]).toString("base64"));
});

test("a secret is sealed byte for byte as the teller's vectors have it", async () => {
  const { intake, cases } = vectors("contracts/vectors/teller_intake.json");
  assert.ok(cases.length > 0);
  for (const { why, binding, aad, document, ephemeral, sealed: vector } of cases) {
    const point = Buffer.from(vector.enc, "base64url");
    const [x, y] = [point.subarray(1, 33), point.subarray(33)].map((it) => it.toString("base64url"));
    const [open, curve] = [{ kty: "EC", crv: "P-256", x, y }, { name: "ECDH", namedCurve: "P-256" }];
    const privateKey = await webcrypto.subtle.importKey("jwk", { ...open, d: ephemeral.private_key }, curve, false, ["deriveBits"]);
    const publicKey = await webcrypto.subtle.importKey("jwk", open, curve, true, []);
    assert.equal(canonical(binding), aad, why);
    assert.deepEqual(await sealed(intake, canonical(binding), document, { privateKey, publicKey }), vector, why);
  }
});

test("the text of a value is its canonical form", () => {
  assert.equal(canonical({ b: [1, { d: null, c: "é\n" }], a: true }), '{"a":true,"b":[1,{"c":"é\\n","d":null}]}');
});

test("a home is asked by its own name, and a refusal is told as it was written", async () => {
  const heard = [];
  const server = createServer((asked, answer) => {
    heard.push({ host: asked.headers.host, origin: asked.headers.origin, proto: asked.headers["x-forwarded-proto"] });
    answer.writeHead(403, { "content-type": "application/json" }).end('{"class":"forbidden","reason":"not_admitted"}');
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  try {
    const { port } = server.address();
    for (const origin of ["https://cyfr.test", `http://localhost:${port}`]) {
      const refused = await new Home({ origin, port }).signIn(account).catch((why) => why);
      assert.ok(refused instanceof Refused);
      assert.deepEqual([refused.status, refused.rejection.reason], [403, "not_admitted"]);
    }
    assert.deepEqual(heard, [
      { host: "cyfr.test", origin: "https://cyfr.test", proto: "https" },
      { host: `localhost:${port}`, origin: `http://localhost:${port}`, proto: undefined },
    ]);
  } finally {
    server.close();
  }
});

/** The port of a listener that does `meets` with each socket, and is gone with all of them however the test `t` ends. */
async function stalling(t, meets) {
  const sockets = new Set();
  const stalls = listener((socket) => {
    sockets.add(socket);
    meets(socket.on("error", () => {}));
  });
  t.after(() => {
    stalls.close();
    for (const socket of sockets) socket.destroy();
  });
  await new Promise((resolve) => stalls.listen(0, "127.0.0.1", resolve));
  return stalls.address().port;
}
const somebody = (port) => new Home({ origin: `http://localhost:${port}`, port, within: 200 }).session("cookie", account);

test("a home that never upgrades, or upgrades and says nothing, is given up in time", async (t) => {
  const upgraded = "HTTP/1.1 101 Switching Protocols\r\nupgrade: websocket\r\nconnection: Upgrade\r\n\r\n";
  for (const [how, answers] of [["accepts and says nothing", ""], ["upgrades and says nothing", upgraded]]) {
    const port = await stalling(t, (socket) => socket.once("data", () => answers && socket.write(answers)));
    const began = performance.now();
    await assert.rejects(somebody(port).first("system.cards", {}, () => undefined), /did not say it within 200 ms/, how);
    const took = performance.now() - began;
    assert.ok(took >= 190 && took < 5_000, `${how}: given up after ${took} ms`);
  }
});

test("a home that begins to refuse a socket and never ends is let go of at once", async (t) => {
  const partial = "HTTP/1.1 503 Service Unavailable\r\ncontent-length: 100\r\n\r\nnot all of it";
  let closed;
  const port = await stalling(t, (socket) => {
    closed = new Promise((resolve) => socket.once("close", () => resolve("closed")));
    socket.once("data", () => socket.write(partial));
  });
  await assert.rejects(somebody(port).first("system.cards", {}, () => undefined), /\/sync answered 503/);
  const kept = new Promise((resolve) => setTimeout(resolve, 1_000, "still open").unref());
  assert.equal(await Promise.race([closed, kept]), "closed");
});
