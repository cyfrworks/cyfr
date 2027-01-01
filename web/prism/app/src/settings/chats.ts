// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The chats that reach a person's Aqua as them.

import { el } from "../dom.ts";
import { type Ground, type Listing, type Page, asks, part, pill, row, when } from "../parts.ts";
import { nothingYet } from "../nothing.ts";

/** What each chat app is called. */
const CHATS = { telegram: "Telegram", slack: "Slack", discord: "Discord", whatsapp: "WhatsApp", external: "Another chat app" };

export function chats(ground: Ground, page: Page): void {
  const { kernel } = ground;
  const list: Listing = page.list(
    async (after) => {
      const { channels } = await kernel.call("channel.list", after ? { after } : {});
      return { items: channels.channels, next: channels.more ? channels.channels.at(-1)?.channel : undefined };
    },
    ({ channel, chat, state, reason, allow_once, made_at }, again, called) => {
      const silent = reason === "token_unfit";
      const why = silent ? "silent: its token cannot be used. Replace it under Credentials, or pair the chat again with another" : reason;
      const details = [chat, why, allow_once && "may allow something once", when(made_at)].filter(Boolean).join(" · ");
      const status = pill(state, state === "suspended" || silent ? "warn" : undefined);
      return row(called, el("span", { class: "setting-meta" }, status, details), state !== "revoked" && page.act("channel.revoke", { channel }, again));
    },
    () => nothingYet("No chats yet", "Write to your Aqua from Telegram, Slack, Discord or WhatsApp, and it answers you there.", asks(ground, page, "Pair a chat", "pair_form", list)),
    ({ channel, label, platform }) => [channel, label ?? CHATS[platform]],
  );
  page.actions(asks(ground, page, "Pair a chat", "pair_form", list)).add(part("Paired chats", list.element));
}
