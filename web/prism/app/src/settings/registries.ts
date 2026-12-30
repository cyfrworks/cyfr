// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Where entries are got from: the registries a person uses, and the ones this
// CYFR has for whoever chose none.

import { el } from "../dom.ts";
import type { Kernel } from "../kernel.ts";
import type { Namespace, Registry } from "../gen/registry.ts";
import { type Field, type Ground, type Page, empty, part, pill, row, several } from "../parts.ts";

const NONE_NEEDED = "None: what is public needs none";

export function registries(ground: Ground, page: Page): void {
  const { kernel, people } = ground;
  const loading = el("p", { class: "loading", role: "status" }, "Reading registries…");
  const shown = el("div", { class: "setting-panels" }, loading);
  const read = async () => {
    const found = await page.does(() => Promise.all([kernel.call("registry.set", {}), credentialsOf(kernel)]), "Your registries could not be read.");
    loading.remove();
    if (!found) return;
    const [{ registries: { registries, namespaces, defaults } }, credentials] = found;

    const uses = (credential: string) => {
      const name = credentials.get(credential);
      return name === undefined ? pill("Its credential can no longer be used", "warn") : pill(`Uses ${name}`);
    };
    const own = registries.map(({ address, credential }) =>
      row(address, credential && uses(credential), page.act("registry.set", { registries: registries.filter((one) => one.address !== address) }, read, "Remove")),
    );
    const add = page.form(
      "registry.set",
      [
        { name: "address", label: "Address", like: "https://registry.example" },
        { name: "credential", kind: "choice", optional: true, label: "Credential", options: [["", NONE_NEEDED], ...credentials] },
      ],
      ({ address, credential }) => ({ registries: put(registries, { address, ...(credential ? { credential } : {}) }, (one) => one.address) }),
      read,
      "Use a registry",
      "One that is listed already is changed.",
    );

    const placed = namespaces.map(({ namespace, registry, signer }) =>
      row(namespace, el("span", { class: "setting-meta" }, signer !== undefined && pill("Signed"), registry), page.act("registry.set", { namespaces: namespaces.filter((one) => one.namespace !== namespace) }, read, "Remove")),
    );
    const known = [...new Set([...registries.map(({ address }) => address), ...defaults.registries])];
    const signer: Field = { name: "signer", kind: "long", optional: true, label: "Public key that has to have signed it, if any", like: "-----BEGIN PUBLIC KEY-----" };
    const place = page.form(
      "registry.set",
      [{ name: "namespace", label: "Namespace", like: "example" }, { name: "registry", kind: "choice", label: "Registry", options: known.map((address) => [address, address]) }, signer],
      ({ namespace, registry, signer }) => ({ namespaces: put(namespaces, { namespace, registry, ...(signer ? { signer } : {}) }, (one) => one.namespace) }),
      read,
      "Choose where a namespace comes from",
      "One that is listed already is changed, its key too.",
    );

    const everyones = defaults.registries.map((address) => row(address, ""));
    const change = people.me?.administrator && page.form(
      "registry.defaults",
      [{ name: "registries", kind: "long", optional: true, value: defaults.registries.join("\n") }],
      ({ registries = "" }) => ({ registries: several(registries) }),
      read,
    );
    shown.replaceChildren(
      part("Your registries",
        own.length > 0 ? el("div", { class: "rows" }, ...own) : empty(everyones.length > 0 ? "You have chosen none, so the default ones below are used." : "You have chosen none."),
        add,
        el("h3", {}, "Namespaces"),
        placed.length > 0 ? el("div", { class: "rows" }, ...placed) : empty("You have placed none. Each comes from the first registry."),
        known.length > 0 && place,
      ),
      part("Default registries",
        everyones.length > 0 ? el("div", { class: "rows" }, ...everyones) : empty("There are none. Whoever gets an entry chooses a registry first."),
        change,
      ),
    );
  };
  page.add(shown);
  void read();
}

/** `all` with `one` in the place of the one of its name, or last. */
function put<One extends Registry | Namespace>(all: One[], one: One, name: (of: One) => string): One[] {
  const at = all.findIndex((held) => name(held) === name(one));
  return at < 0 ? [...all, one] : all.with(at, one);
}

/** What each credential that a registry takes is called. */
async function credentialsOf(kernel: Kernel): Promise<Map<string, string>> {
  const found = new Map<string, string>();
  for (let after: string | undefined, more = true; more; ) {
    const answer = await kernel.call("vault.list", after ? { after } : {});
    if (!("entries" in answer)) break;
    for (const { entry, name, kind, state } of answer.entries.entries) if (kind === "registry" && state === "live") found.set(entry, name);
    after = answer.entries.entries.at(-1)?.entry;
    more = answer.entries.more && after !== undefined;
  }
  return found;
}
