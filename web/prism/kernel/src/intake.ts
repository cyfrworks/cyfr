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
import { byLines, byWords } from "../../shared/src/lists.ts";

/** The answer of `vault.intake`. */
export interface Intake {
  home: string;
  athanor: string;
  kid: string;
  /** The uncompressed P-256 point, unpadded base64url. */
  public_key: string;
}

export type Destination = ReturnType<typeof destinationOf>;

/** What this CYFR is at a provider, beside the client's secret. */
export type Client = { id: string; sign_in_url: string; exchange_url: string };

/** How a binding says that a secret is sent nowhere (`Destination::nowhere` of `prima::dest`). */
const NOWHERE = { hosts: [], scheme: "https", port: 443, methods: [], paths: [] };

/** What the person typed beside the secret. */
export type Credential = {
  name: string;
  kind: "api_key" | "bundle" | "chat" | "signing" | "registry" | "oauth_client";
  /** None for a bundle and for a secret that signs: CYFR sends neither anywhere. */
  destination?: Destination;
  /** Where in a request it goes, for what the home sends with its requests (`isPlaced` of `shared/src/called.ts`). */
  placement?: string;
  /** Whether code may be shown it, once its person says so on a card. */
  disclosable: boolean;
  provider?: string;
  /** Of an `oauth_client` alone. */
  client?: Client;
};

const bare = (path: string) => (path.length > 1 && path.endsWith("/") ? path.slice(0, -1) : path);

/**
 * Where a secret may be sent, from what was typed, in the one form the home
 * holds a destination in (`prima::dest`): hosts in lower case, methods in
 * upper case, and a path without the slash it ends in, unless it is `/`.
 * The form shows this, the seal is bound to it, and the call carries it. What
 * is left of the one before (`held`) is as it was.
 */
export function destinationOf(hosts: string, paths: string, methods: string, held?: { hosts: string[]; paths: string[]; methods: string[] }) {
  return {
    hosts: byWords.read(hosts.toLowerCase(), held?.hosts),
    scheme: "https",
    port: 443,
    methods: byWords.read(methods.toUpperCase(), held?.methods),
    paths: byLines.read(paths, held?.paths).map(bare),
  };
}

/** Where a client's secret is sent and nowhere else: the address its provider trades it at. Nothing where `address` is none over HTTPS. */
export function tradedAt(address: string): Destination | undefined {
  const url = URL.canParse(address) ? new URL(address) : undefined;
  if (url?.protocol !== "https:") return undefined;
  return { hosts: [url.hostname], scheme: "https", port: Number(url.port) || 443, methods: ["POST"], paths: [bare(url.pathname)] };
}

/** A credential that is there, as `vault.list` says it. */
export type Held = Omit<Credential, "kind"> & { entry: string; revision: number; kind: Credential["kind"] | "oauth"; scopes?: string[] };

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

/** What a secret of `kind` is sealed as: its teller reads the kind's own members and no other. A bundle's are its person's. */
export const documentOf = (kind: Exclude<Credential["kind"], "bundle">, secret: string) => (kind === "oauth_client" ? { client_secret: secret } : { value: secret });

/** The most bytes of one secret, and of all that a credential is sealed as. */
const [MAX_VALUE_BYTES, MAX_DOCUMENT_BYTES] = [8 * 1024, 16 * 1024];
/** What a header takes and no JSON escapes: what is seen of ASCII, but for a quote and a backslash. */
const IN_A_HEADER = /^(?:(?!["\\])[!-~])*$/;
/** What each kind's secret is made of, where it is not anything at all: what a header, a path or a form takes. */
const MADE_OF: Partial<Record<Credential["kind"], RegExp>> = {
  api_key: IN_A_HEADER,
  registry: IN_A_HEADER,
  chat: /^[A-Za-z0-9\-._~!$&'()*+,=:@]*$/,
  signing: /^[ -~]*$/,
  oauth_client: /^[ -~]*$/,
};
/** What CYFR writes where a secret was, by itself or behind other words. */
const HIDDEN = /(?:^| )\[REDACTED\]$/;

/** Why `document` is no credential of `kind`, or nothing. Its teller holds it to the same (`Document::read` of `crates/teller`), but only once its person signed for it. */
export function unfit(kind: Credential["kind"], document: Record<string, string>): string | undefined {
  const [names, values] = [Object.keys(document), Object.values(document)];
  if (names.includes("")) return "Give each value of the bundle a name.";
  if (names.some((name) => /[\0-\x1f\x7f]/.test(name))) return "A value’s name has a character that can’t be seen. Type it again.";
  if (values.includes("")) return "Type the credential.";
  if (values.some((value) => utf8(value).length > MAX_VALUE_BYTES) || utf8(canonical(document)).length > MAX_DOCUMENT_BYTES) return "That is too long for a credential.";
  if (values.some((value) => HIDDEN.test(value))) return "This was hidden where you copied it: it reads [REDACTED]. Copy it from where it is shown in full.";
  if (values.some((value) => MADE_OF[kind]?.test(value) === false)) return "That has a character this kind of credential never has, maybe a space. Copy it again.";
  return undefined;
}

/**
 * The arguments of `vault.put` for `document`: sealed to the intake key under
 * `cyfr-teller/v1/intake` and the key's id, with the canonical form of the
 * binding these very arguments spell as its associated data. It is a new
 * entry's first revision, unless `as` says which it is.
 */
export async function sealedPut(intake: Intake, typed: Credential, document: Record<string, string>, as = { entry: newEntry(), revision: 1 }) {
  const { name, provider, client, kind, destination, placement, disclosable } = typed;
  const fixed = { ...as, kind, ...(placement ? { placement } : {}), disclosable };
  const oauth = client && { client_id: client.id, token_endpoint: client.exchange_url };
  const binding = { home: intake.home, athanor: intake.athanor, ...fixed, destination: destination ?? NOWHERE, ...(oauth ? { oauth } : {}) };
  const { enc, ciphertext } = await seal(
    fromBase64Url(intake.public_key) as Uint8Array<ArrayBuffer>,
    utf8(`cyfr-teller/v1/intake${intake.kid}`),
    utf8(canonical(binding)),
    utf8(canonical(document)),
  );
  const sealed = { kid: intake.kid, enc: toBase64Url(enc), ciphertext: toBase64Url(ciphertext) };
  return { ...fixed, name, ...(destination ? { destination } : {}), ...(provider ? { provider } : {}), ...(client ? { client } : {}), sealed };
}
