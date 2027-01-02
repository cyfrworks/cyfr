// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Where a credential may be sent, as a person types it, for the kernel's
// forms and the application's alike. The home holds it to the same
// (`prima::dest`) and names it as one thing: what it would refuse is said
// here of the field it is typed in, and with what to write there.

/** What the fields say, each as `lists.ts` reads it. */
export interface Typed {
  hosts: readonly string[];
  methods: readonly string[];
  paths: readonly string[];
}

/** A path as the home holds one: without the slash it ends in, unless it is `/`. Whoever reads a destination that was typed writes hosts in lower case and paths so, in the form that adds a credential and the one that changes it alike. */
export const bare = (path: string): string => (path.length > 1 && path.endsWith("/") ? path.slice(0, -1) : path);

/** The most that one of the fields names, and the most letters of a path. */
const [MOST, LONGEST_PATH] = [16, 255];
const METHODS: readonly string[] = ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"];
const LABEL = /^(?!-)[a-z\d-]{1,63}(?<!-)$/;
const isName = (text: string) => text.length <= 253 && text.split(".").every((label) => LABEL.test(label));
const isHost = (text: string) => (text.startsWith("*.") ? text.split(".").length > 2 && isName(text.slice(2)) : isName(text));
/** The characters a path is written in, with no step that climbs and none that is empty. */
const PATH = /^\/$|^(?:\/(?!\.{1,2}(?:\/|$))[\w.~!$&'()*+,=:@-]+)+\/?$/;

/** Why `host` is none, and what to write in its place. */
function noHost(host: string): string {
  const [, scheme = "", name = "", port = "", path = ""] = /^([a-z][a-z\d+.-]*:\/\/)?([^/:?#]*)(:\d*)?(.*)$/.exec(host) ?? [];
  const more = [scheme, port && "the port", path && "the path"].filter(Boolean);
  return more.length > 0 && isHost(name) ? `write ${name}, without ${more.join(" and ")}.` : "write a name such as api.example.com, or *.example.com for every name under it.";
}

/** Which field says something no credential can be sent by, and what to write there, or nothing where it can. */
export function misdirected({ hosts, methods, paths }: Typed): string | undefined {
  const fields = { "“Hosts it may be sent to”": hosts, "“Request methods”": methods, "“Paths”": paths };
  const full = Object.entries(fields).find(([, all]) => all.length > MOST);
  if (full) return `${full[0]} takes ${MOST} at most, and has ${full[1].length}.`;
  const host = hosts.find((one) => !isHost(one));
  if (host !== undefined || hosts.length === 0) return `“Hosts it may be sent to”: ${noHost(host ?? "")}`;
  if (methods.length === 0 || !methods.every((one) => METHODS.includes(one))) return `“Request methods” takes one or more of ${METHODS.join(", ")}.`;
  if (!paths.every((one) => PATH.test(one))) return "“Paths”: write the path after the host, such as /v1. It begins with / and has no ?, #, % or space.";
  if (paths.some((one) => one.length > LONGEST_PATH)) return `“Paths”: one is longer than ${LONGEST_PATH} characters. Write only its beginning.`;
  return undefined;
}
