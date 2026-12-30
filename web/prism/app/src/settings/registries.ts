// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Where entries are looked for: the registries a person uses, and the ones this CYFR begins with.

import { el } from "../dom.ts";
import { type Ground, type Page, empty, part, pill, row } from "../parts.ts";
import { byWords } from "../../../shared/src/lists.ts";

export function registries(ground: Ground, page: Page): void {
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
      ({ registries }) => ({ registries: byWords.read(registries) }),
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
}

/** The key a namespace was held to, where it still comes from the same registry. */
function signerOf(held: { namespace: string; registry: string; signer?: string }[], namespace: string, registry: string): { signer?: string } {
  const signer = held.find((one) => one.namespace === namespace && one.registry === registry)?.signer;
  return signer ? { signer } : {};
}
