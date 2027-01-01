// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A person's paired devices, those that ask to be, and their sessions.

import { el } from "../dom.ts";
import { codeOf } from "../../../shared/src/code.ts";
import { quoted, titled } from "../../../shared/src/names.ts";
import { type Ground, type Page, empty, part, pill, row, security, when } from "../parts.ts";

/** How a device stands, as its row says it. */
const STANDS = { admitted: "Paired", suspended: "Suspended", key_gone: "Out", removed: "Removed" };

export function devices(ground: Ground, page: Page): void {
  const { kernel } = ground;
  const sessions = el("div", { class: "rows" });
  /** The device that opened the session this page is in, where one did. */
  let own: string | undefined;
  const list = page.list(
    async (after) => {
      const { listed } = await kernel.call("session.list", after ? { after } : {});
      const rows = listed.sessions.map(({ address, here, opened_at, expires_at }) =>
        row(address, el("div", { class: "setting-meta" }, here && pill("This session"), `Opened ${when(opened_at)} · Expires ${when(expires_at)}`)),
      );
      own = listed.sessions.find(({ here }) => here)?.device;
      sessions.replaceChildren(...(rows.length > 0 ? rows : [empty("No active sessions.")]));
      return { items: listed.devices, next: listed.more ? listed.devices.at(-1)?.device : undefined };
    },
    ({ device, calls_itself, state, at, here_at }, again, called) => row(called, el("div", { class: "setting-meta" }, pill(STANDS[state]), device === own && pill("This computer"), [`Code ${codeOf(device)}`, state === "suspended" && "Let it back in with your passkey, in the CYFR app there", state === "key_gone" && "Its key or its passkey was taken off your account. It may ask to come back", calls_itself && titled(calls_itself) && `Calls itself ${quoted(calls_itself)} now`, ...(state === "admitted" ? [`Let in ${when(at)}`, device === own ? "Here now" : `Last here ${when(here_at)}`] : [when(at)])].filter(Boolean).join(" · ")), state !== "removed" && page.act("pairing.remove", { device }, again)),
    "No device of yours is paired.",
    ({ device, name }) => [device, name],
  );
  const waiting = page.list(async () => ({ items: (await kernel.call("pairing.waiting", {})).waiting.devices }), ({ device, at }, _, called) => row(called, `Code ${codeOf(device)} · asked ${when(at)}`), "No devices are waiting to be paired.", ({ device, name }) => [device, name]);
  page.add(
    part("Paired devices", list.element),
    part("Pairing requests", el("p", { class: "quiet" }, `To let one in, confirm with your passkey in the CYFR app there, which shows the same code. To refuse one, open ${security(ground)}.`), waiting.element),
    part("Active sessions", el("p", { class: "quiet" }, `To sign a browser out, open ${security(ground)}. Its passkey can still sign in again. Removing the passkey at cyfr.run, under Your devices, stops that, usually within five minutes, and signs out every browser and device it let in. Left alone, a browser stays signed in for 14 days.`), sessions),
  );
}
