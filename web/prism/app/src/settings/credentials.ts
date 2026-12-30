// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A person's credentials. A secret is typed in the kernel's own form: this
// page asks for the form, learns how it ended, and reads of a credential
// only what it is called and where it may go.

import { button, el } from "../dom.ts";
import { type Ground, type Page, asks, part, row, several } from "../parts.ts";

export function credentials(ground: Ground, page: Page): void {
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
      [{ name: "name", value: name }, { name: "default", kind: "check", value: first }, { name: "hosts", label: "Hosts it may be sent to, of those it may now", about: "The servers this secret may go to, by name. Take one out and it is sent there no more.", value: destination.hosts.join(", ") }, { name: "paths", label: "Paths, of those it may now", about: "Where on those servers it may go: every address that begins so, such as /v1. With none named, it may go anywhere on them.", optional: true, value: destination.paths.join(", ") }],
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
}
