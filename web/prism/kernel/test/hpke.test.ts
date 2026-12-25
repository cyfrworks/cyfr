// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { test } from "node:test";

import { fromBase64Url, toBase64Url, utf8 } from "../src/bytes.ts";
import { seal } from "../src/hpke.ts";
import { canonical } from "../src/jcs.ts";
import { curve, open } from "./teller.ts";

const subtle = globalThis.crypto.subtle;
const unhex = (text: string) => Uint8Array.from(text.match(/../g) ?? [], (pair) => parseInt(pair, 16));
const hex = (bytes: Uint8Array) => Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("");

// RFC 9180's own test vector for this suite in base mode: mode 0, KEM 0x0010,
// KDF 0x0001, AEAD 0x0002 (test-vectors.json of the RFC), its first seal.
const rfc = {
  info: "4f6465206f6e2061204772656369616e2055726e",
  skRm: "317f915db7bc629c48fe765587897e01e282d3e8445f79f27f65d031a88082b2",
  skEm: "90345e3a1d116c1dd39ae76d95ab858c142223a63e44f8f85318cfa91a84858e",
  pkRm: "04abc7e49a4c6b3566d77d0304addc6ed0e98512ffccf505e6a8e3eb25c685136f853148544876de76c0f2ef99cdc3a05ccf5ded7860c7c021238f9e2073d2356c",
  pkEm: "04c06b4f6bebc7bb495cb797ab753f911aff80aefb86fd8b6fcc35525f3ab5f03e0b21bd31a86c6048af3cb2d98e0d3bf01da5cc4c39ff5370d331a4f1f7d5a4e0",
  aad: "436f756e742d30",
  pt: "4265617574792069732074727574682c20747275746820626561757479",
  ct: "58c61a45059d0c5704560e9d88b564a8b63f1364b8d1fcb3c4c6ddc1d291742465e902cd216f8908da49f8f96f",
};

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
  const sealed = await seal(unhex(rfc.pkRm), unhex(rfc.info), unhex(rfc.aad), unhex(rfc.pt), await pair(rfc.skEm, rfc.pkEm));
  assert.equal(hex(sealed.enc), rfc.pkEm);
  assert.equal(hex(sealed.ciphertext), rfc.ct);
});

const binding = {
  home: "abcdefghijklmnop",
  athanor: "ath_01a09fee-045b-770b-b745-a62792bb8798",
  entry: "ent_01a09fee-045b-770b-b745-a62792bb8799",
  revision: 1,
  kind: "api_key",
  destination: { hosts: ["api.openai.com"], scheme: "https", port: 443, methods: ["POST"], paths: [] },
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
      '"home":"abcdefghijklmnop","kind":"api_key","revision":1}',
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
