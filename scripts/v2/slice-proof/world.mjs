// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Stands in for everything outside a home that the slice meets, each by its
// own name over HTTPS:
//
//   dir.test              the account directory, with the log of the account
//                         the directory's fixture holds, and the page that
//                         account signs on. Its passkey is the browser's.
//   api.openai.com        a model (`model.mjs`).
//   api.telegram.org      three chat apps (`chats.mjs`). Discord's Gateway
//   discord.com           is a WebSocket, first at its own name and then at
//   *.discord.gg          one it gave for the session.
//   graph.facebook.com
//   wttr.in               a forecast.
//
// The proof steers it on a port of its own, over plain HTTP, and reads from
// it each request it was made, without its credential (`asked.mjs`).
//
//   node world.mjs <folder of tls.crt and tls.key> <fixture>

import { readFileSync } from "node:fs";
import { createServer as plain } from "node:http";
import { createServer } from "node:https";

import { asked, json, keep, sha256 } from "./asked.mjs";
import { discord, gateway, happening, telegram, whatsapp } from "./chats.mjs";
import { model, release } from "./model.mjs";

const [folder, fixture] = process.argv.slice(2);
const { directory, entries, keys } = JSON.parse(readFileSync(fixture, "utf8"));
const LOG = [entries["genesis-alice"], entries["add-passkey"]];
const PERSON = `per_${sha256(LOG[0])}`;

// ── the account directory ───────────────────────────────────

/** The account's page: its passkey signs the digest of what the fragment asks, and the answer goes back in the fragment of the page that asked. */
const SIGN = `<!doctype html><html lang="en"><meta charset="utf-8"><title>Sign</title><h1 id="what"></h1><button id="sign">Sign</button><p id="why"></p><script type="module">
const encode = (bytes) => btoa(String.fromCharCode(...new Uint8Array(bytes))).replaceAll("+", "-").replaceAll("/", "_").replaceAll("=", "");
const decode = (text) => Uint8Array.from(atob(text.replaceAll("-", "+").replaceAll("_", "/")), (c) => c.charCodeAt(0));
const asked = decode(location.hash.slice(1));
const request = JSON.parse(new TextDecoder().decode(asked));
document.getElementById("what").textContent = request.purpose === "sign_in" ? "Sign in to " + request.audience : request.title;
document.getElementById("sign").onclick = async () => {
  try {
    const { response } = await navigator.credentials.get({
      publicKey: {
        challenge: await crypto.subtle.digest("SHA-256", asked),
        rpId: location.hostname,
        allowCredentials: [{ type: "public-key", id: decode("${keys["alice-passkey"].credential_id}") }],
        userVerification: "required",
      },
    });
    const answer = {
      authenticator_data: encode(response.authenticatorData),
      challenge: request.challenge,
      client_data: encode(response.clientDataJSON),
      credential_id: "${keys["alice-passkey"].credential_id}",
      identifier: "${PERSON}",
      signature: encode(response.signature),
    };
    location.replace(request.return + "#" + encode(new TextEncoder().encode(JSON.stringify(answer))));
  } catch (why) {
    document.getElementById("why").textContent = String(why);
  }
};
</script>`;

function account(request, response) {
  const { pathname, searchParams } = new URL(request.url, directory);
  if (pathname === "/account/sign") return response.writeHead(200, { "content-type": "text/html; charset=utf-8" }).end(SIGN);
  if (pathname !== `/directory/v1/${PERSON}`) return json(response, { error: "not_found" }, 404);
  const from = Number(searchParams.get("after") ?? -1) + 1;
  json(response, { identifier: PERSON, from, next: null, head: `sha256:${sha256(LOG.at(-1))}`, length: LOG.length, entries: LOG.slice(from).map((entry) => JSON.parse(entry)) });
}

// ── the forecast ────────────────────────────────────────────

function forecast(request, response) {
  const { pathname } = new URL(request.url, "https://wttr.in");
  keep("wttr.in", request, request.url, undefined, "");
  json(response, {
    current_condition: [{ temp_C: "18", temp_F: "64", FeelsLikeC: "17", FeelsLikeF: "63", humidity: "60", windspeedKmph: "11", winddir16Point: "NW", weatherDesc: [{ value: "Partly cloudy" }] }],
    nearest_area: [{ areaName: [{ value: decodeURIComponent(pathname.slice(1)) }], country: [{ value: "France" }], region: [{ value: "" }] }],
  });
}

// ── the listeners ───────────────────────────────────────────

const read = async (request) => {
  let body = "";
  for await (const piece of request) body += piece;
  return body;
};
/** Who answers at each name, and who opens a socket there. */
const HOSTS = new Map([["dir.test", account], ["api.openai.com", model], ["api.telegram.org", telegram], ["discord.com", discord], ["graph.facebook.com", whatsapp], ["wttr.in", forecast]]);
const SOCKETS = new Map([["gateway.discord.gg", gateway], ["gateway-slice.discord.gg", gateway]]);
const nobody = (request, response) => void response.writeHead(421).end();
const world = createServer({ cert: readFileSync(`${folder}/tls.crt`), key: readFileSync(`${folder}/tls.key`) }, async (request, response) => {
  const body = await read(request);
  const answers = HOSTS.get(request.headers.host) ?? nobody;
  await answers(request, response, body);
});
world.on("upgrade", (request, stream, first) => {
  const opens = SOCKETS.get(request.headers.host);
  if (opens) opens(request, stream, first);
  else stream.destroy();
});
/** What the proof does to it, each answered with what came of it. */
const STEERED = new Map([["/asked", () => asked], ["/release", release], ...Object.entries(happening).map(([what, happens]) => [`/${what}`, happens])]);
const steering = plain(async (request, response) => {
  const body = await read(request);
  const does = STEERED.get(request.url);
  if (!does) return json(response, { error: "not_found" }, 404);
  json(response, (await does(JSON.parse(body || "{}"))) ?? {});
});
world.listen(443, () => steering.listen(8080, () => process.stdout.write('{"listening":true}\n')));
