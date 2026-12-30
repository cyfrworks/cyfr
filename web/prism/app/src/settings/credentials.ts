// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A person's credentials. A secret is typed in the kernel's own form: this
// page asks for the form, learns how it ended, and reads of a credential
// only what it is called and where it may go.

import { button, el } from "../dom.ts";
import { type Ground, type Listing, type Page, asks, part, row, several } from "../parts.ts";

type Listed = { kind: string; hosts: readonly string[]; placement?: string | undefined; disclosable: boolean };

/** Whether a credential says no place in a request, though its kind goes in them and code does not see it: it is of no use until it is given again. */
const lacksAPlace = ({ kind, placement, disclosable }: Listed) => !placement && !disclosable && !["bundle", "signing", "oauth_client"].includes(kind);

/** Where a credential goes, in a few words. */
const goes = ({ kind, hosts, placement }: Listed) => (placement || kind === "oauth_client" ? `sent to ${hosts.join(", ") || "nowhere"}` : "sent in no request");

/** How it goes there, or what has to be done before it does. */
function sentAs(kind: string, placement?: string): string {
  if (placement) return `Sent as ${placement}`;
  if (kind === "oauth_client") return "Sent to its provider alone, as accounts are connected there.";
  if (kind === "signing") return "It checks what is posted to your CYFR, and is sent to nobody.";
  if (kind === "bundle") return "Sent in no request. Code you let see it reads it.";
  return `Sent in no request: it does not say where in one it goes. To have it sent, ${kind === "oauth" ? "connect the account" : "add it"} again.`;
}

export function credentials(ground: Ground, page: Page): void {
  const { kernel } = ground;
  const details = el("div", { class: "setting-detail" });
  const list: Listing = page.list(
    async (after) => {
      const answer = await kernel.call("vault.list", after ? { after } : {});
      if (!("entries" in answer)) return { items: [] };
      const { entries, more } = answer.entries;
      return { items: entries, next: more ? entries.at(-1)?.entry : undefined };
    },
    ({ entry, name, kind, hosts, placement, state, default: first, disclosable, provider }, again) =>
      row(
        name,
        [kind.replace("_", " "), provider, state !== "live" && state, goes({ kind, hosts, placement, disclosable }), first && "used first", disclosable && "code may see it"].filter(Boolean).join(" · "),
        state !== "revoked" && kind !== "oauth" && lacksAPlace({ kind, hosts, placement, disclosable }) && asks(ground, page, "Add it again", "secret_form", list),
        button("Change", () => change(entry, again)),
        state !== "revoked" && page.act("vault.revoke", { entry }, again),
      ),
    "You stored none.",
  );
  const change = async (entry: string, again: () => unknown) => {
    const answer = await page.does(() => kernel.call("vault.list", { entry }));
    if (!answer || !("entry" in answer)) return;
    const { name, kind, destination, placement, default: first } = answer.entry.entry;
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
    details.replaceChildren(el("p", { class: "quiet" }, sentAs(kind, placement)), form);
  };
  page.actions(asks(ground, page, "Add a credential", "secret_form", list)).add(
    part("Stored credentials", el("p", { class: "quiet" }, "You enter secrets in your CYFR’s secure form. Their values cannot be read back."), list.element, details),
  );
}
