// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The settings: the way from one area to another, and the area that is
// shown. Each area is a file of its own.

import { aquaFace } from "../../shared/src/aqua.ts";
import { type View, button, el, focuses } from "./dom.ts";
import { type SymbolName, symbol } from "./icons.ts";
import { type Ground, Page, security } from "./parts.ts";
import type { Section } from "../../shared/src/port.ts";
import { programs } from "./programs.ts";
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
  appearance: ["Appearance", "Only you see these choices."],
  credentials: ["Credentials", "The keys and sign-ins this CYFR keeps for you.", "Press Add a credential to give this CYFR a key and say where it may be sent."],
  shares: ["Shares", "What you share, and what is shared with you.", "Press Share a credential to let someone use one of yours. They never see it."],
  chats: ["Chats", "Chat apps that reach your Aqua as you.", "Press Connect a chat. You need a bot of your own there."],
  devices: ["Devices", "Where you use this CYFR: in the CYFR app and in browsers.", "Remove a device you no longer have."],
  aqua: ["Your Aqua", "Your Aqua, its crew, and what it remembers.", "One of your crew is your Aqua. Press Make Aqua beside someone else to give them the role, or Change beside Your Aqua for its instructions and tools."],
  programs: ["Programs", "Programs your Aqua uses, tool servers, and terminals.", "Press Set up beside a program to install it and connect your account (or use OpenCode’s free models without signing in)."],
  servers: ["Tool servers", "The tools your Aqua and your entries can use.", "Fill in Connect this server with an address, or with the name of a program of yours. Then open Its tools and try one."],
  registries: ["Registries", "Where this CYFR looks for entries.", "If you add none, this CYFR uses the default ones."],
  usage: ["Usage", "Memory used in the last 30 days, in GB hours.", "One GB hour is one gigabyte of memory held for one hour."],
  people: ["People", "Who may use this CYFR.", (ground) => `Open ${security(ground)} to invite someone. They are listed under Invitations until they come.`],
  home: ["This CYFR", "Your account here, and what this CYFR did as you.", "Activity is what this CYFR did, refused or asked you first."],
};
/** The picture before each section's name. */
const PICTURES: Record<Exclude<Section, "aqua">, SymbolName> = {
  appearance: "appearance",
  credentials: "key",
  shares: "link",
  chats: "threads",
  devices: "device",
  programs: "terminal",
  servers: "plug",
  registries: "list",
  usage: "today",
  home: "homes",
  people: "shared",
};
const GROUPS: readonly [title: string, areas: readonly Section[]][] = [
  ["Personal", ["appearance"]],
  ["Access", ["credentials", "shares", "chats", "devices"]],
  ["Tools", ["aqua", "programs", "servers", "registries"]],
  // Whoever sees People sees it last: nothing stands beneath that moves as the home says that they may.
  ["CYFR", ["usage", "home", "people"]],
];

/** What each section shows, and what ends with it. Its person is the `viewer`, as the home says by now: what they may do can change while Prism is open. */
const SHOWS: Record<Section, (ground: Ground, page: Page, viewer: Viewer, to?: "keys" | "crew") => void | (() => void)> = {
  appearance,
  credentials,
  shares,
  chats,
  devices,
  aqua,
  programs,
  servers,
  registries,
  usage,
  people,
  home,
};

/** On the page of the Aqua, `to` brings the way to add a key into view, or what is left of setting it up: adding the first of the crew. */
export function settings(ground: Ground, section: Section, to?: "keys" | "crew"): View {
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
  const end = SHOWS[section](ground, page, viewer, to);
  return { element: el("div", { class: "settings" }, navigation, page.element), handed: () => page.handed(), added: (program) => page.added?.(program), anew: () => page.anew(), ...(end ? { end } : {}) };
}
