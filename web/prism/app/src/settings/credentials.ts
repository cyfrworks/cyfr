// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A person's credentials. A secret is typed in the kernel's own form: this
// page asks for the form, learns how it ended, and reads of a credential
// only what it is called and where it may go.

import { button, el } from "../dom.ts";
import type { EntryKind, Listed } from "../gen/vault.ts";
import { type Choice, type Ground, Missing, type Page, asks, fills, part, row } from "../parts.ts";
import { byLines, byWords } from "../../../shared/src/lists.ts";

const HOSTS = "The servers this secret may go to, by name. *.example.com is every name under example.com, so api.example.com stays allowed for as long as that is here.";
const PATHS = "Where on those servers it may go. /v1 is /v1 itself and all under it, such as /v1/chat, and not /v10. With none named it may go anywhere on them, so the last one cannot be taken away here.";

/** Whether CYFR picks one of several such credentials by itself, so that one of them can be used first: any other is named by what uses it. */
const isPicked = ({ kind, provider }: { kind: string; provider?: string | undefined }) => ["api_key", "oauth", "oauth_client"].includes(kind) || (kind === "bundle" && !!provider);

/** The kinds that go in requests, each in the one place it says. */
const PLACED = ["api_key", "oauth", "registry", "chat"];

/** Where a credential goes, in a few words, or nothing for one of a kind that is sent nowhere. One that has to say a place in a request and says none goes with none, until its person gives it again. */
function goes({ kind, hosts, placement }: { kind: string; hosts: readonly string[]; placement?: string | undefined }): string | false {
  if (PLACED.includes(kind) && !placement) return `not sent until you ${kind === "oauth" ? "connect it again" : "replace it"}`;
  return (PLACED.includes(kind) || kind === "oauth_client") && `sent to ${hosts.join(", ")}`;
}

/** Every credential a person stored, as their list says it. */
export async function listed({ kernel }: Pick<Ground, "kernel">): Promise<Listed[]> {
  const found: Listed[] = [];
  for (let after: string | undefined, more = true; more; more = after !== undefined) {
    const answer = await kernel.call("vault.list", after ? { after } : {});
    if (!("entries" in answer)) break;
    const { entries, more: isMore } = answer.entries;
    found.push(...entries);
    after = isMore ? entries.at(-1)?.entry : undefined;
  }
  return found;
}

/** Those of `all` that are used and fit, to choose among: by what each is called and where it goes. The one that `stood` there stays what it is, also where it fits no more. */
export function fitting(all: readonly Listed[], fits: (one: Listed) => boolean, stood = ""): Choice[] {
  const called = (one: Listed) => [one.name, goes(one)].filter(Boolean).join(", ");
  const does = (one: Listed) => one.state === "live" && fits(one);
  return all.filter((one) => does(one) || one.entry === stood).map((one): Choice => [one.entry, does(one) ? called(one) : `${one.name}, which cannot be used here`]);
}

/** Whether one that goes to `hosts` may go to `host`: to each by its name, and to every name under one that begins with `*.`. */
export const goesTo = (hosts: readonly string[], host: string) => hosts.some((of) => (of.startsWith("*.") ? host.endsWith(of.slice(1)) && host.length >= of.length : of === host));

/** The host that `address` names, or nothing where it is none yet. */
export function hostOf(address: string): string | undefined {
  try {
    return new URL(address).hostname;
  } catch {
    return undefined;
  }
}

/** The credentials of `kind` to choose among. */
export const credentialChoices = async (ground: Ground, kind: EntryKind): Promise<Choice[]> => fitting(await listed(ground), (one) => one.kind === kind);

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
    ({ entry, name, kind, hosts, placement, state, default: first, disclosable, provider }, again) =>
      row(
        name,
        [kind.replace("_", " "), provider, state !== "live" && state, goes({ kind, hosts, placement }), first && isPicked({ kind, provider }) && `used first ${provider ? `at ${provider}` : "for these hosts"}`, disclosable && (kind === "bundle" ? "for code to see" : "code may see it")].filter(Boolean).join(" · "),
        button("Change", () => change(entry, again)),
        state !== "revoked" && button(kind === "oauth" ? "Connect again" : "Replace", () => fills(page, () => kernel.replace(entry), again)),
        state !== "revoked" && page.act("vault.revoke", { entry }, again),
      ),
    "You stored none.",
  );
  const change = async (entry: string, again: () => unknown) => {
    const answer = await page.does(() => kernel.call("vault.list", { entry }));
    if (!answer || !("entry" in answer)) return;
    const { name, kind, provider, destination, placement, disclosable, default: first } = answer.entry.entry;
    const form = page.form(
      "vault.update",
      [{ name: "name", value: name }, ...(isPicked({ kind, provider }) ? [{ name: "default", kind: "check", label: "Used first. Any other that fits some of the same is used first no more", value: first } as const] : []), ...(destination ? [{ name: "hosts", label: "Hosts it may be sent to, of those it may now", about: HOSTS, value: byWords.shown(destination.hosts) }, { name: "paths", kind: "long", label: "Paths, of those it may now, one on each line", about: PATHS, optional: true, value: byLines.shown(destination.paths) } as const] : []), ...(disclosable && kind === "api_key" ? [{ name: "disclosable", kind: "check", label: "Code may see it", value: true } as const] : [])],
      (filled) => {
        const narrowed = destination && { ...destination, hosts: byWords.read(filled.hosts, destination.hosts), paths: byLines.read(filled.paths ?? "", destination.paths) };
        if (narrowed?.paths.length === 0 && destination && destination.paths.length > 0) throw new Missing("One path has to stay: with none named it could go anywhere on those servers.");
        const isSame = JSON.stringify(narrowed) === JSON.stringify(destination);
        return { entry, ...(filled.name === name ? {} : { name: filled.name }), ...(filled.default === undefined || filled.default === first ? {} : { default: filled.default }), ...(isSame || !narrowed ? {} : { destination: narrowed }), ...(filled.disclosable === false ? { disclosable: false } : {}) };
      },
      () => (details.replaceChildren(), again()),
      `Change ${name}`,
      undefined,
      { of: () => entry },
    );
    form.setAttribute("open", "");
    details.replaceChildren(...(placement ? [el("p", { class: "quiet" }, `Sent as ${placement}`)] : []), form);
  };
  page.actions(asks(ground, page, "Add a credential", "secret_form", list)).add(
    part("Stored credentials", el("p", { class: "quiet" }, "You enter secrets in your CYFR’s secure form. This page never shows them."), list.element, details),
  );
}
