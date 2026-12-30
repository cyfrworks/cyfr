// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Where entries are got from: the registries a person uses, and the ones this
// CYFR has for whoever chose none. Each change is made to what was read, and
// sent whole with the revision it was read at.

import { el } from "../dom.ts";
import type { Namespace, RegistryDefaultsArgs, RegistrySetArgs } from "../gen/registry.ts";
import type { Listed } from "../gen/vault.ts";
import { Choices, type Field, type Ground, type Page, empty, part, pill, row } from "../parts.ts";
import { fitting, goesTo, hostOf, listed } from "./credentials.ts";

const NONE_NEEDED = "What is public needs none.";
/** How every registry reads its credential in a request (`registry::client::bearer`). */
const READ_AS = "authorization: Bearer {}";
const LET_GO = "No registry of its own, and no key";

export function registries(ground: Ground, page: Page): void {
  const { kernel, people } = ground;
  const loading = el("p", { class: "loading", role: "status" }, "Reading registries…");
  const shown = el("div", { class: "setting-panels" }, loading);
  const read = async () => {
    const found = await page.does(() => Promise.all([kernel.call("registry.inspect", {}), listed(ground)]), "Your registries could not be read.");
    loading.remove();
    if (!found) return;
    const [{ registries: { revision, registries, namespaces, defaults } }, credentials] = found;
    const runs = people.me?.administrator === true;

    const yours = registries.map(({ address }) => address);
    const own = (change: Partial<RegistrySetArgs>) => ({ seen: revision, registries, namespaces, ...change });
    const uses = (credential: string) => {
      const name = credentials.find(({ entry, kind, state }) => entry === credential && kind === "registry" && state === "live")?.name;
      return name === undefined ? pill("Its credential can no longer be used", "warn") : pill(`Uses ${name}`);
    };
    /** What a registry at `address` takes, of what its person keeps for one: chosen by what it is called and where it goes. */
    const taken = (name: string, address: () => string, stood?: string): { field: Field; follows(): void } => {
      const host = () => hostOf(address());
      const fits = ({ kind, placement, hosts }: Listed) => kind === "registry" && placement === READ_AS && goesTo(hosts, host() ?? "");
      const choices = new Choices("You keep none that goes there. Add one under Settings, Credentials.");
      void choices.offer(Promise.resolve(() => (host() === undefined ? fitting(credentials, ({ kind }) => kind === "registry", stood) : fitting(credentials, fits, stood))));
      return { field: { name, kind: "pick", optional: true, label: "Credential", about: NONE_NEEDED, choices, value: stood ?? "" }, follows: () => choices.anew() };
    };
    const choose = (address: string, credential?: string) => page.form(
      "registry.set",
      [taken("credential", () => address, credential).field],
      ({ credential }) => own({ registries: registries.map((one) => (one.address === address ? { address, ...(credential ? { credential } : {}) } : one)) }),
      read,
      "Choose its credential",
    );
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
      ({ address, entry }) => ({ address, ...(entry ? { entry } : {}) }),
      read,
    );

    const known = [...new Set([...yours, ...defaults.registries])];
    const places = namespaces.map((of) =>
      row(
        of.namespace,
        el("span", { class: "setting-meta" }, of.signer !== undefined && pill("Signed"), !known.includes(of.registry) && pill("This registry was removed", "warn"), of.registry),
        page.act("registry.set", own({ namespaces: namespaces.filter((one) => one !== of) }), read, "Remove"),
      ),
    );
    const signer: Field = { name: "signer", kind: "long", optional: true, label: "Public key that has to have signed it, if any", like: "-----BEGIN PUBLIC KEY-----" };
    const place = page.form(
      "registry.set",
      [{ name: "namespace", label: "Namespace", like: "example" }, { name: "registry", kind: "choice", label: "Registry", options: known.map((address) => [address, address]) }, signer],
      ({ namespace, registry, signer }) => own({ namespaces: put(namespaces, { namespace, registry, ...(signer ? { signer } : {}) }) }),
      read,
      "Choose where a namespace comes from",
      "One that is listed already is changed, its key too.",
    );

    const everyones = (change: Partial<RegistryDefaultsArgs>) => ({ seen: defaults.revision, registries: defaults.registries, namespaces: defaults.namespaces, ...change });
    const defaultRows = defaults.registries.map((address, at) => {
      const others = defaults.registries.filter((one) => one !== address);
      const placed = defaults.namespaces.filter((one) => one.registry === address);
      return el("div", {},
        row(
          address,
          at === 0 && defaults.registries.length > 1 && pill("First"),
          runs && at > 0 && page.act("registry.defaults", everyones({ registries: [address, ...others] }), read, "Make first"),
          runs && placed.length === 0 && page.act("registry.defaults", everyones({ registries: others }), read, "Remove"),
        ),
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
    const offer = runs && page.form("registry.offer", [{ name: "address", like: "https://registry.example" }], ({ address }) => ({ address }), read);
    shown.replaceChildren(
      part("Your registries",
        rows.length > 0 ? el("div", { class: "rows" }, ...rows) : empty(defaultRows.length > 0 ? "You have chosen none, so the default ones below are used." : "You have chosen none."),
        add,
        el("h3", {}, "Namespaces"),
        places.length > 0 ? el("div", { class: "rows" }, ...places) : empty("You have placed none. Each comes from where this CYFR places it, or else from the first registry."),
        known.length > 0 && place,
      ),
      part("Default registries",
        defaultRows.length > 0 ? el("div", { class: "rows" }, ...defaultRows) : empty("There are none. Whoever gets an entry chooses a registry first."),
        offer,
        defaultPlaces.length > 0 && el("h3", {}, "Namespaces"),
        defaultPlaces.length > 0 && el("div", { class: "rows" }, ...defaultPlaces),
      ),
    );
  };
  page.add(shown);
  void read();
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
