// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The account pages' service worker, scoped to /account/. It keeps the
// pages, their script and their stylesheet, so a browser that visited once
// signs in while the directory is unreachable (plan §9). Each is fetched
// from the network first, so a fixed page reaches the next visit, and
// served from the cache when the network fails or is slower than
// NETWORK_MS, each under its address without the fragment, which may hold
// a request. Nothing else is touched: config.json, the directory's log and
// the registry always go to the network. What it keeps is of its own build
// alone, whose mark every file has in it and the store in its name. It is the
// whole set or none: where one file does not come the worker is not installed,
// so the one before stays with its set, and the browser tries again at the next
// visit.

import {BUILD} from "./build_mark.js"

const CACHE = `cyfr-account-${BUILD}`
const FILES = ["new", "sign", "device", "recover", "devices", "publishing", "account.js", "account.css"]
const NETWORK_MS = 3000

const kept = (url) => url.origin === self.location.origin && FILES.some((file) => new URL(file, self.registration.scope).pathname === url.pathname)

/** Keeps `response` in `cache` under `address`, where it is whole and of this build. Answers whether it is. */
async function keep(cache, address, response) {
  if (!response.ok || response.redirected || !(await response.clone().text()).includes(BUILD)) return false
  await cache.put(address, response)
  return true
}

self.addEventListener("install", (event) => {
  const fetched = async (cache, file) => {
    const {href} = new URL(file, self.registration.scope)
    if (!(await keep(cache, href, await fetch(href)))) throw new Error(`not of this build: ${file}`)
  }
  event.waitUntil(
    caches
      .open(CACHE)
      .then((cache) => Promise.all(FILES.map((file) => fetched(cache, file))))
      .then(() => self.skipWaiting())
  )
})

self.addEventListener("activate", (event) => {
  event.waitUntil(
    caches
      .keys()
      .then((keys) => Promise.all(keys.filter((key) => key.startsWith("cyfr-account-") && key !== CACHE).map((key) => caches.delete(key))))
      .then(() => self.clients.claim())
  )
})

self.addEventListener("fetch", (event) => {
  const request = event.request
  if (request.method !== "GET" || !kept(new URL(request.url))) return
  event.respondWith(respond(request))
})

async function respond(request) {
  const cache = await caches.open(CACHE)
  const page = new URL(request.url)
  page.hash = ""
  try {
    const response = await Promise.race([
      fetch(request),
      new Promise((_resolve, reject) => setTimeout(() => reject(new Error("slow")), NETWORK_MS))
    ])
    await keep(cache, page.href, response.clone())
    return response
  } catch (error) {
    const cached = await cache.match(page.href)
    if (cached) return cached
    throw error
  }
}
