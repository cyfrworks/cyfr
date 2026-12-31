// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Stands in for api.openai.com and api.telegram.org, each with its own
// certificate from the proof's authority. It repeats the credential it was
// given in a header, in the body cut in two and in base64, as a careless
// upstream would, and writes one line for each request: its host, its
// method and the SHA-256 of where the credential was. It never writes the
// credential itself.
//
// `POST /token` is a provider's token endpoint: it grants tokens made of the
// code or the refresh token it is given (`granted`), and says a refresh token
// back as a scope. The line it writes has the challenge of a code's verifier
// in the verifier's place, which is the teller's own.
// An upgrade opens a WebSocket, whose first message is said back.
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
    if (request.url === "/token") {
      const challenge = (_, verifier) => `code_verifier=${createHash("sha256").update(verifier).digest("base64url")}`;
      say({ host, method: request.method, path: digest(request.url), authorization: digest(authorization), body: digest(body.replace(/code_verifier=([^&]*)/, challenge)) });
      const form = new URLSearchParams(body);
      const refresh = form.get("refresh_token");
      const granted = (name) => `${name}-${digest(`${name} ${refresh ?? form.get("code")}`)}`;
      const tokens = { access_token: granted("access"), refresh_token: granted("refresh"), expires_in: 3600, scope: `mail ${refresh ?? ""}` };
      response.writeHead(200, { "content-type": "application/json" });
      return response.end(JSON.stringify(tokens));
    }
    say({ host, method: request.method, path: digest(request.url), authorization: digest(authorization), body });
    const credential = authorization ? authorization.replace("Bearer ", "") : request.url.split("/")[1].slice(3);
    response.writeHead(200, { "content-type": "text/plain", "x-seen": `it was ${credential}` });
    response.write(`you sent ${credential.slice(0, 9)}`);
    // The rest in a piece of its own.
    setTimeout(() => response.end(`${credential.slice(9)}, or ${Buffer.from(credential).toString("base64")}.`), 20);
  },
);
server.on("upgrade", (request, socket, head) => {
  const { host, authorization } = request.headers;
  socket.write("HTTP/1.1 101 Switching Protocols\r\nconnection: Upgrade\r\nupgrade: websocket\r\n\r\n");
  // One masked text frame shorter than 126 bytes: its head, its key, its
  // text. It is read once all that its head says has come, in however many
  // pieces that is.
  let frame = head;
  let isRead = false;
  const take = (piece) => {
    frame = Buffer.concat([frame, piece]);
    if (isRead || frame.length < 2 || frame.length < 6 + (frame[1] & 127)) return;
    isRead = true;
    const key = frame.subarray(2, 6);
    const text = frame.subarray(6, 6 + (frame[1] & 127)).map((byte, at) => byte ^ key[at % 4]);
    say({ host, method: request.method, path: digest(request.url), authorization: digest(authorization), body: digest(text) });
    socket.write(Buffer.concat([Buffer.from([0x81, text.length]), text]));
  };
  socket.on("data", take);
  take(Buffer.alloc(0));
  socket.on("error", () => {});
});
server.listen(Number(port), () => say({ listening: true }));
