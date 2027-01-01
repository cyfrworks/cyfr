// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Stands in for what is in front of a hosted home: it ends TLS for the
// home's name and passes each request, and each socket, to the home's own
// socket as it came, saying only that it came over https.
//
//   node edge.mjs <folder of tls.crt and tls.key> <the home's socket> [<port>]
//
// The home's socket is a file, or a port of this machine's that leads to it.
// Given a port of its own, it listens to this machine alone.

import { readFileSync } from "node:fs";
import { request as ask } from "node:http";
import { createServer } from "node:https";

const [folder, leads, port] = process.argv.slice(2);
const AT = /^\d+$/.test(leads) ? { host: "127.0.0.1", port: Number(leads) } : { socketPath: leads };

const passed = ({ method, url, headers }) => ({ ...AT, method, path: url, headers: { ...headers, "x-forwarded-proto": "https" } });
const head = ({ statusCode, statusMessage, rawHeaders }) => {
  const lines = [`HTTP/1.1 ${statusCode} ${statusMessage}`];
  for (let at = 0; at < rawHeaders.length; at += 2) lines.push(`${rawHeaders[at]}: ${rawHeaders[at + 1]}`);
  return `${lines.join("\r\n")}\r\n\r\n`;
};

const server = createServer({ cert: readFileSync(`${folder}/tls.crt`), key: readFileSync(`${folder}/tls.key`) }, (request, response) => {
  const home = ask(passed(request), (answer) => {
    response.writeHead(answer.statusCode, answer.rawHeaders);
    answer.pipe(response);
  });
  home.on("error", () => (response.headersSent ? response.destroy() : response.writeHead(502).end()));
  request.pipe(home);
});

server.on("upgrade", (request, socket, first) => {
  const home = ask(passed(request));
  home.on("upgrade", (answer, theirs, begun) => {
    socket.write(head(answer));
    socket.write(begun);
    theirs.write(first);
    theirs.pipe(socket).pipe(theirs);
    for (const [one, other] of [[socket, theirs], [theirs, socket]]) {
      one.on("error", () => other.destroy());
      one.on("close", () => other.destroy());
    }
  });
  // A socket that is refused is answered like any other request.
  home.on("response", (answer) => {
    socket.write(head(answer));
    answer.pipe(socket);
  });
  home.on("error", () => socket.destroy());
  home.end();
});

server.listen({ port: port ?? 443, host: port && "127.0.0.1" }, () => process.stdout.write('{"listening":true}\n'));
