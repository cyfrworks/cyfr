// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The settings, a section on each page: how a person's Prism looks, their
// credentials and who they share with, the chats, devices and servers that reach them, their
// crew, and for an administrator the people and the limits of this CYFR.
// A secret is typed in the kernel's own form: this page asks for the form,
// learns how it ended, and reads of a credential only what it is called
// and where it may go.

import type { Kept } from "./appearance.ts";
import { type View, button, el } from "./dom.ts";
import type { Audience } from "./gen/share.ts";
import { type Ground, type Listing, Page, bytes, facts, part, pill, row, several, when } from "./parts.ts";
import type { Section } from "./places.ts";
import { servers } from "./servers.ts";
import { LENSES, THEMES, type Theme } from "./themes.ts";

const AREAS: Record<Section, [title: string, subtitle: string]> = {
  appearance: ["Appearance", "Only you see these choices. Everyone else keeps their own."],
  credentials: ["Credentials", "Manage the credentials your CYFR can send and where it can send them."],
  shares: ["Shares", "See what you share, who can use it, and what others share with you."],
  chats: ["Chats", "Paired chats talk to your Aqua as you."],
  devices: ["Devices", "Review paired devices, requests to join, and active sessions."],
  aqua: ["Your Aqua", "Manage your crew and what your Aqua keeps in memory and notes."],
  servers: ["Tool servers", "Connect the tools available to your Aqua and reagents."],
  registries: ["Registries", "Choose where your CYFR looks for entries and their namespaces."],
  usage: ["Usage", "Memory use over the last 30 days, measured in GB hours."],
  people: ["People", "Manage access to this CYFR and review outstanding invitations."],
  home: ["This CYFR", "Review your standing, shared limits, and decisions made on your behalf."],
};
const GROUPS: readonly [title: string, areas: readonly Section[]][] = [
  ["Personal", ["appearance"]],
  ["Access", ["credentials", "shares", "chats", "devices"]],
  ["Tools", ["aqua", "servers", "registries"]],
  ["Home", ["usage", "people", "home"]],
];

export function settings(ground: Ground, section: Section): View {
  const [title, subtitle] = AREAS[section];
  const page = new Page(ground, title, subtitle);
  const sections = el(
    "nav",
    { class: "sections", id: "settings-sections", "aria-label": "Settings sections" },
    ...GROUPS.map(([label, areas]) =>
      el(
        "div",
        { class: "section-group" },
        el("p", { class: "settings-group-name" }, label),
        ...areas
          .filter((name) => name !== "people" || ground.people.me?.administrator)
          .map((name) => button(AREAS[name][0], () => ground.go({ page: "settings", section: name }), { "aria-current": name === section ? "page" : undefined })),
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
    toggle.focus();
  });
  const end = SHOWS[section](ground, page);
  return { element: el("div", { class: "settings" }, navigation, page.element), ...(end ? { end } : {}) };
}

/** Where something remembered was learned. */
const REMEMBERED = { person: "you said it", aqua: "your Aqua kept it", turn: "from what your Aqua did", run: "from a run" };
/** What each chat app is called. */
const CHATS = { telegram: "Telegram", slack: "Slack", discord: "Discord", whatsapp: "WhatsApp", external: "Another chat app" };
const DAY_MS = 86_400_000;
const empty = (sentence: string) => el("p", { class: "empty" }, sentence);
const usesToday = (count: number) => `${count.toLocaleString()} ${count === 1 ? "use" : "uses"} today`;

/** Has the kernel ask for something in a form of its own, and reads the page again once it is done. */
const asks = ({ kernel }: Ground, page: Page, label: string, act: "secret_form" | "pair_form" | "share_form", then: Listing) =>
  button(
    label,
    async () => {
      const filled = await page.does(() => kernel.form(act));
      if (filled?.state === "signing") page.say("Your CYFR asks you to sign for this. It is done once you do.");
      if (filled?.state === "done") await then.again();
    },
    { class: "primary" },
  );

/** What is said of how the appearance is kept. While it is only being read or written, nothing is. */
const KEPT: Record<Kept, string> = {
  unread: "",
  current: "",
  saving: "",
  saved: "Saved to your CYFR",
  away: "Your CYFR is out of reach. Your choice shows here and is saved once it is back.",
  unread_error: "Your saved appearance could not be read. What you choose still shows here.",
  unsaved_error: "Your choice shows here, and could not be saved to your CYFR.",
};

/** A small Prism in a theme: the strip, a message and its answer, a note and a card on the board, and the theme's accent. */
const sample = (theme: Theme): HTMLElement =>
  el(
    "span",
    { class: "look-sample", "data-theme": theme.id, "aria-hidden": "true" },
    el("span", { class: "look-strip" }, el("span", { class: "look-here" }), el("span"), el("span")),
    el("span", { class: "look-talk" }, el("span", { class: "look-heading" }, "Today"), el("span", { class: "look-mine" }, "Plan the trip"), el("span", { class: "look-theirs" }, "Three stops, two nights."), el("span", { class: "look-send" }, "Send")),
    el("span", { class: "look-board" }, el("span", { class: "look-note" }, "Pack light"), el("span", { class: "look-card" }, "Route"), el("span", { class: "look-accent" })),
  );

/** What each section shows, and what ends with it. */
const SHOWS: Record<Section, (ground: Ground, page: Page) => void | (() => void)> = {
  appearance({ appearance }, page) {
    const kept = el("p", { class: "look-kept quiet", role: "status" });
    const themes = THEMES.map((theme) => {
      const card = button("", () => appearance.setTheme(theme.id), { class: "look" });
      card.append(sample(theme), el("span", { class: "look-name" }, theme.name), el("span", { class: "look-tagline" }, theme.tagline));
      return { id: theme.id, card };
    });
    const lenses = LENSES.map((lens) => {
      const card = button("", () => appearance.setLens(lens.id), { class: "look look-view" });
      card.append(el("span", { class: `look-scene look-${lens.id}`, "aria-hidden": "true" }), el("span", { class: "look-name" }, `${lens.name} (${lens.kind})`), el("span", { class: "look-tagline" }, lens.tagline));
      return { id: lens.id, card };
    });
    const shows = () => {
      const { theme, lens } = appearance.get();
      for (const { id, card } of themes) card.setAttribute("aria-pressed", String(id === theme));
      for (const { id, card } of lenses) card.setAttribute("aria-pressed", String(id === lens));
      kept.textContent = KEPT[appearance.kept];
      kept.setAttribute("data-kept", appearance.kept);
    };
    shows();
    page.add(
      kept,
      part("Theme", el("div", { class: "looks", role: "group", "aria-label": "Theme" }, ...themes.map(({ card }) => card))),
      part("Thread view", el("p", { class: "quiet" }, "The same thread, shown as a board or as a place you walk through."), el("div", { class: "looks", role: "group", "aria-label": "Thread view" }, ...lenses.map(({ card }) => card))),
    );
    // Another device of theirs may have changed it since.
    const end = appearance.subscribe(shows);
    appearance.again();
    return end;
  },

  credentials(ground, page) {
    const { kernel } = ground;
    const details = el("div", { class: "setting-detail" });
    const list = page.list(
      async (after) => {
        const answer = await kernel.call("vault.list", after ? { after } : {});
        if (!("entries" in answer)) return { items: [] };
        const { entries, more } = answer.entries;
        return { items: entries, next: more ? entries.at(-1)?.entry : undefined };
      },
      ({ entry, name, kind, hosts, state, default: first, disclosable, provider }, again) =>
        row(
          name,
          [kind.replace("_", " "), provider, state !== "live" && state, `sent to ${hosts.join(", ") || "nowhere"}`, first && "used first", disclosable && "code may see it"].filter(Boolean).join(" · "),
          button("Change", () => change(entry, again)),
          state !== "revoked" && page.act("vault.revoke", { entry }, again),
        ),
      "You stored none.",
    );
    const change = async (entry: string, again: () => unknown) => {
      const answer = await page.does(() => kernel.call("vault.list", { entry }));
      if (!answer || !("entry" in answer)) return;
      const { name, destination, default: first } = answer.entry.entry;
      const form = page.form(
        "vault.update",
        [{ name: "name", value: name }, { name: "default", kind: "check", value: first }, { name: "hosts", label: "Hosts it may be sent to, of those it may now", value: destination.hosts.join(", ") }, { name: "paths", label: "Paths, of those it may now", optional: true, value: destination.paths.join(", ") }],
        (filled) => {
          const narrowed = { ...destination, hosts: several(filled.hosts), paths: several(filled.paths ?? "") };
          const isSame = JSON.stringify(narrowed) === JSON.stringify(destination);
          return { entry, ...(filled.name === name ? {} : { name: filled.name }), ...(filled.default === first ? {} : { default: filled.default }), ...(isSame ? {} : { destination: narrowed }) };
        },
        () => (details.replaceChildren(), again()),
        `Change ${name}`,
      );
      form.setAttribute("open", "");
      details.replaceChildren(form);
    };
    page.actions(asks(ground, page, "Add a credential", "secret_form", list)).add(
      part("Stored credentials", el("p", { class: "quiet" }, "You enter secrets in your CYFR’s secure form. Their values cannot be read back."), list.element, details),
    );
  },

  shares(ground, page) {
    const { kernel, people } = ground;
    const whom = (audience: Audience) => ("person" in audience ? people.name(audience.person) : "thread" in audience ? `whoever sits in ${audience.thread}` : "everyone here");
    const uses = el("div", { class: "setting-detail" });
    const look = async (share: string) => {
      const answer = await page.does(() => kernel.call("share.list", { share }));
      if (!answer || !("uses" in answer)) return;
      const rows = answer.uses.uses.map(({ person, count }) => row(people.name(person), usesToday(count)));
      uses.replaceChildren(part("Used today by", rows.length > 0 ? el("div", { class: "rows" }, ...rows) : empty("No one has used this share today.")));
    };
    const offered = el("div", { class: "rows" });
    const noOffers = empty("Nothing has been shared with you yet.");
    const list = page.list(
      async (after) => {
        const answer = await kernel.call("share.list", after ? { after } : {});
        if (!("shares" in answer)) return { items: [] };
        const { yours, offered: others, more } = answer.shares;
        if (after === undefined) offered.replaceChildren(noOffers);
        if (others.length > 0) noOffers.remove();
        offered.append(...others.map(({ subject, owner }) => row(subject, `of ${people.name(owner)}`)));
        const last = [yours.at(-1)?.share, others.at(-1)?.share].filter((share) => share !== undefined).sort().at(-1);
        return { items: yours, next: more ? last : undefined };
      },
      ({ share, subject, audience, state, used_today }, again) =>
        row(
          subject,
          el("span", { class: "setting-meta" }, pill(state === "live" ? "Live" : "Revoked"), `${whom(audience)} · ${usesToday(used_today)}`),
          button("Who used it", () => look(share)),
          state === "live" && page.act("share.revoke", { share }, again),
        ),
      "You haven’t shared anything yet.",
    );
    page.actions(asks(ground, page, "Share something", "share_form", list)).add(part("Your shares", list.element), uses, part("Shared with you", offered));
  },

  chats(ground, page) {
    const { kernel } = ground;
    const list = page.list(
      async (after) => {
        const { channels } = await kernel.call("channel.list", after ? { after } : {});
        return { items: channels.channels, next: channels.more ? channels.channels.at(-1)?.channel : undefined };
      },
      ({ channel, platform, label, chat, state, reason, allow_once, made_at }, again) => {
        const details = [chat, reason, allow_once && "may allow something once", when(made_at)].filter(Boolean).join(" · ");
        const status = pill(state, state === "suspended" ? "warn" : undefined);
        return row(label ?? CHATS[platform], el("span", { class: "setting-meta" }, status, details), state !== "revoked" && page.act("channel.revoke", { channel }, again));
      },
      "No chat reaches your Aqua.",
    );
    page.actions(asks(ground, page, "Pair a chat", "pair_form", list)).add(part("Paired chats", list.element));
  },

  devices(ground, page) {
    const { kernel } = ground;
    const sessions = el("div", { class: "rows" });
    const list = page.list(
      async () => {
        const { listed } = await kernel.call("session.list", {});
        const rows = listed.sessions.map(({ address, here, opened_at, expires_at }) =>
          row(address, el("span", { class: "setting-meta" }, here && pill("This session"), `Opened ${when(opened_at)} · Expires ${when(expires_at)}`)),
        );
        sessions.replaceChildren(...(rows.length > 0 ? rows : [empty("No active sessions.")]));
        return { items: listed.devices };
      },
      ({ device, name, state, at }, again) => row(name, el("span", { class: "setting-meta" }, pill(state === "admitted" ? "Paired" : "Removed"), when(at)), state === "admitted" && page.act("pairing.remove", { device }, again)),
      "No device of yours is paired.",
    );
    const waiting = page.list(async () => ({ items: (await kernel.call("pairing.waiting", {})).waiting.devices }), ({ name, at }) => row(name, `asked ${when(at)}`), "No devices are waiting to be paired.");
    page.add(
      part("Paired devices", list.element),
      part("Pairing requests", el("p", { class: "quiet" }, "Open Security in the CYFR bar to answer a pairing request."), waiting.element),
      part("Active sessions", sessions),
    );
  },

  aqua(ground, page) {
    const { kernel } = ground;
    const changing = el("div", { class: "setting-detail" });
    const crew = page.list(
      async (after) => {
        const { crew } = await kernel.call("crew.list", after ? { after } : {});
        return { items: crew.members, next: crew.next };
      },
      (member, again) => {
        const { name, brain, retired, revision, text, tools } = member;
        const thinks = "model" in brain ? `${brain.model.model}, by ${brain.model.reagent}` : `the program ${brain.program.name}`;
        /** What was typed of tools, unless it is what they are: a member who has the ones everyone begins with keeps those as they come to be. */
        const changed = (typed: string[]) => (typed.join() === tools.join() ? {} : { tools: typed });
        const change = () => {
          const form = page.form(
            "crew.set",
            [{ name: "text", kind: "long", value: text }, { name: "tools", optional: true, value: tools.join(", ") }, { name: "retired", kind: "check", value: retired }],
            (filled) => ({ name, seen: revision, text: filled.text, ...changed(several(filled.tools ?? "")), retired: filled.retired }),
            (answer) => (page.say("changed" in answer ? "It was changed elsewhere since. Look again." : ""), changing.replaceChildren(), again()),
            `Change ${name}`,
          );
          form.setAttribute("open", "");
          changing.replaceChildren(form);
        };
        return row(name, el("span", { class: "setting-meta" }, retired && pill("Retired"), thinks), button("Change", change));
      },
      "There is no crew.",
    );
    const add = page.form("crew.set", [{ name: "name" }, { name: "text", kind: "long" }, { name: "tools", optional: true }, { name: "reagent", label: "Thinks with a model, by", optional: true, like: "r:local.openai:2.0.3" }, { name: "model", label: "Which model", optional: true }, { name: "program", label: "Or with a program of yours", optional: true }], ({ name, text, tools, reagent, model, program }) => ({ name, text, ...(tools ? { tools: several(tools) } : {}), ...(program ? { brain: { program: { name: program } } } : reagent && model ? { brain: { model: { reagent, model } } } : {}) }), () => crew.again(), "Add one to your crew");
    const notes = page.list(
      async (before) => {
        const { notes } = await kernel.call("note.list", before ? { before } : {});
        return { items: notes.notes, next: notes.next };
      },
      ({ note, body, by, at }, again) => row(body, `${by === "aqua" ? "your Aqua" : "you"}, ${when(at)}`, page.act("note.remove", { note }, again)),
      "No notes have been kept.",
    );
    const about = el("input", { type: "search", placeholder: "Find by what it is about", "aria-label": "Find what is remembered" });
    const memory = page.list(
      async (before) => {
        const asked = about.value.trim();
        if (asked !== "") return { items: (await kernel.call("memory.recall", { about: asked })).recalled.memories };
        const { memories, next } = (await kernel.call("memory.list", before ? { before: Number(before) } : {})).remembered;
        return { items: memories, next: next === undefined ? undefined : String(next) };
      },
      ({ memory: named, text, kind, at, thread }, again) =>
        row(text, [REMEMBERED[kind], when(at), thread && "of a shared thread"].filter(Boolean).join(", "), page.act("memory.forget", { memory: named, ...(thread ? { thread } : {}) }, again)),
      "Your Aqua hasn’t kept any memories here.",
    );
    about.addEventListener("change", () => void memory.again());
    page.add(part("Crew", crew.element, changing, add), part("Memory", el("div", { class: "acts" }, about), memory.element), part("Notes", notes.element, page.form("note.add", [{ name: "body", kind: "long" }], ({ body }) => ({ body }), () => notes.again())));
  },

  servers: (ground, page) => servers(ground, page),

  registries(ground, page) {
    const { kernel, people } = ground;
    const loading = el("p", { class: "loading", role: "status" }, "Reading registries…");
    const shown = el("div", { class: "setting-panels" }, loading);
    const typed = (lines: string) => lines.split("\n").map((line) => line.trim().split(/\s+/)).filter(([first]) => first);
    const read = async () => {
      const answer = await page.does(() => kernel.call("registry.set", {}), "Your registries could not be read.");
      loading.remove();
      if (!answer) return;
      const { registries, namespaces, defaults } = answer.registries;
      const change = page.form(
        "registry.set",
        [
          { name: "registries", kind: "long", optional: true, label: "Registries, one to a line, each with its credential where it takes one", value: registries.map(({ address, credential }) => [address, credential].filter(Boolean).join(" ")).join("\n") },
          { name: "namespaces", kind: "long", optional: true, label: "Namespaces, one to a line, each with its registry", value: namespaces.map(({ namespace, registry }) => `${namespace} ${registry}`).join("\n") },
        ],
        ({ registries: lines = "", namespaces: named = "" }) => ({
          registries: typed(lines).map(([address = "", credential]) => ({ address, ...(credential ? { credential } : {}) })),
          // Whose key signs for a namespace is kept as it was: a key is not typed in a line.
          namespaces: typed(named).map(([namespace = "", registry = ""]) => ({ namespace, registry, ...signerOf(namespaces, namespace, registry) })),
        }),
        read,
        "Change your registries",
      );
      const personal = registries.map(({ address, credential }) => row(address, credential ? pill("Uses a credential") : ""));
      const mapped = namespaces.map(({ namespace, registry, signer }) =>
        row(namespace, el("span", { class: "setting-meta" }, signer !== undefined && pill("Signed"), registry)),
      );
      const defaultRows = defaults.registries.map((address) => row(address, ""));
      const defaultsForm = people.me?.administrator ? page.form(
        "registry.defaults",
        [{ name: "registries", kind: "long", value: defaults.registries.join("\n") }],
        ({ registries }) => ({ registries: several(registries) }),
        read,
      ) : undefined;
      shown.replaceChildren(
        part("Your registries",
          personal.length > 0 ? el("div", { class: "rows" }, ...personal) : empty("You use the default registries."),
          el("h3", {}, "Namespace mappings"),
          mapped.length > 0 ? el("div", { class: "rows" }, ...mapped) : empty("No personal namespace mappings."),
          change,
        ),
        part("Default registries",
          defaultRows.length > 0 ? el("div", { class: "rows" }, ...defaultRows) : empty("This CYFR has no default registries."),
          defaultsForm,
        ),
      );
    };
    page.add(shown);
    void read();
  },

  usage(ground, page) {
    const { kernel, people } = ground;
    const day = (at: number) => new Date(at * DAY_MS).toLocaleDateString(undefined, { timeZone: "UTC", dateStyle: "medium" });
    const format = new Intl.NumberFormat(undefined, { minimumFractionDigits: 1, maximumFractionDigits: 1 });
    /** Megabytes held, times the seconds they were. */
    const held = (amount: number) => `${format.format(amount / 1000 / 3600)} GB hours`;
    const loading = el("p", { class: "loading", role: "status" }, "Reading usage…");
    const shown = el("div", { class: "setting-panels" }, loading);
    const read = async () => {
      const answer = await page.does(() => kernel.call("usage.read", { days: 30 }), "Usage could not be read.");
      loading.remove();
      if (!answer) return;
      const { yours, others, people: theirs = [] } = answer.usage;
      const table = (heads: string[], rows: string[][]) => {
        if (rows.length === 0) return empty("No memory use in this period.");
        const columns = heads.length - 1;
        return el(
          "div",
          { class: "wide" },
          el(
            "table",
            { class: "usage-table" },
            el("thead", {}, el("tr", {}, ...heads.map((head, column) => el("th", { scope: "col", class: column === columns ? "num" : undefined }, head)))),
            el("tbody", {}, ...rows.map((cells) => el("tr", {}, ...cells.map((cell, column) => el("td", { class: column === columns ? "num" : undefined }, cell))))),
          ),
        );
      };
      shown.replaceChildren(
        part("Memory you used, day by day", table(["Day", "Source", "Memory use"], yours.map((used) => [day(used.day), used.program ?? used.kind, held(used.amount)]))),
        part("Everyone else", theirs.length > 0 ? table(["Day", "Person", "Source", "Memory use"], theirs.map((used) => [day(used.day), people.name(used.person), used.kind, held(used.amount)])) : table(["Day", "Memory use"], others.map((used) => [day(used.day), held(used.amount)]))),
      );
    };
    page.add(shown);
    void read();
  },

  people(ground, page) {
    const { kernel } = ground;
    const list = page.list(
      async (after) => {
        const answer = await kernel.call("door.list", { show: "people", ...(after ? { after } : {}) });
        if (!("people" in answer)) return { items: [] };
        return { items: answer.people.people, next: answer.people.more ? answer.people.people.at(-1)?.account : undefined };
      },
      ({ account, administrator, state, bytes: kept }, again) =>
        row(
          account,
          el("span", { class: "setting-meta" }, administrator && pill("Administrator"), state !== "live" && pill(state, "warn"), `${bytes(kept)} kept`),
          administrator ? page.act("door.demote", { account }, again) : page.act("door.promote", { account }, again),
          state === "live" ? page.act("door.deny", { account }, again) : page.act("athanor.erase", { account }, again),
        ),
      "No people here yet.",
    );
    const rules = page.list(
      async (after) => {
        const answer = await kernel.call("door.list", { show: "rules", ...(after ? { after } : {}) });
        if (!("rules" in answer)) return { items: [] };
        return { items: answer.rules.rules, next: answer.rules.more ? answer.rules.rules.at(-1)?.account : undefined };
      },
      ({ account, rule }, again) => row(account, rule === "allow" ? "may come in" : "may not come in", rule === "deny" && page.act("door.allow", { account }, again)),
      "No access rules have been set.",
    );
    const invitations = page.list(
      async (after) => {
        const answer = await kernel.call("door.list", { show: "invitations", ...(after ? { after } : {}) });
        if (!("invitations" in answer)) return { items: [] };
        return { items: answer.invitations.invitations, next: answer.invitations.more ? answer.invitations.invitations.at(-1)?.invitation : undefined };
      },
      ({ invitation, label, expires_at }, again) => row(label, `until ${when(expires_at)}`, page.act("invitation.revoke", { invitation }, again)),
      "No invitations are waiting to be used.",
    );
    page.add(
      part("People here", list.element),
      part("Invitations", el("p", { class: "quiet" }, "Open Security in the CYFR bar to invite someone."), invitations.element),
      part("Access rules", rules.element, page.form("door.allow", [{ name: "account" }], ({ account }) => ({ account }), () => rules.again())),
    );
  },

  home(ground, page) {
    const { kernel, people } = ground;
    const { me } = people;
    if (me) page.add(part("Your standing", facts({ id_here: me.person, administrator: me.administrator ? "Yes" : "No", kept: bytes(me.bytes), state: me.state })));
    const loading = el("p", { class: "loading", role: "status" }, "Reading limits…");
    const caps = el("div", {}, loading);
    const names = { athanor_bytes: "Bytes a person may keep", pairs_per_person: "People one person may talk with alone", seats_per_thread: "People in one shared thread", shared_threads_made: "Shared threads one person may make" };
    const read = async () => {
      const answer = await page.does(() => kernel.call("settings.get", {}), "The limits for this CYFR could not be read.");
      loading.remove();
      if (!answer) return;
      const { caps: held, revision } = answer.settings;
      const said = Object.entries(names).map(([name, label]) => {
        const value = held[name as keyof typeof names];
        return row(label, value === undefined ? "No limit" : value.toLocaleString());
      });
      const change = page.form("settings.update", Object.entries(names).map(([name, label]) => ({ name, label, kind: "number" as const, optional: true, ...(held[name as keyof typeof names] === undefined ? {} : { value: held[name as keyof typeof names] as number }) })), (filled) => ({ caps: filled, revision }), read);
      caps.replaceChildren(el("div", { class: "rows" }, ...said), ...(me?.administrator ? [change] : []));
    };
    void read();
    const decisions = page.list(
      async (before) => {
        const { decisions } = (await kernel.call("decision.list", { limit: 50, ...(before ? { before: Number(before) } : {}) })).decisions;
        return { items: decisions, next: decisions.length === 50 ? String(decisions.at(-1)?.decision) : undefined };
      },
      ({ operation, actor, admitted, class: why, at }) => row(operation, el("span", { class: "setting-meta" }, pill(admitted ? "Admitted" : "Refused", admitted ? undefined : "bad"), [actor, !admitted && why, when(at)].filter(Boolean).join(" · "))),
      "No decisions have been recorded.",
    );
    page.add(part("Limits", caps), part("Decisions", decisions.element));
  },
};

/** The key a namespace was held to, where it still comes from the same registry. */
function signerOf(held: { namespace: string; registry: string; signer?: string }[], namespace: string, registry: string): { signer?: string } {
  const signer = held.find((one) => one.namespace === namespace && one.registry === registry)?.signer;
  return signer ? { signer } : {};
}
