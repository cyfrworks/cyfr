// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Seals a secret to a teller's intake key as Prism's kernel does, with
// WebCrypto and nothing else: HPKE's base mode (RFC 9180) under
// DHKEM(P-256, HKDF-SHA256), HKDF-SHA256 and AES-256-GCM. It is written from
// the RFC and shares no code with the teller.
//
// Run by itself it says {"ready": true}, and then for each JSON line it
// reads, {intake, binding, document}, writes {sealed}. It holds every
// document as a browser's page would until its input ends.

import { createInterface } from "node:readline";
import { pathToFileURL } from "node:url";

const { subtle } = globalThis.crypto;
const text = new TextEncoder();
const bytes = (...parts) => {
  const all = parts.map((part) => (typeof part === "string" ? text.encode(part) : new Uint8Array(part)));
  const out = new Uint8Array(all.reduce((length, part) => length + part.length, 0));
  all.reduce((at, part) => (out.set(part, at), at + part.length), 0);
  return out;
};
const i2osp = (value, length) => Uint8Array.from({ length }, (_, at) => (value >> (8 * (length - 1 - at))) & 255);
export const encode = (raw) => Buffer.from(raw).toString("base64url");
export const decode = (value) => new Uint8Array(Buffer.from(value, "base64url"));

/** RFC 8785 for a document of texts, whole numbers, lists and objects. */
export const canonical = (value) => {
  if (Array.isArray(value)) return `[${value.map(canonical).join(",")}]`;
  if (value === null || typeof value !== "object") return JSON.stringify(value);
  const members = Object.keys(value).sort().map((name) => `${JSON.stringify(name)}:${canonical(value[name])}`);
  return `{${members.join(",")}}`;
};

const hmac = async (key, data) => {
  // HMAC pads a key with zeros, so an empty one is a block of them.
  const raw = key.length ? key : new Uint8Array(64);
  const imported = await subtle.importKey("raw", raw, { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  return new Uint8Array(await subtle.sign("HMAC", imported, data));
};
const labeledExtract = (suite, salt, label, ikm) => hmac(salt, bytes("HPKE-v1", suite, label, ikm));
const labeledExpand = async (suite, prk, label, info, length) =>
  // One block: nothing here is longer than SHA-256's 32 bytes.
  (await hmac(prk, bytes(i2osp(length, 2), "HPKE-v1", suite, label, info, [1]))).slice(0, length);

const KEM = bytes("KEM", i2osp(0x0010, 2));
const HPKE = bytes("HPKE", i2osp(0x0010, 2), i2osp(0x0001, 2), i2osp(0x0002, 2));
const P256 = { name: "ECDH", namedCurve: "P-256" };

/** The one message's cipher between a key of ours and the point `theirs`,
 * which `enc` was sent as to `recipient`: what it is used for is `info`, and
 * what it is bound to `aad`. */
const cipher = async (ours, theirs, enc, recipient, info, aad) => {
  const point = await subtle.importKey("raw", theirs, P256, false, []);
  const shared = await subtle.deriveBits({ name: "ECDH", public: point }, ours, 256);
  const empty = new Uint8Array(0);

  const extracted = await labeledExtract(KEM, empty, "eae_prk", shared);
  const secret = await labeledExpand(KEM, extracted, "shared_secret", bytes(enc, recipient), 32);

  const context = bytes(
    [0],
    await labeledExtract(HPKE, empty, "psk_id_hash", empty),
    await labeledExtract(HPKE, empty, "info_hash", text.encode(info)),
  );
  const schedule = await labeledExtract(HPKE, secret, "secret", empty);
  const key = await labeledExpand(HPKE, schedule, "key", context, 32);
  const nonce = await labeledExpand(HPKE, schedule, "base_nonce", context, 12);

  const imported = await subtle.importKey("raw", key, "AES-GCM", false, ["encrypt", "decrypt"]);
  const params = { name: "AES-GCM", iv: nonce, additionalData: text.encode(aad), tagLength: 128 };
  return {
    encrypt: (plain) => subtle.encrypt(params, imported, plain),
    decrypt: (ciphertext) => subtle.decrypt(params, imported, ciphertext),
  };
};

/** A key pair of whoever is sealed to. */
export const pair = async () => {
  const { privateKey, publicKey } = await subtle.generateKey(P256, true, ["deriveBits"]);
  return { privateKey, public_key: encode(await subtle.exportKey("raw", publicKey)) };
};

/** {kid, enc, ciphertext}: `document` sealed to `intake` for `binding`. */
export const seal = async (intake, binding, document) => {
  const recipient = decode(intake.public_key);
  const ephemeral = await pair();
  const enc = decode(ephemeral.public_key);
  const { encrypt } = await cipher(ephemeral.privateKey, recipient, enc, recipient, `cyfr-teller/v1/intake${intake.kid}`, canonical(binding));
  return { kid: intake.kid, enc: ephemeral.public_key, ciphertext: encode(await encrypt(text.encode(document))) };
};

/** What was sealed to the pair `to` for `info`, and is bound to `aad`. */
export const open = async (to, info, aad, { enc, ciphertext }) => {
  const sent = decode(enc);
  const { decrypt } = await cipher(to.privateKey, sent, sent, decode(to.public_key), info, aad);
  return new Uint8Array(await decrypt(decode(ciphertext)));
};

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) {
  const held = [];
  process.stdout.write('{"ready":true}\n');
  for await (const line of createInterface({ input: process.stdin })) {
    const { intake, binding, document } = JSON.parse(line);
    held.push(document);
    process.stdout.write(`${JSON.stringify({ sealed: await seal(intake, binding, document) })}\n`);
  }
}
