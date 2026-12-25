// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Stands in for api.openai.com and api.telegram.org, each with its own
// certificate from the proof's authority. It repeats the credential it was
// given in a header, in the body cut in two and in base64, as a careless
// upstream would, and writes one line for each request: its host, its
// method and the SHA-256 of where the credential was. It never writes the
// credential itself.
//
//   node upstream.mjs <folder of <name>.crt and <name>.key> <port>

import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { createServer } from "node:https";
import { createSecureContext } from "node:tls";

const [folder, port] = process.argv.slice(2);
const names = ["api.openai.com", "api.telegram.org"];
const files = (name) => ({ cert: readFileSync(`${folder}/${name}.crt`), key: readFileSync(`${folder}/${name}.key`) });
const contexts = new Map(names.map((name) => [name, createSecureContext(files(name))]));
const digest = (text) => createHash("sha256").update(text ?? "").digest("hex");
const say = (line) => process.stdout.write(`${JSON.stringify(line)}\n`);

const server = createServer(
  { SNICallback: (name, done) => done(null, contexts.get(name)), ...files(names[0]) },
  async (request, response) => {
    let body = "";
    for await (const piece of request) body += piece;
    const { host, authorization } = request.headers;
    say({ host, method: request.method, path: digest(request.url), authorization: digest(authorization), body });
    const credential = authorization ? authorization.replace("Bearer ", "") : request.url.split("/")[1].slice(3);
    response.writeHead(200, { "content-type": "text/plain", "x-seen": `it was ${credential}` });
    response.write(`you sent ${credential.slice(0, 9)}`);
    // The rest in a piece of its own.
    setTimeout(() => response.end(`${credential.slice(9)}, or ${Buffer.from(credential).toString("base64")}.`), 20);
  },
);
server.listen(Number(port), () => say({ listening: true }));
