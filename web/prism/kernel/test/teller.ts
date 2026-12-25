// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The teller's side of a secret's intake, for tests: RFC 9180 base mode's
// receiver for DHKEM(P-256, HKDF-SHA256), HKDF-SHA256, AES-256-GCM, written
// apart from the kernel's seal so that one checks the other.

import { concat, utf8 } from "../src/bytes.ts";

const subtle = globalThis.crypto.subtle;
export const curve = { name: "ECDH", namedCurve: "P-256" } as const;

type Bytes = Uint8Array<ArrayBuffer>;

/** Opens what was sealed to `receiver` under `info` and `aad`. Rejects for anything else. */
export async function open(receiver: CryptoKeyPair, info: Uint8Array, aad: Bytes, enc: Bytes, ciphertext: Bytes): Promise<Bytes> {
  const label = (suite: Uint8Array, name: string, rest: Uint8Array) => concat(utf8("HPKE-v1"), suite, utf8(name), rest);
  const mac = async (key: Bytes, data: Bytes) => {
    const held = await subtle.importKey("raw", key, { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
    return new Uint8Array(await subtle.sign("HMAC", held, data));
  };
  const okm = async (prk: Bytes, suite: Uint8Array, name: string, context: Uint8Array, n: number) =>
    (await mac(prk, concat(Uint8Array.of(0, n), label(suite, name, context), Uint8Array.of(1)))).slice(0, n);
  const zero = new Uint8Array(32);
  const kem = concat(utf8("KEM"), Uint8Array.of(0, 16));
  const suite = concat(utf8("HPKE"), Uint8Array.of(0, 16, 0, 1, 0, 2));

  const sender = await subtle.importKey("raw", enc, curve, false, []);
  const dh = new Uint8Array(await subtle.deriveBits({ name: "ECDH", public: sender }, receiver.privateKey, 256));
  const mine = new Uint8Array(await subtle.exportKey("raw", receiver.publicKey));
  const shared = await okm(await mac(zero, label(kem, "eae_prk", dh)), kem, "shared_secret", concat(enc, mine), 32);
  const context = concat(
    Uint8Array.of(0),
    await mac(zero, label(suite, "psk_id_hash", new Uint8Array(0))),
    await mac(zero, label(suite, "info_hash", info)),
  );
  const secret = await mac(shared, label(suite, "secret", new Uint8Array(0)));
  const key = await subtle.importKey("raw", await okm(secret, suite, "key", context, 32), "AES-GCM", false, ["decrypt"]);
  const iv = await okm(secret, suite, "base_nonce", context, 12);
  return new Uint8Array(await subtle.decrypt({ name: "AES-GCM", iv, additionalData: aad }, key, ciphertext));
}
