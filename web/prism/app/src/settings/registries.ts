// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Where entries are got from: the registries a person uses, and the ones this
// CYFR has for whoever chose none.

import { el } from "../dom.ts";
import type { Kernel } from "../kernel.ts";
import type { Namespace } from "../gen/registry.ts";
import { type Field, type Ground, type Page, empty, part, pill, row } from "../parts.ts";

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
    const choose = (address: string, credential?: string) => page.form(
      "registry.set",
      [{ name: "credential", kind: "choice", optional: true, label: "Credential", options: [["", NONE_NEEDED], ...credentials], value: credential ?? "" }],
      ({ credential }) => ({ registries: registries.map((one) => (one.address === address ? { address, ...(credential ? { credential } : {}) } : one)) }),
      read,
      "Choose its credential",
    );
    const own = registries.map(({ address, credential }) =>
      el("div", {},
        row(address, credential && uses(credential), page.act("registry.set", { registries: registries.filter((one) => one.address !== address) }, read, "Remove")),
        choose(address, credential),
      ),
    );
    const add = page.form(
      "registry.add",
      [
        { name: "address", label: "Address", like: "https://registry.example" },
        { name: "credential", kind: "choice", optional: true, label: "Credential", options: [["", NONE_NEEDED], ...credentials] },
      ],
      ({ address, credential }) => ({ address, ...(credential ? { credential } : {}) }),
      read,
    );

    const placed = namespaces.map(({ namespace, registry, signer }) =>
      row(namespace, el("span", { class: "setting-meta" }, signer !== undefined && pill("Signed"), registry), page.act("registry.set", { namespaces: namespaces.filter((one) => one.namespace !== namespace) }, read, "Remove")),
    );
    const known = [...new Set([...registries.map(({ address }) => address), ...defaults.registries])];
    const signer: Field = { name: "signer", kind: "long", optional: true, label: "Public key that has to have signed it, if any", like: "-----BEGIN PUBLIC KEY-----" };
    const place = page.form(
      "registry.set",
      [{ name: "namespace", label: "Namespace", like: "example" }, { name: "registry", kind: "choice", label: "Registry", options: known.map((address) => [address, address]) }, signer],
      ({ namespace, registry, signer }) => ({ namespaces: put(namespaces, { namespace, registry, ...(signer ? { signer } : {}) }) }),
      read,
      "Choose where a namespace comes from",
      "One that is listed already is changed, its key too.",
    );

    const runs = people.me?.administrator === true;
    const everyones = defaults.registries.map((address) =>
      row(address, "", runs && page.act("registry.defaults", { registries: defaults.registries.filter((one) => one !== address) }, read, "Remove")),
    );
    const offer = runs && page.form("registry.offer", [{ name: "address", like: "https://registry.example" }], ({ address }) => ({ address }), read);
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
        offer,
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
