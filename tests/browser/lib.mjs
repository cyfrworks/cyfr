// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// What the browser harness's experiments share: the proxy every browser
// reaches the servers through and its TLS front for the homes, the
// browsers launched to trust the run's authority, a browser given a home's
// cookie, the harness's own pages and the checks made with them, Chromium's
// virtual WebAuthn authenticator, and a proof's asks of its run.sh and the
// redaction of what it writes. The account pages a proof drives are
// account.mjs's.
//
// Every cell of a run is a home (tests/browser/harness.sh `browser_home`):
// at a `.test` hostname of its own, reached at https://HOST, one or several
// at once. A proof of one cell runs it as the home `cyfr.test`
// (`browser_cell`). A browser asks the proxy for a tunnel to HOST (a name no
// browser exempts from its proxy, as each exempts loopback addresses
// differently), and the proxy hands the tunnel to its TLS front, which
// presents the certificate the run's authority issued for HOST and forwards
// each request and WebSocket upgrade to the home's proxy listener, the one
// that trusts forwarded headers, as the stack's Caddy forwards to a home's,
// with X-Forwarded-For, -Proto and -Host. The front answers the harness's own
// pages (HARNESS) on every home itself, and accounts for every request, the
// cookies it carried and the cookies its answer set. A name the proxy does not
// route gets no tunnel, and nothing is answered over plain HTTP. The proxy
// keeps an account of each request that reached the network, a tunnel asked
// for among them.

import { createServer, request as forward } from "node:http";
import { createServer as createFront } from "node:https";
import { createSecureContext } from "node:tls";
import { existsSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { randomBytes } from "node:crypto";
import { connect } from "node:net";

import { launch } from "./launch.mjs";

// Playwright's library, where it is installed (harness.sh `playwright_run`
// mounts it). A run that launches no browser uses this file without it, and
// any use of a browser type then throws the import's own error.
export const { chromium, firefox, webkit } = await import("playwright-core").catch((error) => {
  const absent = new Proxy({}, { get() { throw error; } });
  return { chromium: absent, firefox: absent, webkit: absent };
});

// The session cookie of a home's https address.
export const SESSION_COOKIE = { name: "__Host-cyfr_session", sameSite: "Strict" };

export const SITE = "cyfr.test";
// Where the run's authority is mounted (harness.sh `playwright_run`).
const AUTHORITY = "/authority";
// The harness's own pages, which the front answers on every home.
export const HARNESS = "/__harness";

const MAX_BODY = 256 * 1024;
// How long a home has to answer the check that it answers at all.
const HOME_ANSWER_MS = 10_000;

// The run's homes, the names its authority did not sign and the routed names
// (services that are no home, harness.sh `browser_routed`), as
// /authority/homes.json has them (harness.sh `browser_homes_file`): each with
// its name, hostname, origin, the certificate and key the front presents for
// it, and the port of the listener its requests go to.
export function readHomes(file = `${AUTHORITY}/homes.json`) {
  const { homes, unsigned, routed } = JSON.parse(readFileSync(file, "utf8"));
  const site = (row) => ({ ...row, origin: `https://${row.host}` });
  return { homes: homes.map(site), unsigned: unsigned.map(site), routed: routed.map(site) };
}

// The routed name `name` among `routed` (`readHomes`), or a throw naming it.
export function routedNamed(routed, name) {
  const found = routed.find((r) => r.name === name);
  if (!found) throw new Error(`the run routes no service named ${name}`);
  return found;
}

// The home of `host` among `homes` (`readHomes`), or a throw naming it.
export function homeOf(homes, host = SITE) {
  const home = homes.find((h) => h.host === host);
  if (!home) throw new Error(`the run has no home named ${host}`);
  return home;
}

// Keep a listener for the socket's whole lifetime, including the idle
// interval after a response and the interval after HTTP hands off an
// upgrade. Only operations still using it are failed by a peer's reset.
const sockets = new WeakMap();
function watchSocket(socket, errors, peer, fail = null) {
  let state = sockets.get(socket);
  if (!state) {
    state = { active: new Set(), errors, peer };
    sockets.set(socket, state);
    // Observe the active owners before HTTP propagates the error and
    // settles their requests.
    socket.prependListener("error", (error) => {
      const entry = { at: Date.now(), peer: state.peer, code: error.code ?? null, message: error.message, active: state.active.size > 0 };
      state.errors.push(entry);
      console.error(`browser harness: ${entry.peer}: ${error.message} (${entry.active ? "request failed" : "idle connection"})`);
      for (const reject of [...state.active]) reject(error);
      socket.destroy();
    });
  }
  // An agent may reuse a readiness-check socket for a forwarded request.
  // Its current owner receives the record, including a later idle reset.
  state.errors = errors;
  state.peer = peer;
  if (fail) state.active.add(fail);
  return () => state.active.delete(fail);
}

function watchServer(server, errors, peer) {
  server.on("connection", (socket) => watchSocket(socket, errors, peer));
  server.on("secureConnection", (socket) => watchSocket(socket, errors, `${peer} TLS`));
  server.on("request", (req, res) => {
    const stop = watchSocket(req.socket, errors, peer, (error) => res.destroy(error));
    req.on("error", (error) => res.destroy(error));
    res.on("error", () => req.destroy());
    res.once("finish", stop);
    res.once("close", stop);
  });
}

// Both forwarding paths own the incoming streams, the outgoing request
// and its response. A partial response fails the request too; an error
// listener on ClientRequest alone does not cover IncomingMessage.
function relay(req, res, account, errors, options, peer, answered = () => {}) {
  let done = false;
  let outbound;
  const release = [watchSocket(req.socket, errors, "browser", fail)];
  function finish() {
    done = true;
    for (const stop of release) stop();
  }
  function fail(error) {
    if (done) return;
    account.error = error.message;
    finish();
    outbound?.destroy();
    if (res.destroyed) return;
    if (res.headersSent) res.destroy(error);
    else {
      account.status = 502;
      res.writeHead(502, { "content-type": "text/plain" });
      res.end(`proxy: ${peer}: ${error.message}`);
    }
  }
  req.on("error", fail);
  res.on("error", fail);
  res.once("finish", finish);
  res.once("close", () => {
    if (!done) outbound?.destroy();
    finish();
  });
  outbound = forward(options, (upstream) => {
    upstream.on("error", fail);
    upstream.once("close", () => {
      if (!upstream.complete) fail(new Error("the upstream response closed before completing"));
    });
    if (done) {
      upstream.resume();
      return;
    }
    answered(upstream);
    account.status = upstream.statusCode;
    res.writeHead(upstream.statusCode, upstream.rawHeaders);
    upstream.pipe(res);
  });
  outbound.on("socket", (socket) => {
    const stop = watchSocket(socket, errors, peer, fail);
    if (done) stop();
    else release.push(stop);
  });
  outbound.on("error", fail);
  req.pipe(outbound);
}

// The harness's proxy, returned once every one of `homes` answers on its
// hostname; otherwise it throws naming each cell that does not. `homes`,
// `unsigned` and `routed` are `readHomes`'s: a routed name is no home, but a
// service a proof starts beside its cells, such as a registry, and is routed as
// a home is but asked no readiness check. With `bodies`, each request's body
// (its first 256 KiB, as text) is kept in its account as `body`.
// `proxy.refusals` lists each TLS handshake a browser broke off, with the name
// it asked for. `proxy.errors` records socket errors, including whether a
// request or WebSocket was active; a failed forwarded request also carries
// `error` in `proxy.seen`.
export async function startProxy({ bodies = false, homes = [], unsigned = [], routed = [] } = {}) {
  const routes = new Map([...homes, ...unsigned, ...routed].map((route) => [route.host, route]));
  // Nothing is answered over plain HTTP: a home answers HTTPS alone, and the
  // run has no server for any other name.
  const proxy = createServer((req, res) => {
    const url = new URL(req.url, `http://${req.headers.host}`);
    proxy.seen.push({
      at: Date.now(),
      method: req.method,
      url: url.href,
      host: url.hostname,
      origin: req.headers.origin ?? null,
      referer: req.headers.referer ?? null,
      cookie: !!req.headers.cookie,
      status: 421,
    });
    res.writeHead(421, { "content-type": "text/plain" });
    res.end(`proxy: ${url.hostname} is not answered over plain HTTP`);
    req.resume();
  });
  proxy.seen = [];
  proxy.refusals = [];
  proxy.errors = [];
  watchServer(proxy, proxy.errors, "proxy");
  // A browser tunnels HTTPS and a WebSocket through an HTTP proxy with
  // CONNECT: a routed name's tunnel goes to the TLS front, and no other is
  // opened.
  const front = startFront(proxy, routes, { bodies });
  proxy.on("connect", (req, socket, head) => {
    const [host] = req.url.split(":");
    if (!routes.has(host)) {
      socket.end("HTTP/1.1 403 Forbidden\r\n\r\n");
      return;
    }
    proxy.seen.push({ at: Date.now(), method: "CONNECT", url: req.url, host, origin: null, referer: null, conditional: false });
    socket.write("HTTP/1.1 200 Connection Established\r\n\r\n");
    if (head && head.length) socket.unshift(head);
    front.emit("connection", socket);
  });
  await new Promise((resolve) => proxy.listen(0, "127.0.0.1", resolve));

  const silent = (await Promise.all(homes.map(async (home) => [home, await answers(home)])))
    .filter(([, why]) => why);
  if (silent.length) {
    proxy.close();
    throw new Error(silent.map(([home, why]) =>
      `the cell ${home.name} does not answer on its hostname ${home.host} (127.0.0.1:${home.port}): ${why}`).join("; "));
  }
  return proxy;
}

// The front that terminates TLS for every routed name, with the
// certificate the harness made for it, and forwards its requests to its
// listener. A request whose Host is not the name its handshake asked for is
// misdirected (421).
function startFront(proxy, routes, { bodies }) {
  const contexts = new Map([...routes.values()].map((route) =>
    [route.host, createSecureContext({ cert: readFileSync(route.cert), key: readFileSync(route.key) })]));
  const hostOf = (req) => (req.headers.host ?? "").replace(/:\d+$/, "");
  const routed = (req) => {
    const host = hostOf(req);
    const route = routes.get(host);
    return route && req.socket.servername === host ? route : null;
  };
  // What the stack's Caddy sends beside the request: the browser's address,
  // the scheme and the host it asked for, never a browser's own claim.
  const forwarded = (req) => ({
    "x-forwarded-for": (req.socket.remoteAddress ?? "127.0.0.1").replace(/^::ffff:/, ""),
    "x-forwarded-proto": "https",
    "x-forwarded-host": req.headers.host,
  });
  const own = (headers) => Object.fromEntries(
    Object.entries(headers).filter(([name]) => !name.startsWith("x-forwarded-")));

  const front = createFront({ SNICallback: (name, done) => done(null, contexts.get(name)) }, (req, res) => {
    const host = hostOf(req);
    const url = new URL(req.url, `https://${host}`);
    const route = routed(req);
    const account = {
      at: Date.now(),
      method: req.method,
      url: url.href,
      host,
      home: route ? route.name : null,
      origin: req.headers.origin ?? null,
      referer: req.headers.referer ?? null,
      cookie: !!req.headers.cookie,
      cookies: cookiePairs(req.headers.cookie),
      fetch: {
        site: req.headers["sec-fetch-site"] ?? null,
        dest: req.headers["sec-fetch-dest"] ?? null,
        mode: req.headers["sec-fetch-mode"] ?? null,
      },
      conditional: !!(req.headers["if-none-match"] || req.headers["if-modified-since"]),
      setCookies: [],
    };
    proxy.seen.push(account);
    if (bodies) {
      account.body = "";
      req.on("data", (chunk) => {
        if (account.body.length < MAX_BODY) account.body += chunk.toString("utf8");
      });
    }
    const reply = (status, headers, body) => {
      account.status = status;
      res.writeHead(status, headers);
      res.end(body ?? "");
      req.resume();
    };
    if (!route) {
      reply(421, { "content-type": "text/plain" }, `proxy: ${host} is not the name this connection asked for`);
      return;
    }
    if (url.pathname.startsWith(`${HARNESS}/`)) {
      account.harness = url.pathname.slice(HARNESS.length + 1);
      reply(...harnessPage(url));
      return;
    }
    relay(req, res, account, proxy.errors,
      {
        host: "127.0.0.1", port: route.port, method: req.method, path: url.pathname + url.search,
        headers: { ...own(req.headers), ...forwarded(req) },
      },
      `the cell ${route.name} on ${host} (127.0.0.1:${route.port})`, (upstream) => {
        account.setCookies = cookiePairs(upstream.headers["set-cookie"]);
        account.answered = {
          policy: upstream.headers["content-security-policy"] ?? null,
          frameOptions: upstream.headers["x-frame-options"] ?? null,
        };
      });
  });
  watchServer(front, proxy.errors, "front");
  // A home's WebSocket, inside its TLS tunnel.
  front.on("upgrade", (req, socket, head) => {
    const host = hostOf(req);
    const url = new URL(req.url, `https://${host}`);
    const route = routed(req);
    const account = {
      at: Date.now(), method: "UPGRADE", url: url.href, host, home: route ? route.name : null,
      origin: req.headers.origin ?? null, referer: null, cookie: !!req.headers.cookie,
      cookies: cookiePairs(req.headers.cookie), conditional: false, setCookies: [],
    };
    proxy.seen.push(account);
    if (!route) {
      socket.destroy();
      return;
    }
    const upstream = connect(route.port, "127.0.0.1", () => {
      const lines = [`${req.method} ${url.pathname}${url.search} HTTP/1.1`];
      for (let i = 0; i < req.rawHeaders.length; i += 2) {
        if (!req.rawHeaders[i].toLowerCase().startsWith("x-forwarded-")) lines.push(`${req.rawHeaders[i]}: ${req.rawHeaders[i + 1]}`);
      }
      for (const [name, value] of Object.entries(forwarded(req))) lines.push(`${name}: ${value}`);
      upstream.write(lines.join("\r\n") + "\r\n\r\n");
      if (head && head.length) upstream.write(head);
      socket.pipe(upstream).pipe(socket);
    });
    // Each end closes with the other, so the home sees the browser's socket go
    // and the browser the home's.
    socket.on("close", () => upstream.destroy());
    upstream.on("close", () => socket.destroy());
    const stopUpstream = watchSocket(upstream, proxy.errors, `the ${host} WebSocket`, (error) => {
      account.error = error.message;
      socket.destroy();
    });
    const stopSocket = watchSocket(socket, proxy.errors, "browser WebSocket", (error) => {
      account.error = error.message;
      upstream.destroy();
    });
    const finished = () => {
      stopUpstream();
      stopSocket();
    };
    upstream.once("close", finished);
    socket.once("close", finished);
  });
  // A browser that refuses the certificate breaks the handshake off.
  front.on("tlsClientError", (error, socket) => {
    watchSocket(socket, proxy.errors, "front TLS handshake");
    proxy.refusals.push({ at: Date.now(), host: socket.servername || null, error: error.code || error.message });
  });
  return front;
}

// Whether `home`'s cell answers its readiness check as its hostname on its
// proxy listener, as the front would ask it: nothing when it does, and why
// not when it does not.
async function answers(home) {
  try {
    const { status } = await askHome(home, "/api/health/ready", {}, { timeoutMs: HOME_ANSWER_MS });
    return status === 200 ? null : `its readiness check answered ${status}`;
  } catch (error) {
    return error.message;
  }
}

// A GET of `path` from `home`'s cell as the front forwards a browser's
// request for it, with `headers` beside the front's own: its status, its
// headers and its body as text. A check of the server itself, which no
// browser makes.
export function askHome(home, path, headers = {}, { timeoutMs = 30_000 } = {}) {
  return new Promise((resolve, reject) => {
    const errors = [];
    let stop = () => {};
    let done = false;
    const finish = (error, answer) => {
      if (done) return;
      done = true;
      stop();
      if (error) reject(error);
      else resolve(answer);
    };
    const req = forward({
      host: "127.0.0.1", port: home.port, method: "GET", path,
      headers: {
        ...headers, host: home.host,
        "x-forwarded-for": "127.0.0.1", "x-forwarded-proto": "https", "x-forwarded-host": home.host,
      },
      timeout: timeoutMs,
    }, (res) => {
      let body = "";
      res.setEncoding("utf8");
      res.on("data", (chunk) => { body += chunk; });
      res.on("error", (error) => finish(error));
      res.on("end", () => finish(null, { status: res.statusCode, headers: res.headers, body }));
    });
    req.on("socket", (socket) => {
      stop = watchSocket(socket, errors, `askHome ${home.host}`, (error) => finish(error));
      if (done) stop();
    });
    req.on("timeout", () => req.destroy(new Error(`no answer within ${timeoutMs} ms`)));
    req.on("error", (error) => finish(error));
    req.end();
  });
}

// Each `name=value` pair of a Cookie header, or of every Set-Cookie line.
function cookiePairs(header) {
  if (!header) return [];
  const lines = Array.isArray(header) ? header.map((line) => line.split(";")[0]) : header.split(";");
  return lines.map((pair) => pair.trim()).filter(Boolean).map((pair) => {
    const at = pair.indexOf("=");
    return at < 0 ? ["", pair] : [pair.slice(0, at), pair.slice(at + 1)];
  });
}

// The harness's own pages, which the front answers on every home and no
// cell ever serves: `page`, an empty document under no policy, which an
// experiment fills; `fragment`, which carries its fragment on to `?next=`
// by a top-level navigation of its own and, without `next`, is titled
// `arrived`.
function harnessPage(url) {
  const headers = { "content-type": "text/html; charset=utf-8", "cache-control": "no-store" };
  const html = (title, script = "") =>
    `<!doctype html><html><head><meta charset="utf-8"><title>${title}</title>${script}</head><body></body></html>`;
  switch (url.pathname) {
    case `${HARNESS}/page`:
      return [200, headers, html("harness")];
    case `${HARNESS}/fragment`:
      return [200, headers, html("relay", `<script>
        const next = new URLSearchParams(location.search).get("next");
        if (next) location.assign(next + location.hash);
        else document.title = "arrived";
      </script>`)];
    default:
      return [404, { "content-type": "text/plain" }, "no such harness page"];
  }
}

// A browser of the matrix, reaching everything through `proxy`. Inside a
// container with the run's authority every browser trusts it
// (harness.sh `playwright_run`); Chromium is launched as its full build,
// which reads the managed policy that says so, where its headless shell
// reads none.
export function launchBrowser(name, proxy, options = {}) {
  const type = { chromium, firefox, webkit }[name];
  if (!type) throw new Error(`no browser named ${name}`);
  return launch(type, {
    ...(name === "chromium" ? { channel: "chromium" } : {}),
    ...options,
    proxy: { server: `http://127.0.0.1:${proxy.address().port}` },
  });
}

// Chromium's virtual WebAuthn authenticator for `page`: a platform
// authenticator that holds resident keys and verifies its user, present at
// every ceremony, as a passkey needs. `credentials()` lists what it holds;
// `add(credential)` gives it a credential another authenticator listed, as
// a synced passkey reaches another device of the person's, its count
// carried along so no home sees it fall; `remove()` takes it away.
// Chromium's alone: neither Firefox nor WebKit offers one to Playwright.
export async function virtualAuthenticator(page, options = {}) {
  const name = page.context().browser()?.browserType().name();
  if (name !== "chromium") throw new Error(`the virtual WebAuthn authenticator is Chromium's, not ${name}'s`);
  const cdp = await page.context().newCDPSession(page);
  await cdp.send("WebAuthn.enable", { enableUI: false });
  const { authenticatorId } = await cdp.send("WebAuthn.addVirtualAuthenticator", {
    options: {
      protocol: "ctap2", transport: "internal", hasResidentKey: true, hasUserVerification: true,
      isUserVerified: true, automaticPresenceSimulation: true, ...options,
    },
  });
  return {
    id: authenticatorId,
    credentials: async () => (await cdp.send("WebAuthn.getCredentials", { authenticatorId })).credentials,
    add: (credential) => cdp.send("WebAuthn.addCredential", { authenticatorId, credential }),
    remove: async () => {
      await cdp.send("WebAuthn.removeVirtualAuthenticator", { authenticatorId });
      await cdp.detach();
    },
  };
}

// What makes the page a secure context whose WebCrypto works: its
// protocol, `isSecureContext`, `crypto.subtle`, and a digest made with it.
export function secureContext(page) {
  return page.evaluate(async () => {
    let digest = false;
    try {
      digest = (await crypto.subtle.digest("SHA-256", new TextEncoder().encode("cyfr"))).byteLength === 32;
    } catch {
      digest = false;
    }
    return {
      url: location.href, protocol: location.protocol, secure: self.isSecureContext === true,
      subtle: !!(self.crypto && self.crypto.subtle), digest,
    };
  });
}

// The harness's fragment fixture: a fragment of `size` bytes carried from
// home `from` to home `to` and back by top-level navigations each page
// makes itself, as a sign-in's request and answer travel to the account
// pages and back, and read where it arrived. `intact`
// when what arrived is what was sent; `leaked` when any request the proxy
// saw carried it, in its address or its referrer.
export async function roundTripFragment(page, proxy, from, to, { size = 16 * 1024, timeoutMs = 30_000 } = {}) {
  const fragment = randomBytes(size).toString("base64url").slice(0, size);
  const relay = (home, next) => `${home.origin}${HARNESS}/fragment${next ? `?next=${encodeURIComponent(next)}` : ""}`;
  const home = relay(from);
  const mark = proxy.seen.length;
  await page.goto(`${relay(from, relay(to, home))}#${fragment}`, { waitUntil: "commit", timeout: timeoutMs });
  await page.waitForURL((url) => `${url.origin}${url.pathname}${url.search}` === home, { timeout: timeoutMs });
  await page.waitForFunction(() => document.title === "arrived", null, { timeout: timeoutMs });
  const arrived = (await page.evaluate(() => location.hash)).slice(1);
  const since = proxy.seen.slice(mark);
  const probe = fragment.slice(0, 64);
  return {
    size,
    intact: arrived === fragment,
    arrived: arrived.length,
    hops: since.filter((r) => r.harness === "fragment").map((r) => `${r.host} (${r.fetch.site})`),
    leaked: since.some((r) => r.url.includes(probe) || (r.referer ?? "").includes(probe)),
  };
}

// The request a page of `parent` makes for `path` of `target` into a
// frame, as the proxy saw it: its destination and site, the status the
// cell answered, and the names of the cookies that answer set.
export async function framedRequest(page, proxy, parent, target, path, { timeoutMs = 30_000 } = {}) {
  await page.goto(`${parent.origin}${HARNESS}/page`);
  const src = `${target.origin}${path}`;
  const mark = proxy.seen.length;
  await page.evaluate((url) => {
    const frame = document.createElement("iframe");
    frame.src = url;
    document.body.append(frame);
  }, src);
  const seen = await waitFor(
    () => proxy.seen.slice(mark).find((r) => r.url === src && r.method === "GET" && r.status !== undefined),
    { timeoutMs, what: `the framed request for ${src}` });
  return {
    url: src, dest: seen.fetch.dest, site: seen.fetch.site, status: seen.status,
    sets: seen.setCookies.map(([name]) => name),
  };
}

// Every request to one host that carried a cookie another host set, by
// its answer (a Set-Cookie the proxy saw) or by its script (`scripted`,
// each `{ host, name, value }`): `{ to, name, from }` for each.
export function crossedCookies(seen, scripted = []) {
  const setters = new Map();
  const set = (host, name, value) => {
    const key = `${name}=${value}`;
    if (!setters.has(key)) setters.set(key, new Set());
    setters.get(key).add(host);
  };
  for (const r of seen) for (const [name, value] of r.setCookies ?? []) set(r.host, name, value);
  for (const { host, name, value } of scripted) set(host, name, value);
  const crossed = [];
  for (const r of seen) {
    for (const [name, value] of r.cookies ?? []) {
      const hosts = setters.get(`${name}=${value}`);
      if (hosts && !hosts.has(r.host)) crossed.push({ to: r.host, name, from: [...hosts] });
    }
  }
  return crossed;
}

export const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

// A browser context signed in as whoever `cookie` is a session of: the value
// the home at `base` set when they signed in, as a sign-in leaves it.
export async function signedIn(browser, base, cookie) {
  const context = await browser.newContext({ viewport: { width: 1280, height: 800 } });
  await context.addCookies([{
    ...SESSION_COOKIE, value: cookie, url: base, httpOnly: true, secure: new URL(base).protocol === "https:",
  }]);
  return context;
}

// `what` names the condition in the timeout's error: a string, or a
// function read at the timeout.
export async function waitFor(check, { timeoutMs = 30_000, stepMs = 25, what = "a condition" } = {}) {
  const deadline = Date.now() + timeoutMs;
  for (;;) {
    const value = await check();
    if (value) return value;
    if (Date.now() > deadline) throw new Error(`timed out waiting for ${typeof what === "function" ? what() : what}`);
    await sleep(stepMs);
  }
}

export const BROWSERS = ["chromium", "firefox", "webkit"];

// ---------------------------------------------------------------------------
// A proof's asks of its run.sh, and what it may write
// ---------------------------------------------------------------------------

let asks = 0;

// The server's part of a step, asked of the proof's run.sh through the
// output directory `outDir`: `request` is written as ask-N.json,
// whole once it appears, and the answer is read from answer-N.json, which
// run.sh writes aside and renames (harness.sh `answer_asks`, which removes
// the ask first). N counts this process's asks from 1. Where proofs ask
// differently, the difference is an option: `timeoutMs`, how long run.sh
// has to answer; `secret`, the answer is removed once read; `refuseError`,
// an answer naming an `error` throws unless the request says `tolerate`;
// `answers`, a list each answer's text is added to as read.
export async function ask(request, { outDir, timeoutMs = 120_000, secret = false, refuseError = false, answers = null } = {}) {
  const id = ++asks;
  const answer = join(outDir, `answer-${id}.json`);
  writeFileSync(join(outDir, `ask-${id}.part`), JSON.stringify(request));
  renameSync(join(outDir, `ask-${id}.part`), join(outDir, `ask-${id}.json`));
  const deadline = Date.now() + timeoutMs;
  while (!existsSync(answer)) {
    if (Date.now() > deadline) throw new Error(`run.sh never answered ${request.op} within ${timeoutMs} ms`);
    await sleep(100);
  }
  const text = readFileSync(answer, "utf8");
  if (secret) {
    rmSync(answer, { force: true });
    rmSync(join(outDir, `ask-${id}.json`), { force: true });
  }
  if (answers) answers.push(text);
  const answered = JSON.parse(text);
  if (refuseError && answered.error && !request.tolerate) throw new Error(`run.sh: ${request.op}: ${answered.error}`);
  return answered;
}

// The marker a known secret, and a secret-named value, is replaced by.
export const MARKER = "[secret]";

const SECRET_KEYS = ["session", "token", "proof", "cookie", "setup_token"];
const KEYED = new RegExp(`((?:\\\\)?"(?:${SECRET_KEYS.join("|")})(?:\\\\)?"\\s*:\\s*(?:\\\\)?")(?:[^"\\\\]|\\\\(?!"))*`, "g");
// What hides itself wherever it stands, each with how much of it is printed: what
// is behind the # of a link that opens something, a private link, a cookie's
// line, and the cookie of a session.
const SHAPES = [
  [/(\/(?:setup|invite|open|device)#)[^\s"'\\]+/g, `$1${MARKER}`],
  [/(cyfr:\/\/)[^\s"'\\]+/g, `$1${MARKER}`],
  [/^([ \t]*(?:set-cookie|cookie)[ \t]*:).*$/gim, `$1 ${MARKER}`],
  [/((?:__Host-)?cyfr_session=)[^;\s"'\\&,}]+/g, `$1${MARKER}`],
];
// A terminal's code to scan is a link that no pattern of letters finds: its
// lines go whole.
const QR = /^.*[█▀▄].*(?:\n|$)/gm;
// The shortest part of a known value, at the text's end, that is replaced.
const TAIL = 4;

// `text` as a proof may write it, in a record, a log line or a failed run's
// output. Every value of `secrets` is replaced by MARKER, and so is its first
// four or more characters where the text ends with them (a line cut short may
// end inside one). So is the value of a key that names one (SECRET_KEYS),
// quoted plainly or escaped inside JSON, to its closing quote or the text's
// end, a bearer's credential, and what SHAPES and QR find. A value before an escaped quote leaves the
// escape, so JSON text stays JSON. Applied again, it changes nothing.
export function redact(text, secrets = []) {
  let out = String(text);
  // Longest first, so a value that holds another goes whole.
  for (const secret of secrets.filter(Boolean).sort((a, b) => b.length - a.length)) {
    out = out.split(secret).join(MARKER);
    for (let n = secret.length - 1; n >= TAIL; n--) {
      if (out.endsWith(secret.slice(0, n))) {
        out = out.slice(0, -n) + MARKER;
        break;
      }
    }
  }
  for (const [shape, printed] of SHAPES) out = out.replace(shape, printed);
  return out
    .replace(QR, "")
    .replace(KEYED, `$1${MARKER}`)
    .replace(/(Bearer\s+)(?!\[secret\])[^\s"'\\]+/gi, `$1${MARKER}`);
}
