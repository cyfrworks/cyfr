// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The settings: the way from one area to another, and the area that is
// shown. Each area is a file of its own.

import { aquaFace } from "../../shared/src/aqua.ts";
import { type View, button, el, focuses } from "./dom.ts";
import { type SymbolName, symbol } from "./icons.ts";
import { type Ground, Page, security } from "./parts.ts";
import type { Section } from "./places.ts";
import { servers } from "./servers.ts";
import { appearance } from "./settings/appearance.ts";
import { aqua } from "./settings/aqua.ts";
import { chats } from "./settings/chats.ts";
import { credentials } from "./settings/credentials.ts";
import { devices } from "./settings/devices.ts";
import { home } from "./settings/home.ts";
import { people } from "./settings/people.ts";
import { registries } from "./settings/registries.ts";
import { shares } from "./settings/shares.ts";
import { usage } from "./settings/usage.ts";
import { Viewer } from "./settings/viewer.ts";

/** Each section by its title, what it is for, and what to do there first where it does not say that itself. */
const AREAS: Record<Section, [title: string, subtitle: string, helps?: string | ((ground: Ground) => string)]> = {
  appearance: ["Appearance", "Only you see these choices. Everyone else keeps their own."],
  credentials: ["Credentials", "Manage the credentials your CYFR can send and where it can send them.", ({ bar }) => `Press Add a credential to give your CYFR a key, and name the hosts it may be sent to. You sign for it${bar ? " with your passkey" : ""}.`],
  shares: ["Shares", "See what you share, who can use it, and what others share with you.", "Press Share a credential to let a person, a thread or everyone here use one of yours. They use it and never see it, until you stop sharing it."],
  chats: ["Chats", "Paired chats talk to your Aqua as you.", "Press Pair a chat to write to your Aqua from Telegram, Slack, Discord or WhatsApp, through a bot of yours."],
  devices: ["Devices", "Review paired devices, requests to join, and active sessions.", "Nothing has to be done here first. Remove a paired device you no longer have."],
  aqua: ["Your Aqua", "Manage your crew and what your Aqua keeps in memory and notes.", "Press Change beside aqua to choose what it thinks with and what it may use. Add one to your crew for work that needs instructions of its own."],
  servers: ["Tool servers", "Connect the tools available to your Aqua and reagents.", "Fill in Connect this server with an address, or with the name of a program of yours. Then open Its tools and try one."],
  registries: ["Registries", "Choose where your CYFR looks for entries and their namespaces.", "Add a registry, then look through what it has under Entries. As long as you choose none, the default ones are used."],
  usage: ["Usage", "Memory use over the last 30 days, measured in GB hours.", "What runs for you holds memory while it goes on. One gigabyte held for one hour is one GB hour."],
  people: ["People", "Manage access to this CYFR and review outstanding invitations.", (ground) => `Open ${security(ground)} to invite someone, who stands under Invitations until they come. Whoever was removed is let back in beside their name.`],
  home: ["This CYFR", "How you stand here, and what was asked of this CYFR as you.", "Decisions are what this CYFR did, refused or asked you first. Its limits hold for everyone here; an administrator sees and sets them."],
};
/** The picture before each section's name. */
const PICTURES: Record<Exclude<Section, "aqua">, SymbolName> = {
  appearance: "appearance",
  credentials: "key",
  shares: "link",
  chats: "threads",
  devices: "device",
  servers: "plug",
  registries: "list",
  usage: "today",
  home: "homes",
  people: "shared",
};
const GROUPS: readonly [title: string, areas: readonly Section[]][] = [
  ["Personal", ["appearance"]],
  ["Access", ["credentials", "shares", "chats", "devices"]],
  ["Tools", ["aqua", "servers", "registries"]],
  // Whoever sees People sees it last: nothing stands beneath that moves as the home says that they may.
  ["CYFR", ["usage", "home", "people"]],
];

/** What each section shows, and what ends with it. Its person is the `viewer`, as the home says by now: what they may do can change while Prism is open. */
const SHOWS: Record<Section, (ground: Ground, page: Page, viewer: Viewer) => void | (() => void)> = {
  appearance,
  credentials,
  shares,
  chats,
  devices,
  aqua,
  servers,
  registries,
  usage,
  people,
  home,
};

export function settings(ground: Ground, section: Section): View {
  const [title, subtitle, helps] = AREAS[section];
  const page = new Page(ground, title, subtitle, typeof helps === "function" ? helps(ground) : helps);
  const viewer = new Viewer(ground.people);
  // It is no section of this page but the host's own, which its person signs in.
  const secures: HTMLElement = button("Security", () => ground.secures(secures), { class: "secures" });
  secures.replaceChildren(symbol("security"), el("span", {}, "Security"), symbol("right"));
  const sections = el(
    "nav",
    { class: "sections", id: "settings-sections", "aria-label": "Settings sections" },
    secures,
    ...GROUPS.map(([label, areas]) =>
      el(
        "div",
        { class: "section-group" },
        el("p", { class: "settings-group-name" }, label),
        ...areas.map((name) => {
          const goes = button(AREAS[name][0], () => ground.go({ page: "settings", section: name }), { "aria-current": name === section ? "page" : undefined });
          goes.prepend(name === "aqua" ? aquaFace() : symbol(PICTURES[name]));
          if (name !== "people") return goes;
          // It is there for as long as the page beside it goes by an administrator, and not before the home has said so.
          goes.hidden = true;
          viewer.heeds((me) => void (goes.hidden = !me?.administrator));
          return goes;
        }),
      ),
    ),
  );
  const toggle = button("Settings sections", () => expand(navigation.getAttribute("data-expanded") === null), {
    class: "settings-sections-toggle",
    "aria-controls": "settings-sections",
    "aria-expanded": "false",
  });
  const navigation = el("div", { class: "settings-nav" }, el("p", { class: "settings-nav-title" }, "Settings"), toggle, sections);
  function expand(open: boolean): void {
    navigation.toggleAttribute("data-expanded", open);
    toggle.setAttribute("aria-expanded", String(open));
  }
  navigation.addEventListener("keydown", (event) => {
    if (event.key !== "Escape" || navigation.getAttribute("data-expanded") === null) return;
    event.preventDefault();
    expand(false);
    focuses(toggle);
  });
  const end = SHOWS[section](ground, page, viewer);
  return { element: el("div", { class: "settings" }, navigation, page.element), handed: () => page.handed(), anew: () => page.anew(), ...(end ? { end } : {}) };
}
