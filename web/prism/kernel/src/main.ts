// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The kernel document: the one page at a home's own address, and what its
// script has of the browser it runs in.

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
  pages: URL.canParse(directory) ? new URL(directory).origin : "",
  leave: (url) => location.assign(url),
  fragment() {
    const fragment = location.hash.slice(1);
    if (fragment) history.replaceState(null, "", location.pathname);
    return fragment;
  },
  async door(body) {
    try {
      const answer = await fetch("/auth/sign-in", {
        method: "POST",
        credentials: "same-origin",
        headers: { "content-type": "application/json" },
        body: JSON.stringify(body),
      });
      return answer.ok ? await answer.json() : undefined;
    } catch {
      return undefined;
    }
  },
  now: () => performance.now(),
}).then((layer) => {
  // A card that moved, or that its person could not see, is not answered at once.
  addEventListener("resize", () => layer.rearm());
  document.addEventListener("visibilitychange", () => layer.rearm());
});
