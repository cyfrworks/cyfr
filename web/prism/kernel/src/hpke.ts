// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// HPKE (RFC 9180) in base mode, for the one suite a home's teller takes a
// new secret in: DHKEM(P-256, HKDF-SHA256), HKDF-SHA256, AES-256-GCM. One
// message is sealed per encapsulation, so the nonce is the base nonce.

import { concat, utf8 } from "./bytes.ts";

const subtle = globalThis.crypto.subtle;
const curve = { name: "ECDH", namedCurve: "P-256" } as const;

const kem = concat(utf8("KEM"), Uint8Array.of(0x00, 0x10));
const suite = concat(utf8("HPKE"), Uint8Array.of(0x00, 0x10, 0x00, 0x01, 0x00, 0x02));
const version = utf8("HPKE-v1");
const none = new Uint8Array(0);

async function hmac(key: Uint8Array<ArrayBuffer>, data: Uint8Array<ArrayBuffer>) {
  const held = await subtle.importKey("raw", key, { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  return new Uint8Array(await subtle.sign("HMAC", held, data));
}

function extract(of: Uint8Array, salt: Uint8Array<ArrayBuffer>, label: string, ikm: Uint8Array) {
  const key = salt.length === 0 ? new Uint8Array(32) : salt;
  return hmac(key, concat(version, of, utf8(label), ikm));
}

/** At most 32 bytes: one block of HKDF-Expand. */
async function expand(of: Uint8Array, prk: Uint8Array<ArrayBuffer>, label: string, info: Uint8Array, length: number) {
  const labelled = concat(Uint8Array.of(0, length), version, of, utf8(label), info);
  return (await hmac(prk, concat(labelled, Uint8Array.of(1)))).slice(0, length);
}

/** What the teller opens: the encapsulated key, and the sealed text. */
export interface Sealed {
  enc: Uint8Array<ArrayBuffer>;
  ciphertext: Uint8Array<ArrayBuffer>;
}

/**
 * `plaintext` sealed to `recipient`, an uncompressed P-256 point, under
 * `info` and bound to `aad`. `ephemeral` is a fresh key of this seal alone.
 */
export async function seal(
  recipient: Uint8Array<ArrayBuffer>,
  info: Uint8Array,
  aad: Uint8Array<ArrayBuffer>,
  plaintext: Uint8Array<ArrayBuffer>,
  ephemeral?: CryptoKeyPair,
): Promise<Sealed> {
  const theirs = await subtle.importKey("raw", recipient, curve, false, []);
  const ours = ephemeral ?? (await subtle.generateKey(curve, false, ["deriveBits"]));
  const enc = new Uint8Array(await subtle.exportKey("raw", ours.publicKey));
  const dh = new Uint8Array(await subtle.deriveBits({ name: "ECDH", public: theirs }, ours.privateKey, 256));
  const shared = await expand(kem, await extract(kem, none, "eae_prk", dh), "shared_secret", concat(enc, recipient), 32);

  const context = concat(
    Uint8Array.of(0),
    await extract(suite, none, "psk_id_hash", none),
    await extract(suite, none, "info_hash", info),
  );
  const secret = await extract(suite, shared, "secret", none);
  const key = await expand(suite, secret, "key", context, 32);
  const nonce = await expand(suite, secret, "base_nonce", context, 12);

  const held = await subtle.importKey("raw", key, "AES-GCM", false, ["encrypt"]);
  const sealed = await subtle.encrypt({ name: "AES-GCM", iv: nonce, additionalData: aad }, held, plaintext);
  return { enc, ciphertext: new Uint8Array(sealed) };
}
