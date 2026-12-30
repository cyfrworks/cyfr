// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A person's credentials. A secret is typed in the kernel's own form: this
// page asks for the form, learns how it ended, and reads of a credential
// only what it is called and where it may go.

import { button, el } from "../dom.ts";
import { type Ground, Missing, type Page, asks, part, row, several } from "../parts.ts";

const HOSTS = "The servers this secret may go to, by name. *.example.com is every name under example.com, so api.example.com stays allowed for as long as that is here.";
const PATHS = "Where on those servers it may go. /v1 is /v1 itself and all under it, such as /v1/chat, and not /v10. With none named it may go anywhere on them, so the last one cannot be taken away here.";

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
      [{ name: "name", value: name }, { name: "default", kind: "check", value: first }, { name: "hosts", label: "Hosts it may be sent to, of those it may now", about: HOSTS, value: destination.hosts.join(", ") }, { name: "paths", label: "Paths, of those it may now", about: PATHS, optional: true, value: destination.paths.join(", ") }],
      (filled) => {
        const narrowed = { ...destination, hosts: several(filled.hosts), paths: several(filled.paths ?? "") };
        if (narrowed.paths.length === 0 && destination.paths.length > 0) throw new Missing("One path has to stay: with none named it could go anywhere on those servers.");
        const isSame = JSON.stringify(narrowed) === JSON.stringify(destination);
        return { entry, ...(filled.name === name ? {} : { name: filled.name }), ...(filled.default === first ? {} : { default: filled.default }), ...(isSame ? {} : { destination: narrowed }) };
      },
      () => (details.replaceChildren(), again()),
      `Change ${name}`,
      undefined,
      { of: () => entry },
    );
    form.setAttribute("open", "");
    details.replaceChildren(form);
  };
  page.actions(asks(ground, page, "Add a credential", "secret_form", list)).add(
    part("Stored credentials", el("p", { class: "quiet" }, "You enter secrets in your CYFR’s secure form. Their values cannot be read back."), list.element, details),
  );
}
