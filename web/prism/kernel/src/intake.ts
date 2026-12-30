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

export type Destination = ReturnType<typeof destinationOf>;

/** What the person typed beside the secret. */
export type Credential = { name: string; kind: "api_key" | "chat" | "signing"; destination: Destination; placement?: string };

const list = (typed: string) => typed.split(/[\s,]+/).filter(Boolean);

/**
 * Where a secret may be sent, from what was typed, in the one form the home
 * holds a destination in (`prima::dest`): hosts in lower case, methods in
 * upper case, and a path without the slash it ends in, unless it is `/`.
 * The form shows this, the seal is bound to it, and the call carries it.
 */
export function destinationOf(hosts: string, paths: string, methods: string) {
  return {
    hosts: list(hosts.toLowerCase()),
    scheme: "https",
    port: 443,
    methods: list(methods.toUpperCase()),
    paths: list(paths).map((path) => (path.length > 1 && path.endsWith("/") ? path.slice(0, -1) : path)),
  };
}

/**
 * Where in a request a secret goes, from what was typed, in the one form the
 * home holds it in (`prima::placement`), with `{}` for the secret: a header
 * by its name in lower case, `authorization: Bearer {}`; a member of the
 * query, `?key={}`; or what the path begins with, `/bot{}`. A bot's token
 * that opens a socket too says which member of its first message it is:
 * `socket /d/token + authorization: Bot {}`.
 */
export function placementOf(typed: string): string {
  const text = typed.trim();
  const [, socket = "", name, value] = /^(socket\s+\/\S*\s+\+\s+)?([^?/:][^:]*):(.*)$/i.exec(text) ?? [];
  if (name === undefined || value === undefined) return text;
  const [, member] = socket.trim().split(/\s+/);
  return `${member ? `socket ${member} + ` : ""}${name.trim().toLowerCase()}: ${value.trim()}`;
}

const HEADER = /^(socket (\/[\w-]+)+ \+ )?[a-z\d!#$%&'*+.^_`|~-]{1,256}: (?! ).*(?<! )$/;
const MEMBER = /^\?[\w.~-]+=[^&;#]*$/;
const PATH = /^(\/(?!\.{1,2}(\/|$))[^\s/?#%\\]+)+$/;

/**
 * Whether `placement` reads as one of those, for a secret of `kind`: a bot's
 * token alone goes in a path or a socket. Which headers no secret goes in is
 * the home's to say.
 */
export function isPlacement(placement: string, kind: Credential["kind"]): boolean {
  const isOne = /^[ -~]{3,512}$/.test(placement) && placement.split("{}").length === 2;
  const others = kind === "chat" || !/^(\/|socket )/.test(placement);
  return isOne && others && [HEADER, MEMBER, PATH].some((form) => form.test(placement));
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
  const at = now.toString(16).padStart(12, "0");
  // What is drawn of a version 7 UUID is what is drawn of a version 4 one behind its version.
  return `ent_${at.slice(0, 8)}-${at.slice(8)}-7${crypto.randomUUID().slice(15)}`;
}

/**
 * The arguments of `vault.put` for `secret`: sealed to the intake key under
 * `cyfr-teller/v1/intake` and the key's id, with the canonical form of the
 * binding these very arguments spell as its associated data.
 */
export async function sealedPut(intake: Intake, typed: Credential, secret: string, entry: string = newEntry()) {
  const { kind, destination, placement } = typed;
  const fixed = { entry, revision: 1, kind, destination, ...(placement ? { placement } : {}), disclosable: false };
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
