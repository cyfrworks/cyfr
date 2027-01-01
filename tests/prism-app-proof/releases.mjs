// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Stands in for GitHub, as far as the desktop app asks it for a newer release:
// the list of CYFR's releases, and the files that one has. All of it is read
// from a folder as it is asked for, where update.mjs lays it.
//
//   node releases.mjs <folder of tls.crt and tls.key> <folder> [<port>]
//
// The list is `releases.json`, and none where there is no such file. What a
// release has is in a folder of its version's name. Each path that is asked for
// is a line of what this says. Given a port, it listens to this machine alone.

import { createReadStream, readFileSync } from "node:fs";
import { readFile, stat } from "node:fs/promises";
import { createServer } from "node:https";
import { join } from "node:path";

const [tls, folder, port] = process.argv.slice(2);
const LIST = "/repos/cyfrworks/cyfr/releases";
const FILE = /^\/cyfrworks\/cyfr\/releases\/download\/([0-9A-Za-z.-]+)\/([0-9A-Za-z._-]+)$/;

const server = createServer({ cert: readFileSync(join(tls, "tls.crt")), key: readFileSync(join(tls, "tls.key")) }, async ({ url, headers }, response) => {
  const { pathname } = new URL(url, `https://${headers.host}`);
  console.log(`asked for ${headers.host}${pathname}`);
  if (headers.host === "api.github.com" && pathname === LIST) {
    const list = await readFile(join(folder, "releases.json")).catch(() => "[]");
    return response.writeHead(200, { "content-type": "application/json" }).end(list);
  }
  const [, version, name] = headers.host === "github.com" ? (FILE.exec(pathname) ?? []) : [];
  const file = name && join(folder, version, name);
  const there = file && (await stat(file).catch(() => undefined));
  if (!there) return response.writeHead(404).end();
  createReadStream(file).pipe(response.writeHead(200, { "content-length": there.size }));
});
server.listen({ port: port ?? 443, host: port && "127.0.0.1" }, () => console.log("listening"));
