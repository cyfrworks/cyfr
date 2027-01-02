// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a home says to the Security page where there is one of everything
// that may act for its person, and in every way each may stand.

import { type Json } from "./fakes.ts";
import { fixtureId } from "../../test/fixture-names.ts";

/** When its person signed in here. */
export const OPENED = Date.UTC(2026, 11, 30, 12, 5);

/** What each operation that is only read answers. */
export const HELD: Record<string, Json> = {
  "pairing.waiting": { waiting: { devices: [{ at: 1, device: "k1", name: "<b>Phone" }] } },
  "session.list": { listed: { more: false, sessions: [{ session: "ses_01a09fee-045b-770b-b745-a62792bb8801", address: "https://home.example", here: true, opened_at: OPENED, expires_at: OPENED + 1 }, { session: "ses_01a09fee-045b-770b-b745-a62792bb8802", address: "http://127.0.0.1:4000", here: false, opened_at: OPENED - 86_400_000, expires_at: OPENED + 1 }], devices: [{ at: 1, here_at: 1, device: "k2", name: "Old laptop", state: "removed" }, { at: OPENED - 86_400_000, here_at: OPENED, device: "k3", name: "Laptop", state: "admitted" }, { at: 1, here_at: 1, device: "k4", name: "Tablet", calls_itself: "Kitchen", state: "suspended" }, { at: 1, here_at: 1, device: "k5", name: "Lost laptop", state: "key_gone" }] } },
  "vault.list": { entries: { entries: [{ entry: fixtureId("ent", 1), name: "OpenAI", state: "suspended" }, { entry: fixtureId("ent", 2), name: "Live key", state: "live" }], more: false } },
  "channel.list": {
    channels: {
      channels: [
        { channel: fixtureId("std", 1), platform: "telegram", state: "suspended", reason: "restore", allow_once: false, chat: "4729" },
        { channel: fixtureId("std", 2), platform: "external", label: "Matrix", state: "suspended", reason: "restore", allow_once: true },
        { channel: fixtureId("std", 3), platform: "slack", state: "suspended", reason: "paused", allow_once: true, chat: "C024" },
        { channel: fixtureId("std", 4), platform: "discord", state: "active", allow_once: false, chat: "<i>general" },
        { channel: fixtureId("std", 5), platform: "whatsapp", state: "suspended", reason: "unpaired", allow_once: false },
        { channel: fixtureId("std", 6), platform: "external", state: "suspended", reason: "person_denied", allow_once: false },
        { channel: fixtureId("std", 7), platform: "telegram", label: "Old bot", state: "suspended", reason: "athanor_archived", allow_once: false, chat: "88" },
        { channel: fixtureId("std", 9), platform: "discord", label: "Never paired", state: "suspended", reason: "restore", allow_once: false },
        { channel: fixtureId("std", 8), platform: "telegram", label: "Ended", state: "revoked", allow_once: true },
      ],
      more: false,
    },
  },
  "schedule.list": { schedules: { schedules: [{ schedule: fixtureId("std", 11), title: "Morning", state: "paused" }, { schedule: fixtureId("std", 12), title: "Evening", state: "active" }, { schedule: fixtureId("std", 13), title: "Once", state: "over" }, { schedule: fixtureId("std", 18), title: "Long ago", state: "paused", when: { at: 1 } }, { schedule: fixtureId("std", 19), title: "Next century", state: "paused", when: { at: 4_102_444_800_000 } }] } },
  "feed.list": { feeds: { feeds: [{ feed: fixtureId("std", 14), name: "weather", label: "Weather", state: "paused" }, { feed: fixtureId("std", 15), name: "news", label: "News", state: "active" }] } },
  "webhook.list": { webhooks: { webhooks: [{ webhook: fixtureId("std", 16), title: "Pushes", state: "paused" }, { webhook: fixtureId("std", 17), title: "Orders", state: "active" }] } },
  "athanor.get": { athanor: { administrator: true } },
  "settings.ways": { ways: { app: true } },
};
/** Standing answers, a page at a time. */
export const ANSWERS = [
  { answer: "a1", line: "ask", caller: "r:local.http", about: "drop_table", may_be_for_any: true },
  { answer: "a2", line: "http", caller: "r:local.http", about: "Reach wttr.in over https, for GET requests", may_be_for_any: false },
  { answer: "a3", line: "credential", caller: "Your Aqua and everyone in your crew", about: "OpenAI", may_be_for_any: false },
];

