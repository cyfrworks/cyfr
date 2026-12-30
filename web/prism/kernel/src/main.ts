// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The kernel document: the one page at a home's own address, and what its
// script has of the browser it runs in.

import families from "gathered:gen/allow";

import { gather } from "./allow.ts";
import { Guard } from "./cards.ts";
import { pagesOf } from "./confirm.ts";
import { el } from "./dom.ts";
import style from "./kernel.css";
import { boot } from "./shell.ts";

gather(families);

const sheet = new CSSStyleSheet();
sheet.replaceSync(style);
document.adoptedStyleSheets = [sheet];

// Where this home's accounts live: the page says it before any script runs.
const directory = document.documentElement.getAttribute("data-account-directory") ?? "";

const guard = new Guard(() => performance.now());
// A card or a question that moved, or that its person could not see, is not answered at once.
for (const moved of ["resize", "visibilitychange", "pageshow"]) addEventListener(moved, () => guard.arm());

// A page the browser kept in its memory shows what was so when it was left: whom it signed in, and which link was not used yet.
addEventListener("pageshow", ({ persisted }) => {
  if (persisted) location.reload();
});

void boot({
  dial(heard) {
    const socket = new WebSocket(`${location.protocol === "https:" ? "wss" : "ws"}://${location.host}/sync`);
    socket.onopen = heard.open;
    socket.onmessage = (event) => heard.message(event.data);
    socket.onclose = heard.close;
    return socket;
  },
  clock: { after: (ms, run) => setTimeout(run, ms), cancel: (timer) => clearTimeout(timer as number) },
  store: sessionStorage,
  pages: pagesOf(directory, location.origin),
  leave: (url) => location.assign(url),
  fragment() {
    const fragment = location.hash.slice(1);
    if (fragment) history.replaceState(null, "", location.pathname);
    return fragment;
  },
  // The browser sends this page's own `Origin` with it, which is what the home's doors are held by. No script reads the cookie they set.
  post: (path, body, { headers, signal = null } = {}) => fetch(path, { method: "POST", credentials: "same-origin", headers: { "content-type": "application/json", ...headers }, body, signal }).catch(() => undefined),
  // What a screen held in a hand keeps of pictures and models is less.
  room: (innerWidth < 720 ? 64 : 256) * 1024 * 1024,
  query() {
    const query = new URLSearchParams(location.search);
    history.replaceState(null, "", "/");
    return query;
  },
  page: location.pathname,
  arrived() {
    if (location.pathname !== "/") history.replaceState(null, "", "/");
  },
  guard,
  copy: (text) => navigator.clipboard.writeText(text),
  save(name, bytes) {
    const href = URL.createObjectURL(bytes);
    el("a", { href, download: name }).click();
    setTimeout(() => URL.revokeObjectURL(href), 60_000);
  },
});
