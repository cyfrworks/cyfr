// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A new secret, sealed where it is typed. The home says which key of its
// teller to seal to and whose vault it is for; the kernel seals the secret
// to that key, bound to the facts it showed, and sends only what is sealed.
// Neither the application nor the home's own process reads the secret.

import { fromBase64Url, toBase64Url, utf8 } from "./bytes.ts";
import { seal } from "./hpke.ts";
import { canonical } from "./jcs.ts";
import { isObject } from "./wire/port.ts";

/** The answer of `vault.intake`. */
export interface Intake {
  home: string;
  athanor: string;
  kid: string;
  /** The uncompressed P-256 point, unpadded base64url. */
  public_key: string;
}

export interface Destination {
  hosts: string[];
  scheme: "https";
  port: number;
  methods: string[];
  paths: string[];
}

/** What the person typed beside the secret. */
export interface Credential {
  name: string;
  kind: "api_key" | "chat";
  destination: Destination;
}

const list = (typed: string) => typed.split(/[\s,]+/).filter(Boolean);

/**
 * Where a secret may be sent, from what was typed, in the one form the home
 * holds a destination in (`prima::dest`): hosts in lower case, methods in
 * upper case, and a path without the slash it ends in, unless it is `/`.
 * The form shows this, the seal is bound to it, and the call carries it.
 */
export function destinationOf(hosts: string, paths: string, methods: string): Destination {
  return {
    hosts: list(hosts.toLowerCase()),
    scheme: "https",
    port: 443,
    methods: list(methods.toUpperCase()),
    paths: list(paths).map((path) => (path.length > 1 && path.endsWith("/") ? path.slice(0, -1) : path)),
  };
}

/** `answer` as the intake it names, or nothing. */
export function readIntake(answer: unknown): Intake | undefined {
  const intake = isObject(answer) ? answer.intake : undefined;
  if (!isObject(intake)) return undefined;
  const { home, athanor, kid, public_key } = intake;
  const whole = [home, athanor, kid, public_key].every((member) => typeof member === "string" && member !== "");
  return whole && fromBase64Url(public_key as string)?.length === 65 ? (intake as unknown as Intake) : undefined;
}

/** A new entry's id: the form makes it, so the secret is sealed for it. */
export function newEntry(now: number = Date.now()): string {
  const bytes = crypto.getRandomValues(new Uint8Array(16));
  for (let at = 0; at < 6; at++) bytes[at] = Math.floor(now / 2 ** (8 * (5 - at))) % 256;
  bytes[6] = 0x70 | ((bytes[6] ?? 0) & 0x0f);
  bytes[8] = 0x80 | ((bytes[8] ?? 0) & 0x3f);
  const hex = Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("");
  return `ent_${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
}

/**
 * The arguments of `vault.put` for `secret`: sealed to the intake key under
 * `cyfr-teller/v1/intake` and the key's id, with the canonical form of the
 * binding these very arguments spell as its associated data.
 */
export async function sealedPut(intake: Intake, typed: Credential, secret: string, entry: string = newEntry()) {
  const fixed = { entry, revision: 1, kind: typed.kind, destination: typed.destination, disclosable: false };
  const binding = { home: intake.home, athanor: intake.athanor, ...fixed };
  const { enc, ciphertext } = await seal(
    fromBase64Url(intake.public_key) as Uint8Array<ArrayBuffer>,
    utf8(`cyfr-teller/v1/intake${intake.kid}`),
    utf8(canonical(binding)),
    utf8(canonical({ value: secret })),
  );
  const sealed = { kid: intake.kid, enc: toBase64Url(enc), ciphertext: toBase64Url(ciphertext) };
  return { ...fixed, name: typed.name, sealed };
}
