// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
// Built from web/account/src by web/account/build.mjs: 4a6587cc7ff43ac1
(() => {
  // build_mark.js
  var BUILD = "4a6587cc7ff43ac1";

  // sw.js
  var CACHE = `cyfr-account-${BUILD}`;
  var FILES = ["new", "sign", "device", "recover", "devices", "publishing", "account.js", "account.css"];
  var NETWORK_MS = 3e3;
  var kept = (url) => url.origin === self.location.origin && FILES.some((file) => new URL(file, self.registration.scope).pathname === url.pathname);
  async function keep(cache, address, response) {
    if (!response.ok || response.redirected || !(await response.clone().text()).includes(BUILD)) return false;
    await cache.put(address, response);
    return true;
  }
  self.addEventListener("install", (event) => {
    const fetched = async (cache, file) => {
      const { href } = new URL(file, self.registration.scope);
      if (!await keep(cache, href, await fetch(href))) throw new Error(`not of this build: ${file}`);
    };
    event.waitUntil(
      caches.open(CACHE).then((cache) => Promise.all(FILES.map((file) => fetched(cache, file)))).then(() => self.skipWaiting())
    );
  });
  self.addEventListener("activate", (event) => {
    event.waitUntil(
      caches.keys().then((keys) => Promise.all(keys.filter((key) => key.startsWith("cyfr-account-") && key !== CACHE).map((key) => caches.delete(key)))).then(() => self.clients.claim())
    );
  });
  self.addEventListener("fetch", (event) => {
    const request = event.request;
    if (request.method !== "GET" || !kept(new URL(request.url))) return;
    event.respondWith(respond(request));
  });
  async function respond(request) {
    const cache = await caches.open(CACHE);
    const page = new URL(request.url);
    page.hash = "";
    try {
      const response = await Promise.race([
        fetch(request),
        new Promise((_resolve, reject) => setTimeout(() => reject(new Error("slow")), NETWORK_MS))
      ]);
      await keep(cache, page.href, response.clone());
      return response;
    } catch (error) {
      const cached = await cache.match(page.href);
      if (cached) return cached;
      throw error;
    }
  }
})();
