// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A person's paired devices, those that ask to be, and their sessions.

import { el } from "../dom.ts";
import type { Device } from "../gen/session.ts";
import { isByLink } from "../../../shared/src/address.ts";
import { codeOf } from "../../../shared/src/code.ts";
import { quoted, titled } from "../../../shared/src/names.ts";
import { type Ground, type Page, empty, part, pill, row, security, when } from "../parts.ts";

/** How a device stands, as its row says it. */
const STANDS = { admitted: "Let in", suspended: "Suspended", key_gone: "Signed out", removed: "Removed" } as const satisfies Record<Device["state"], string>;

export function devices(ground: Ground, page: Page): void {
  const { kernel } = ground;
  const sessions = el("div", { class: "rows" });
  /** The device that opened the session this page is in, where one did. */
  let own: string | undefined;
  const list = page.list(
    async (after) => {
      const { listed } = await kernel.call("session.list", after ? { after } : {});
      // That of a device is renewed for as long as the app is open there: when this one would be over says nothing to anybody.
      const rows = listed.sessions.map(({ address, here, opened_at, expires_at, device }) =>
        row(isByLink(address) ? "By the private link" : address, el("div", { class: "setting-meta" }, here && pill("Here"), [`Signed in ${when(opened_at)}`, device === undefined && `Expires ${when(expires_at)}`].filter(Boolean).join(" · "))),
      );
      own = listed.sessions.find(({ here }) => here)?.device;
      sessions.replaceChildren(...(rows.length > 0 ? rows : [empty("Nowhere.")]));
      return { items: listed.devices, next: listed.more ? listed.devices.at(-1)?.device : undefined };
    },
    ({ device, calls_itself, state, at, here_at }, again, called) => row(called, el("div", { class: "setting-meta" }, pill(STANDS[state]), device === own && pill("This computer"), [`Code ${codeOf(device)}`, state === "suspended" && "To let it back in, confirm with your passkey in the CYFR app on it", state === "key_gone" && "Its key or its passkey was removed from your account. It can ask to be let back in", calls_itself && titled(calls_itself) && `Calls itself now ${quoted(calls_itself)}`, ...(state === "admitted" ? [`Let in ${when(at)}`, device === own ? "In use now" : `Last used ${when(here_at)}`] : [when(at)])].filter(Boolean).join(" · ")), state !== "removed" && page.act("pairing.remove", { device }, again)),
    `No computer with the CYFR app yet. To add one, open ${security(ground)}.`,
    ({ device, name }) => [device, name],
  );
  const waiting = page.list(async () => ({ items: (await kernel.call("pairing.waiting", {})).waiting.devices }), ({ device, at }, _, called) => row(called, `Code ${codeOf(device)} · asked ${when(at)}`), "No devices are waiting.", ({ device, name }) => [device, name]);
  page.add(
    part("Your devices", list.element),
    part("Waiting to be let in", el("p", { class: "quiet" }, `To let one in, confirm with your passkey in the CYFR app on it, which shows the same code. To refuse one, open ${security(ground)}.`), waiting.element),
    part("Where you are signed in", el("p", { class: "quiet" }, `To sign a browser out, open ${security(ground)}. Its passkey can still sign in again. Removing the passkey at cyfr.run, under Your devices, stops that, usually within five minutes, and signs out every browser and device it let in. Left alone, a browser stays signed in for 14 days.`), sessions),
  );
}
