// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A person's credentials. A secret is typed in the kernel's own form: this
// page asks for the form, learns how it ended, and reads of a credential
// only what it is called and where it may go.

import { button, el } from "../dom.ts";
import type { EntryKind } from "../gen/vault.ts";
import { type Choice, type Ground, type Page, asks, part, row, several } from "../parts.ts";

/** The credentials of any of `kinds` to choose among, by what they are called: those that are used. */
export async function credentialChoices({ kernel }: Ground, ...kinds: EntryKind[]): Promise<Choice[]> {
  const found: Choice[] = [];
  for (let after: string | undefined, more = true; more; more = after !== undefined) {
    const answer = await kernel.call("vault.list", after ? { after } : {});
    if (!("entries" in answer)) break;
    const { entries, more: isMore } = answer.entries;
    found.push(...entries.filter((one) => kinds.includes(one.kind) && one.state === "live").map(({ entry, name }): Choice => [entry, name]));
    after = isMore ? entries.at(-1)?.entry : undefined;
  }
  return found;
}

/** Whether CYFR picks one of several such credentials by itself, so that one of them can be used first: any other is named by what uses it. */
const isPicked = ({ kind, provider }: { kind: string; provider?: string | undefined }) => ["api_key", "oauth", "oauth_client"].includes(kind) || (kind === "bundle" && !!provider);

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
        [kind.replace("_", " "), provider, state !== "live" && state, hosts.length > 0 && `sent to ${hosts.join(", ")}`, first && isPicked({ kind, provider }) && `used first ${provider ? `at ${provider}` : "for these hosts"}`, disclosable && (kind === "bundle" ? "for code to see" : "code may see it")].filter(Boolean).join(" · "),
        button("Change", () => change(entry, again)),
        state !== "revoked" && page.act("vault.revoke", { entry }, again),
      ),
    "You stored none.",
  );
  const change = async (entry: string, again: () => unknown) => {
    const answer = await page.does(() => kernel.call("vault.list", { entry }));
    if (!answer || !("entry" in answer)) return;
    const { name, kind, provider, destination, default: first } = answer.entry.entry;
    const form = page.form(
      "vault.update",
      [{ name: "name", value: name }, ...(isPicked({ kind, provider }) ? [{ name: "default", kind: "check", label: "Used first. Any other that fits some of the same is used first no more", value: first } as const] : []), ...(destination ? [{ name: "hosts", label: "Hosts it may be sent to, of those it may now", value: destination.hosts.join(", ") }, { name: "paths", label: "Paths, of those it may now", optional: true, value: destination.paths.join(", ") } as const] : [])],
      (filled) => {
        const narrowed = destination && { ...destination, hosts: several(filled.hosts), paths: several(filled.paths ?? "") };
        const isSame = JSON.stringify(narrowed) === JSON.stringify(destination);
        return { entry, ...(filled.name === name ? {} : { name: filled.name }), ...(filled.default === undefined || filled.default === first ? {} : { default: filled.default }), ...(isSame || !narrowed ? {} : { destination: narrowed }) };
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
    part("Stored credentials", el("p", { class: "quiet" }, "You enter secrets in your CYFR’s secure form. This page never shows them."), list.element, details),
  );
}
