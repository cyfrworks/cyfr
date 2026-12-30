// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import { fromBase64Url, toBase64Url, utf8 } from "../src/bytes.ts";
import { seal } from "../src/hpke.ts";
import { canonical } from "../src/jcs.ts";
import { curve, open } from "./teller.ts";

const subtle = globalThis.crypto.subtle;
const unhex = (text: string) => Uint8Array.from(text.match(/../g) ?? [], (pair) => parseInt(pair, 16));
const hex = (bytes: Uint8Array) => Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("");

// The wire a teller's intake is, which crates/teller opens: RFC 9180's own
// vector for the suite, and one secret of each kind sealed to a fixed key.
const vectors = JSON.parse(readFileSync(new URL("../../../../contracts/vectors/teller_intake.json", import.meta.url), "utf8"));
const rfc = vectors.rfc_9180;

/** The key pair of a scalar and its point, as a vector names them. */
async function pair(secret: string, point: string): Promise<CryptoKeyPair> {
  const at = unhex(point);
  const jwk = {
    kty: "EC",
    crv: "P-256",
    d: toBase64Url(unhex(secret)),
    x: toBase64Url(at.slice(1, 33)),
    y: toBase64Url(at.slice(33)),
  };
  return {
    privateKey: await subtle.importKey("jwk", jwk, curve, false, ["deriveBits"]),
    publicKey: await subtle.importKey("raw", at, curve, true, []),
  };
}

test("a seal is RFC 9180's, byte for byte", async () => {
  const ephemeral = await pair(rfc.private_key_e, rfc.enc);
  const sealed = await seal(unhex(rfc.public_key_r), unhex(rfc.info), unhex(rfc.aad), unhex(rfc.plaintext), ephemeral);
  assert.equal(hex(sealed.enc), rfc.enc);
  assert.equal(hex(sealed.ciphertext), rfc.ciphertext);
});

test("a secret of each kind is sealed as the teller's vectors have it", async () => {
  const { intake, suite, cases } = vectors;
  // Every kind but an account, whose tokens no browser seals.
  assert.deepEqual((cases as { binding: { kind: string } }[]).map(({ binding }) => binding.kind).sort(), ["api_key", "bundle", "chat", "oauth_client", "registry", "signing"]);
  for (const { why, binding, aad, document, ephemeral, sealed } of cases) {
    assert.equal(canonical(binding), aad, why);
    assert.equal(canonical(JSON.parse(document)), document, why);
    const drawn = await pair(hex(fromBase64Url(ephemeral.private_key)!), hex(fromBase64Url(sealed.enc)!));
    const made = await seal(fromBase64Url(intake.public_key)!, utf8(suite.info + intake.kid), utf8(aad), utf8(document), drawn);
    assert.deepEqual({ kid: intake.kid, enc: toBase64Url(made.enc), ciphertext: toBase64Url(made.ciphertext) }, sealed, why);
  }
});

const binding = {
  home: "abcdefghijklmnop",
  athanor: "ath_01a09fee-045b-770b-b745-a62792bb8798",
  entry: "ent_01a09fee-045b-770b-b745-a62792bb8799",
  revision: 1,
  kind: "api_key",
  destination: { hosts: ["api.openai.com"], scheme: "https", port: 443, methods: ["POST"], paths: [] },
  placement: "authorization: Bearer {}",
  disclosable: false,
};

test("a binding has the one canonical form the home writes", () => {
  // crates/prima/src/teller.rs, `a_binding_has_one_canonical_form`.
  assert.equal(
    canonical(binding),
    '{"athanor":"ath_01a09fee-045b-770b-b745-a62792bb8798",' +
      '"destination":{"hosts":["api.openai.com"],"methods":["POST"],"paths":[],' +
      '"port":443,"scheme":"https"},"disclosable":false,' +
      '"entry":"ent_01a09fee-045b-770b-b745-a62792bb8799",' +
      '"home":"abcdefghijklmnop","kind":"api_key",' +
      '"placement":"authorization: Bearer {}","revision":1}',
  );
});

test("canonical JSON orders by UTF-16 units and writes as ECMAScript does", () => {
  // RFC 8785 §3.2.3's members and §3.2.2's values.
  const members = { "\u20ac": 1, "\r": 2, "\ufb33": 3, "1": 4, "\ud83d\ude00": 5, "\u0080": 6, "\u00f6": 7 };
  assert.deepEqual(canonical(members).match(/\d(?=[,}])/g), ["2", "4", "6", "7", "1", "5", "3"]);
  assert.equal(canonical([1e21, 0.000001, -0, 4.5, "\u000f\n\"\\\u20ac", null, true]), '[1e+21,0.000001,0,4.5,"\\u000f\\n\\"\\\\\u20ac",null,true]');
  assert.throws(() => canonical(Number.NaN));
  assert.throws(() => canonical(() => 0));
});

test("a secret sealed for a binding opens under that binding alone", async () => {
  const teller = await subtle.generateKey(curve, true, ["deriveBits"]);
  const point = new Uint8Array(await subtle.exportKey("raw", teller.publicKey));
  const info = utf8("cyfr-teller/v1/intake" + "k1");
  const secret = utf8(canonical({ value: "sk-test-1" }));
  const sealed = await seal(point, info, utf8(canonical(binding)), secret);

  assert.equal(toBase64Url(sealed.enc).length, 87);
  assert.deepEqual(fromBase64Url(toBase64Url(sealed.enc)), sealed.enc);
  assert.deepEqual(await open(teller, info, utf8(canonical(binding)), sealed.enc, sealed.ciphertext), secret);

  const other = utf8(canonical({ ...binding, destination: { ...binding.destination, hosts: ["evil.example"] } }));
  await assert.rejects(open(teller, info, other, sealed.enc, sealed.ciphertext));
  await assert.rejects(open(teller, utf8("cyfr-teller/v1/intake" + "k2"), utf8(canonical(binding)), sealed.enc, sealed.ciphertext));

  const again = await seal(point, info, utf8(canonical(binding)), secret);
  assert.notDeepEqual(again.enc, sealed.enc);
});
