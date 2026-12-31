// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Where entries are got from: the registries a person uses, and the ones this
// CYFR has for whoever chose none. Each change is made to what was read, and
// sent whole with the revision it was read at.

import { el } from "../dom.ts";
import type { Namespace, RegistryDefaultsArgs, RegistrySetArgs } from "../gen/registry.ts";
import type { Listed } from "../gen/vault.ts";
import { Choices, type Field, type Ground, Missing, type Page, empty, part, picker, pill, row, turns } from "../parts.ts";
import type { Me } from "../people.ts";
import { lendable } from "../../../shared/src/names.ts";
import { UNREAD, fitting, goesTo, hostOf, listed, misfit, whole } from "./credentials.ts";
import type { Viewer } from "./viewer.ts";

/** What stands for no credential, which is a choice of its own. */
const NONE = "none";
const NONE_NEEDED = "None: what is public needs none";
/** How every registry reads its credential in a request (`registry::client::bearer`). */
const READ_AS = "authorization: Bearer {}";
const LET_GO = "No registry of its own, and no key";

export function registries(ground: Ground, page: Page, viewer: Viewer): void {
  page.shows = true;
  const { kernel } = ground;
  /** Whether its person administers this CYFR, as the home says by now, and not where it does not say. */
  const runsIt = (asked: Promise<Me>) => asked.then((me) => me.administrator, () => false);
  const loading = el("p", { class: "loading", role: "status" }, "Reading registries…");
  const shown = el("div", { class: "setting-panels" }, loading);
  const read = () => reads(runsIt(viewer.ask()), "does");
  const reads = async (administers: Promise<boolean>, as: "does" | "reads") => {
    const found = await page[as](() => Promise.all([kernel.call("registry.inspect", {}), listed(ground), administers]), "Your registries could not be read.");
    loading.remove();
    if (!found) return;
    const [{ registries: { revision, registries, namespaces, defaults } }, credentials, runs] = found;

    const yours = registries.map(({ address }) => address);
    const own = (change: Partial<RegistrySetArgs>) => ({ seen: revision, registries, namespaces, ...change });
    const called = new Map(lendable(credentials.filter(({ kind, state }) => kind === "registry" && state === "live").map(({ entry, name }) => [entry, name])));
    const uses = (credential: string) => {
      const name = called.get(credential);
      return name === undefined ? pill("Its credential can no longer be used", "warn") : pill(`Uses ${name}`);
    };
    /**
     * What a registry at `address` is asked with, of what its person keeps for one: chosen by what it is called and
     * where it goes, or none. What was chosen for another address is chosen no more. The one that `stood` stays.
     */
    const taken = (name: string, address: () => string, stood?: string): { field: Field; follows(): void; sent(chosen: string): Promise<string | undefined> } => {
      const fits = ({ kind, placement, hosts }: Listed) => kind === "registry" && placement === READ_AS && goesTo(hosts, hostOf(address()) ?? "");
      const now = () => fitting(credentials, hostOf(address()) === undefined ? ({ kind }) => kind === "registry" : fits, stood);
      const choices = new Choices("");
      void choices.offer(async () => () => [[NONE, NONE_NEEDED], ...now()]);
      const why = el("p", { class: "quiet", role: "status", hidden: "" });
      const trouble = el("p", { class: "row-trouble", role: "alert" });
      /** Why the registry cannot be asked with `chosen`: everything of one is read, and below its own address. */
      const wrong = async (chosen: string, unread?: string) => {
        if (chosen === stood || chosen === NONE) return undefined;
        const held = await whole(ground, chosen);
        return held ? misfit(held, { url: address(), methods: ["GET", "HEAD"], path: "/v2/", as: READ_AS }) : unread;
      };
      const isLast = turns();
      const shows = async () => {
        const isMine = isLast();
        why.textContent = `You keep none ${hostOf(address()) ? `that goes to ${hostOf(address())}` : "for a registry"}. Add one under Settings, Credentials.`;
        why.hidden = now().length > 0;
        trouble.textContent = "";
        const says = await wrong(one.read() ?? NONE, UNREAD);
        if (!isMine()) return;
        if (says !== UNREAD) trouble.textContent = says ?? "";
        else [why.textContent, why.hidden] = [UNREAD, false];
      };
      const one = picker("Credential", choices, { value: stood ?? NONE, chose: () => void shows() });
      const follows = () => {
        choices.anew();
        const chosen = one.read();
        if (choices.state === "whole" && chosen !== stood && !choices.now.some(([of]) => of === chosen)) one.empties();
        void shows();
      };
      void shows();
      return {
        field: { name, label: "Credential", make: () => ({ element: el("div", {}, one.element, why, trouble), read: one.read, wants: () => (one.read() === undefined ? "What was chosen does not go to this address. Choose another credential, or none." : undefined), clear: () => (one.clear(), void shows()) }) },
        follows,
        async sent(chosen) {
          const says = await wrong(chosen);
          if (says !== undefined) throw new Missing(says);
          return chosen === NONE ? undefined : chosen;
        },
      };
    };
    const choose = (address: string, stood?: string) => {
      const its = taken("credential", () => address, stood);
      const sent = async (chosen: string) => {
        const credential = await its.sent(chosen);
        return own({ registries: registries.map((one) => (one.address === address ? { address, ...(credential ? { credential } : {}) } : one)) });
      };
      return page.form("registry.set", [its.field], ({ credential }) => sent(credential), read, "Choose its credential", "A registry takes one credential at a time. A publishing key is for one namespace: to publish under another, choose that namespace’s key here first.");
    };
    const rows = registries.map((registry, at) => {
      const { address, credential } = registry;
      const others = registries.filter((one) => one !== registry);
      const left = [...new Set([...yours.filter((one) => one !== address), ...defaults.registries])];
      const placed = namespaces.filter((one) => one.registry === address);
      return el("div", {},
        row(
          address,
          el("span", { class: "setting-meta" }, credential && uses(credential), at === 0 && registries.length > 1 && pill("First")),
          at > 0 && page.act("registry.set", own({ registries: [registry, ...others] }), read, "Make first"),
          placed.length === 0 && page.act("registry.set", own({ registries: others }), read, "Remove"),
        ),
        choose(address, credential),
        placed.length > 0 && page.form("registry.set", [elsewhere(left, address)], ({ to }) => own({ registries: others, namespaces: moved(namespaces, address, to) }), read, "Remove", comesFrom(placed)),
      );
    });
    let typed = "";
    const its = taken("entry", () => typed);
    const add = page.form(
      "registry.add",
      [{ name: "address", label: "Address", like: "https://registry.example", typed: (text) => ((typed = text.trim()), its.follows()) }, its.field],
      async ({ address, entry: chosen }) => {
        const entry = await its.sent(chosen);
        return { address, ...(entry ? { entry } : {}) };
      },
      read,
    );

    const addresses = [...new Set([...yours, ...defaults.registries])];
    const places = namespaces.map((of) =>
      row(
        of.namespace,
        el("span", { class: "setting-meta" }, of.signer !== undefined && pill("Signed"), !addresses.includes(of.registry) && pill("This registry was removed", "warn"), of.registry),
        page.act("registry.set", own({ namespaces: namespaces.filter((one) => one !== of) }), read, "Remove"),
      ),
    );
    /** What is filled in of where a namespace comes from: one of `addresses`, and the key it is held to. */
    const placing = (addresses: string[]): Field[] => [
      { name: "namespace", label: "Namespace", like: "example" },
      { name: "registry", kind: "choice", label: "Registry", options: addresses.map((address) => [address, address]) },
      { name: "signer", kind: "long", optional: true, label: "Public key that has to have signed it, if any", like: "-----BEGIN PUBLIC KEY-----" },
    ];
    const placedIn = (all: Namespace[], { namespace, registry, signer }: Record<string, any>) => ({ namespaces: put(all, { namespace, registry, ...(signer ? { signer } : {}) }) });
    const place = page.form("registry.set", placing(addresses), (filled) => own(placedIn(namespaces, filled)), read, "Choose where a namespace comes from", "One that is listed already is changed, its key too.");

    const everyones = (change: Partial<RegistryDefaultsArgs>) => ({ seen: defaults.revision, registries: defaults.registries, namespaces: defaults.namespaces, ...change });
    const defaultRows = defaults.registries.map((address, at) => {
      const others = defaults.registries.filter((one) => one !== address);
      const placed = defaults.namespaces.filter((one) => one.registry === address);
      const its = taken("entry", () => address);
      const uses = async (chosen: string) => {
        const entry = await its.sent(chosen);
        if (entry === undefined) throw new Missing("Choose a credential. What is public there is got without one.");
        return { address, entry };
      };
      return el("div", {},
        row(
          address,
          at === 0 && defaults.registries.length > 1 && pill("First"),
          runs && at > 0 && page.act("registry.defaults", everyones({ registries: [address, ...others] }), read, "Make first"),
          runs && placed.length === 0 && page.act("registry.defaults", everyones({ registries: others }), read, "Remove"),
        ),
        // Of one that is its person's too, their own row has the choice.
        !yours.includes(address) && page.form("registry.add", [its.field], ({ entry }) => uses(entry), read, "Choose its credential", `${address} is one of your own registries from then on, asked with this credential. A publishing key is for one namespace.`),
        runs && placed.length > 0 && page.form("registry.defaults", [elsewhere(others)], ({ to }) => everyones({ registries: others, namespaces: moved(defaults.namespaces, address, to) }), read, "Remove", comesFrom(placed)),
      );
    });
    const defaultPlaces = defaults.namespaces.map((of) =>
      row(
        of.namespace,
        el("span", { class: "setting-meta" }, of.signer !== undefined && pill("Signed"), of.registry),
        runs && page.act("registry.defaults", everyones({ namespaces: defaults.namespaces.filter((one) => one !== of) }), read, "Remove"),
      ),
    );
    const placeForAll = runs && defaults.registries.length > 0 && page.form("registry.defaults", placing(defaults.registries), (filled) => everyones(placedIn(defaults.namespaces, filled)), read, "Choose the default registry for a namespace", "What people here have already stays in use. Whoever placed it themselves still gets it from there, held to your key. One that is listed already is changed, its key too.");
    const offer = runs && page.form("registry.offer", [{ name: "address", like: "https://registry.example" }], ({ address }) => ({ address }), read);
    shown.replaceChildren(
      part("Your registries",
        rows.length > 0 ? el("div", { class: "rows" }, ...rows) : empty(defaultRows.length > 0 ? "You have chosen none, so the default ones below are used." : "You have chosen none."),
        add,
        el("h3", {}, "Namespaces"),
        places.length > 0 ? el("div", { class: "rows" }, ...places) : empty("You have placed none. Each comes from where this CYFR places it, or else from the first registry."),
        addresses.length > 0 && place,
      ),
      part("Default registries",
        defaultRows.length > 0 ? el("div", { class: "rows" }, ...defaultRows) : empty("There are none. Whoever gets an entry chooses a registry first."),
        offer,
        (defaultPlaces.length > 0 || placeForAll) && el("h3", {}, "Namespaces"),
        defaultPlaces.length > 0 ? el("div", { class: "rows" }, ...defaultPlaces) : placeForAll && empty("None is placed. Each comes from the first registry, unless somebody placed it themselves."),
        placeForAll,
      ),
    );
  };
  page.add(shown);
  void reads(runsIt(viewer.first), "reads");
}

/** `all` with `one` in the place of the one of its name, or last. */
function put(all: Namespace[], one: Namespace): Namespace[] {
  const at = all.findIndex(({ namespace }) => namespace === one.namespace);
  return at < 0 ? [...all, one] : all.with(at, one);
}

/** What still comes from a registry that is to go. */
const comesFrom = (placed: Namespace[]) => `${placed.map(({ namespace }) => namespace).join(", ")} ${placed.length === 1 ? "comes" : "come"} from here. Say where from once it is gone.`;

/** Where that comes from then: one of `left`, which may be the same one as this CYFR has it for everyone, or nowhere it is held to. */
const elsewhere = (left: string[], gone?: string): Field => ({ name: "to", kind: "choice", optional: true, label: "From then on", options: [...left.map((address): [string, string] => [address, address === gone ? `${address}, as everyone here uses it` : address]), ["", LET_GO]] });

/** `all` once what came from `gone` comes from `to`, held to the same key, or is let go of. */
const moved = (all: Namespace[], gone: string, to?: string): Namespace[] =>
  all.flatMap((of) => (of.registry !== gone ? [of] : to ? [{ ...of, registry: to }] : []));
