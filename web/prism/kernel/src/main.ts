// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The kernel document: the one page at a home's own address, and what its
// script has of the browser it runs in.

import { pagesOf } from "./confirm.ts";
import style from "./kernel.css";
import { boot } from "./shell.ts";

const sheet = new CSSStyleSheet();
sheet.replaceSync(style);
document.adoptedStyleSheets = [sheet];

// Where this home's accounts live: the page says it before any script runs.
const directory = document.documentElement.getAttribute("data-account-directory") ?? "";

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
  pages: pagesOf(directory),
  leave: (url) => location.assign(url),
  fragment() {
    const fragment = location.hash.slice(1);
    if (fragment) history.replaceState(null, "", location.pathname);
    return fragment;
  },
  // The browser sends this page's own `Origin` with it, which is what the home's doors are held by. No script reads the cookie they set.
  post: (path, type, body) => fetch(path, { method: "POST", credentials: "same-origin", headers: { "content-type": type }, body }).catch(() => undefined),
  unlocking: location.pathname === "/auth/device/complete",
  arrived() {
    if (location.pathname !== "/") history.replaceState(null, "", "/");
  },
  now: () => performance.now(),
}).then((layer) => {
  // A card that moved, or that its person could not see, is not answered at once.
  addEventListener("resize", () => layer.rearm());
  document.addEventListener("visibilitychange", () => layer.rearm());
  // Back from the page a card was left for to be signed, as the browser kept this one: the card is answered again.
  addEventListener("pageshow", (event) => void (event.persisted && layer.rearm(true)));
});
