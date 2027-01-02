// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The chats that reach a person's Aqua as them.

import { el } from "../dom.ts";
import type { Channel } from "../gen/channel.ts";
import { ANOTHER_CHAT } from "../../../shared/src/called.ts";
import { channelPlatform } from "../../../shared/src/gen/words.ts";
import { type Ground, type Listing, type Page, asks, part, pill, row, when } from "../parts.ts";
import { nothingYet } from "../nothing.ts";

/** What each chat app is called. */
const CHATS = { ...channelPlatform, external: ANOTHER_CHAT } as const satisfies Record<Channel["platform"], string>;
/** How a chat stands, in words. */
const STATES = { active: "Active", suspended: "Suspended", revoked: "Disconnected" } as const satisfies Record<Channel["state"], string>;
/** Why a chat does not reach its Aqua, in words. */
const SUSPENDED = {
  unpaired: "Waiting for its code",
  paused: "Paused",
  restore: "Suspended by a restore",
  person_denied: "Suspended while you were blocked",
  athanor_archived: "Suspended while your account was archived",
  token_unfit: "Token can’t be used",
} as const satisfies Record<NonNullable<Channel["reason"]>, string>;

export function chats(ground: Ground, page: Page): void {
  const { kernel } = ground;
  const list: Listing = page.list(
    async (after) => {
      const { channels } = await kernel.call("channel.list", after ? { after } : {});
      return { items: channels.channels, next: channels.more ? channels.channels.at(-1)?.channel : undefined };
    },
    ({ channel, chat, state, reason, allow_once, made_at }, again, called) => {
      const details = [chat, reason === "token_unfit" && "Replace its token under Credentials, or connect the chat again", allow_once && "can allow a card once", when(made_at)].filter(Boolean).join(" · ");
      const status = pill(reason && (state === "suspended" || reason === "token_unfit") ? SUSPENDED[reason] : STATES[state], state === "suspended" || reason === "token_unfit" ? "warn" : undefined);
      return row(called, el("div", { class: "setting-meta" }, status, details), state !== "revoked" && page.act("channel.revoke", { channel }, again));
    },
    () => nothingYet("No chats yet", "Write to your Aqua from Telegram, Slack, Discord or WhatsApp, and it answers you there.", asks(ground, page, "Connect a chat", "pair_form", list)),
    ({ channel, label, platform }) => [channel, label ?? CHATS[platform]],
  );
  page.actions(asks(ground, page, "Connect a chat", "pair_form", list)).add(part("Your chats", list.element));
}
