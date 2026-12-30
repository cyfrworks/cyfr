// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Where in a request a secret goes: what its person typed for it, in the
// one spelling the home holds it in (`prima::placement`), and where the
// services this form knows read theirs. The home judges it again, and by
// then the secret is sealed for it: what the home would refuse is said here
// as it is typed.

/** A kind of credential, as `vault.put` names it. */
type Kind = string;

/** The kinds that go in requests, and so say where. */
const PLACED: readonly Kind[] = ["api_key", "chat", "registry", "oauth"];

/** Where each service reads its secret, by the host it is sent to. */
const READERS: readonly [kind: Kind, host: string, placement: string, service: string][] = [
  ["chat", "api.telegram.org", "/bot{}", "Telegram"],
  ["chat", "slack.com", "authorization: Bearer {}", "Slack"],
  ["chat", "discord.com", "socket /d/token + authorization: Bot {}", "Discord"],
  ["chat", "discord.gg", "socket /d/token + authorization: Bot {}", "Discord"],
  ["chat", "graph.facebook.com", "authorization: Bearer {}", "WhatsApp"],
  ["api_key", "api.anthropic.com", "x-api-key: {}", "Anthropic"],
  ["api_key", "generativelanguage.googleapis.com", "x-goog-api-key: {}", "Google"],
];

/** The headers only whoever makes the request sets. Every name that begins with `x-forwarded-` is one too. */
const ITS_OWN: ReadonlySet<string> = new Set([
  "accept-encoding", "connection", "content-length", "expect", "forwarded", "host", "keep-alive", "proxy-connection", "te", "trailer", "transfer-encoding",
  "true-client-ip", "upgrade", "via", "x-host", "x-http-method", "x-http-method-override", "x-method-override", "x-original-host", "x-original-url", "x-real-ip", "x-rewrite-url",
]);

/** The headers that ask for a part of an answer (`prima::net`). */
const IN_PARTS: readonly string[] = ["range", "if-range", "request-range"];

const HEADER = /^(?:socket (?:\/[\w-]+)+ \+ )?([a-z\d!#$%&'*+.^_`|~-]{1,256}): (?! ).*(?<! )$/;
const MEMBER = /^\?[\w.~-]+=[^&;#]*$/;
/** With the secret in it, a path is one that a destination may have: the home's own characters, and no step that climbs. */
const PATH = /^(?:\/(?!\.{1,2}(?:\/|$))[\w.~!$&'()*+,=:@-]+)+$/;

/** Whether a secret of `kind` goes in requests. */
export const isPlaced = (kind: Kind): boolean => PLACED.includes(kind);

/**
 * What was typed, in the home's one form of it, with `{}` for the secret: a
 * header by its name in lower case, `authorization: Bearer {}`; a member of
 * the query, `?key={}`; or what the path begins with, `/bot{}`. A bot's token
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

/** Why a secret of `kind` goes in no such `placement`, or nothing where it may. */
export function misplaced(placement: string, kind: Kind): string | undefined {
  const isOne = /^[ -~]{3,512}$/.test(placement) && placement.split("{}").length === 2;
  const [, header] = HEADER.exec(placement) ?? [];
  if (!isOne || !(header || MEMBER.test(placement) || PATH.test(placement.replace("{}", "x")))) return "Say one place in a request, with {} for the secret, such as authorization: Bearer {}.";
  if (header && (ITS_OWN.has(header) || header.startsWith("x-forwarded-"))) return `Your CYFR sets the header ${header} itself. Say another place.`;
  if (header && IN_PARTS.includes(header)) return `The header ${header} asks for a part of an answer. Say another place.`;
  if (kind !== "chat" && /^(?:\/|socket )/.test(placement)) return "Only a chat bot’s token goes there. Say a header, or ?name={} for the address.";
  return undefined;
}

/** The place a secret of `kind` goes in at `hosts`, and what the form says of it. Nothing is filled in for a bot whose app is not known by them: each app reads its token elsewhere. */
export function placeAt(kind: Kind, hosts: readonly string[]): { placement: string; says: string } {
  const isAt = (host: string, known: string) => host === known || host.endsWith(`.${known}`);
  const known = READERS.find(([of, at]) => of === kind && hosts.some((host) => isAt(host, at)));
  if (known) return { placement: known[2], says: `${known[3]} reads it there.` };
  if (kind === "chat") return { placement: "", says: "Say the hosts first. Telegram, Slack, Discord and WhatsApp each read a bot’s token in a place of their own." };
  return { placement: "authorization: Bearer {}", says: "Most services read it there. Yours says in its documentation if it reads it elsewhere." };
}
