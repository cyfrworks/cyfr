// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A person's credentials. A secret is typed in the kernel's own form: this
// page asks for the form, learns how it ended, and reads of a credential
// only what it is called and where it may go.

import { button, el } from "../dom.ts";
import type { Entry, EntryKind, EntryState, Listed } from "../gen/vault.ts";
import { Choices, type Ground, type Listing, Missing, type Page, asks, fills, part, row } from "../parts.ts";
import { nothingYet } from "../nothing.ts";
import { type Choice, lendable, quoted } from "../../../shared/src/names.ts";
import { misdirected } from "../../../shared/src/destinations.ts";
import { byLines, byWords } from "../../../shared/src/lists.ts";

const HOSTS = "You can only remove hosts here. *.example.com covers every name under example.com, so api.example.com stays allowed for as long as that is here.";
const PATHS = "You can only remove paths here, and one has to stay. /v1 covers /v1 and everything under it, such as /v1/chat, and not /v10.";

/** Whether CYFR picks one of several such credentials by itself, so that one of them can be used first: any other is named by what uses it. */
const isPicked = ({ kind, provider }: { kind: string; provider?: string | undefined }) => ["api_key", "oauth", "oauth_client"].includes(kind) || (kind === "bundle" && !!provider);

/** What gives a credential of `kind` something else to hold, and another place in a request, is called. */
const replaces = (kind: string) => (kind === "oauth" ? "Connect again" : "Replace");

/** What each kind of credential is called. */
const KINDS = { api_key: "API key", oauth: "Account you sign in to", oauth_client: "Client at a provider", bundle: "Bundle of secrets", registry: "Registry login", chat: "Chat bot token", signing: "Signing secret" } as const satisfies Record<EntryKind, string>;
/** How a credential that is not in use stands, in words. */
const STATES = { suspended: "Suspended", revoked: "Deleted" } as const satisfies Record<Exclude<EntryState, "live">, string>;

/** The kinds that go in requests, each in the one place it says. */
const PLACED = ["api_key", "oauth", "registry", "chat"];

/** Where a credential goes, in a few words, or nothing for one that was ended or is of a kind that is sent nowhere. One that has to say a place in a request and says none goes with none, until its person gives it again. */
function goes({ kind, hosts, placement, state }: { kind: string; hosts: readonly string[]; placement?: string | undefined; state: string }): string | false {
  if (state === "revoked") return false;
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

/** Those of `all` that are used and fit, to choose among: by what each is called among them, and where it goes. The one that `stood` there stays what it is, also where it fits no more. */
export function fitting(all: readonly Listed[], fits: (one: Listed) => boolean, stood = ""): Choice[] {
  const does = (one: Listed) => one.state === "live" && fits(one);
  const these = all.filter((one) => does(one) || one.entry === stood);
  const names = new Map(lendable(these.map(({ entry, name }) => [entry, name])));
  return these.map((one): Choice => [one.entry, does(one) ? [names.get(one.entry), goes(one)].filter(Boolean).join(", ") : `${names.get(one.entry)}, which can’t be used here`]);
}

/** Whether one that goes to `hosts` may go to `host`: to each by its name, and to every name under one that begins with `*.`. */
export const goesTo = (hosts: readonly string[], host: string) => hosts.some((of) => (of.startsWith("*.") ? host.endsWith(of.slice(1)) && host.length >= of.length : of === host));

/** Where `address` is, or nothing where it is none yet. */
function placeOf(address: string): { scheme: string; host: string; port: number; path: string } | undefined {
  try {
    const { protocol, hostname: host, port, pathname: path } = new URL(address);
    const scheme = protocol.slice(0, -1);
    return { scheme, host, port: Number(port) || (scheme === "http" ? 80 : 443), path };
  } catch {
    return undefined;
  }
}
export const hostOf = (address: string): string | undefined => placeOf(address)?.host;

/** One kind of request: its method, and its path past the address it is asked at. */
export type Request = readonly [method: string, past: string];
/** What is asked with a credential: at `url`, by each of `methods`, and all of it below `path` of that address, where it has to go there for certain. Of `oneOf` it has to go to one at least. */
export interface Asked {
  url: string;
  methods: readonly string[];
  path?: string;
  oneOf?: readonly Request[];
  /** Where in a request it is read. */
  as: string;
}
/** Said beside one that was chosen and could not be looked into. */
export const UNREAD = "Where this one may be sent couldn’t be read. This CYFR checks it when you send this.";

/** Why the credential `is` cannot be used for what is `asked`, or nothing where it can: its home says the same once it is sent. */
export function misfit({ name: named, destination, placement }: Entry, { url, methods, path, oneOf, as }: Asked): string | undefined {
  const to = placeOf(url);
  if (!to || !destination) return undefined;
  const name = quoted(named);
  const { scheme, port, hosts, paths } = destination;
  const instead = "Choose another, or add one that fits under Settings → Credentials.";
  if (!goesTo(hosts, to.host)) return `${name} may not be sent to ${to.host}. ${instead}`;
  if (scheme !== to.scheme || port !== to.port) return `${name} is for ${scheme} at port ${port}, and this address is ${to.scheme} at port ${to.port}. ${instead}`;
  if (!methods.every((method) => (destination.methods as string[]).includes(method))) return `${name} is sent with ${destination.methods.join(", ")}, and this uses ${methods.join(" and ")}. ${instead}`;
  if (placement !== as) return `${name} is sent ${placement ? `as ${placement}` : "nowhere"}, and this needs it as ${as}. ${instead}`;
  if (paths.length === 0) return undefined;
  const base = to.path.replace(/\/$/, "");
  if (oneOf) {
    const there = oneOf.filter(([, past]) => paths.some((of) => `${base}${past}/`.startsWith(`${of.replace(/\/$/, "")}/`)));
    if (there.some(([method]) => (destination.methods as string[]).includes(method))) return undefined;
    // What is asked along its paths is asked by other methods than it is sent with.
    if (there.length > 0) return `${name} is sent with ${destination.methods.join(", ")}, and this uses ${[...new Set(there.map(([method]) => method))].join(" and ")}. ${instead}`;
    return `${name} may only be sent to ${paths.join(", ")}, and a program asks ${to.host} at ${oneOf.map(([, past]) => `${base}${past}`).join(", ")}. ${instead}`;
  }
  if (path === undefined) return undefined;
  const below = `${base}${path}`;
  const isBelow = paths.some((of) => below.startsWith(`${of.replace(/\/$/, "")}/`) || of.startsWith(below));
  return isBelow ? undefined : `${name} may only be sent to ${paths.join(", ")}, and this asks under ${below}. ${instead}`;
}

/** All that is known of the credential `entry`, or nothing where that cannot be read: then its home alone says whether it can be used. */
export async function whole({ kernel }: Pick<Ground, "kernel">, entry: string): Promise<Entry | undefined> {
  const answer = await kernel.call("vault.list", { entry }).catch(() => undefined);
  return answer && "entry" in answer ? answer.entry.entry : undefined;
}

/** What a person stored, for every part of a page that one is chosen in: read as a part asks for it, and once more as another is stored. */
export class Stored {
  readonly #ground: Ground;
  readonly #page: Page;
  #all: readonly Listed[] = [];
  #reads: Promise<void> | undefined;
  /** All that was known of each as it was last looked into, or that it could not be read. */
  readonly #known = new Map<string, Entry | "unread">();
  /** Each that is being looked into. Only that is shared: whatever is stored may be replaced under its own id at any time. */
  readonly #looks = new Map<string, Promise<Entry | undefined>>();
  readonly #lists = new Map<Choices, () => boolean>();
  /** One is being signed for. */
  #isAwaited = false;
  readonly #back = () => void (this.#isAwaited && this.#again());

  constructor(ground: Ground, page: Page) {
    [this.#ground, this.#page] = [ground, page];
    globalThis.addEventListener("focus", this.#back);
  }

  /** The page is left. */
  end(): void {
    globalThis.removeEventListener("focus", this.#back);
  }

  /** Those that `now` gives of all there are, for as long as whoever chooses of them `isThere`. */
  choices(none: string, now: (all: readonly Listed[]) => readonly Choice[], isThere: () => boolean): Choices {
    const choices = new Choices(none);
    this.#lists.set(choices, isThere);
    void choices.offer(() => this.#read().then(() => () => now(this.#all)));
    return choices;
  }

  /** Whether any there is fits. */
  has(fits: (one: Listed) => boolean): boolean {
    return fitting(this.#all, fits).length > 0;
  }

  kindOf(entry: string): string | undefined {
    return this.#all.find((one) => one.entry === entry)?.kind;
  }

  /** `entry` was chosen: what was known of it was of before. */
  chose(entry: string): void {
    this.#known.delete(entry);
  }

  /** All that is known of `entry` since it was chosen, or that it could not be read. `then` is called once either is so. */
  known(entry: string, then: () => void): Entry | "unread" | undefined {
    const known = this.#known.get(entry);
    if (known === undefined) void this.whole(entry).then(then);
    return known;
  }

  isUnread(entry: string): boolean {
    return this.#known.get(entry) === "unread";
  }

  /** Looks into `entry`, as it is now. */
  whole(entry: string): Promise<Entry | undefined> {
    const going = this.#looks.get(entry);
    if (going) return going;
    const looks = whole(this.#ground, entry).then((is) => {
      this.#known.set(entry, is ?? "unread");
      this.#looks.delete(entry);
      return is;
    });
    this.#looks.set(entry, looks);
    return looks;
  }

  /** Has the kernel ask for another. It is signed for in the kernel's own dialog, which says nothing here: it is there once its person is back. */
  async adds(): Promise<void> {
    const ended = await fills(this.#page, () => this.#ground.kernel.form("secret_form"), () => this.#again());
    if (ended === "signing") this.#isAwaited = true;
  }

  #read(): Promise<void> {
    return (this.#reads ??= listed(this.#ground).then((now) => {
      if (now.some(({ entry }) => !this.#all.some((one) => one.entry === entry))) this.#isAwaited = false;
      this.#all = now;
    }).finally(() => void (this.#reads = undefined)));
  }

  async #again(): Promise<void> {
    this.#known.clear();
    for (const [choices, isThere] of this.#lists) if (!isThere()) this.#lists.delete(choices);
    await Promise.all([...this.#lists.keys()].map((choices) => choices.again()));
  }
}

/** The credentials of any of `kinds` to choose among. */
export const credentialChoices = async (ground: Ground, ...kinds: EntryKind[]): Promise<Choice[]> => fitting(await listed(ground), (one) => kinds.includes(one.kind));

export function credentials(ground: Ground, page: Page): void {
  const { kernel } = ground;
  const details = page.detail();
  const list: Listing = page.list(
    async (after) => {
      const answer = await kernel.call("vault.list", after ? { after } : {});
      if (!("entries" in answer)) return { items: [] };
      const { entries, more } = answer.entries;
      return { items: entries, next: more ? entries.at(-1)?.entry : undefined };
    },
    ({ entry, kind, hosts, placement, state, default: first, disclosable, provider }, again, called) =>
      row(
        called,
        [KINDS[kind], provider, state !== "live" && STATES[state], goes({ kind, hosts, placement, state }), first && isPicked({ kind, provider }) && `default ${provider ? `at ${provider}` : "for these hosts"}`, disclosable && "reagents and programs can read it"].filter(Boolean).join(" · "),
        state !== "revoked" && button("Change", () => change(entry, called, again)),
        state !== "revoked" && button(replaces(kind), () => fills(page, () => kernel.replace(entry), again)),
        state !== "revoked" && page.act("vault.revoke", { entry }, () => (details.ended(entry), again())),
      ),
    () => nothingYet("No credentials yet", "A credential lets your Aqua use a service with your key. Nobody can read the key itself unless you allow it.", asks(ground, page, "Add a credential", "secret_form", list)),
    ({ entry, name }) => [entry, name],
  );
  const change = async (entry: string, called: string, again: () => unknown) => {
    const { shows, says } = details.chooses(entry);
    const answer = await page.does(() => kernel.call("vault.list", { entry }), undefined, says);
    if (!answer || !("entry" in answer)) return;
    const { name, kind, provider, destination, placement, disclosable, default: first, state } = answer.entry.entry;
    // It was ended since its row was read: what is open for another stays.
    if (state === "revoked") {
      details.ended(entry);
      page.say(`${quoted(called)} was deleted and can no longer be changed.`);
      return void again();
    }
    const form = page.form(
      "vault.update",
      [{ name: "name", value: name }, ...(isPicked({ kind, provider }) ? [{ name: "default", kind: "check", label: `Default. It takes the place of any other default ${provider ? `for ${provider}` : "for the same hosts"}`, ...(kind === "oauth_client" ? {} : { about: "What you always allowed with another credential may ask again with this one." }), value: first } as const] : []), ...(destination ? [{ name: "hosts", label: "Hosts it may be sent to", about: HOSTS, value: byWords.shown(destination.hosts) }, { name: "paths", kind: "long", label: "Paths, one on each line", about: PATHS, optional: true, value: byLines.shown(destination.paths) } as const] : []), ...(disclosable && kind === "api_key" ? [{ name: "disclosable", kind: "check", label: "Reagents and programs can read it", value: true } as const] : [])],
      (filled) => {
        const narrowed = destination && { ...destination, hosts: byWords.read(filled.hosts, destination.hosts), paths: byLines.read(filled.paths ?? "", destination.paths) };
        if (narrowed?.paths.length === 0 && destination && destination.paths.length > 0) throw new Missing("One path has to stay. With none, it could be sent anywhere on those hosts.");
        const wrong = narrowed && misdirected(narrowed);
        if (wrong) throw new Missing(wrong);
        const isSame = JSON.stringify(narrowed) === JSON.stringify(destination);
        return { entry, ...(filled.name === name ? {} : { name: filled.name }), ...(filled.default === undefined || filled.default === first ? {} : { default: filled.default }), ...(isSame || !narrowed ? {} : { destination: narrowed }), ...(filled.disclosable === false ? { disclosable: false } : {}) };
      },
      () => (shows(), again()),
      `Change ${quoted(called)}`,
      undefined,
      { of: () => entry },
    );
    form.setAttribute("open", "");
    shows(...(placement && destination ? [el("p", { class: "quiet" }, `Sent as ${placement}, with ${destination.methods.join(", ")}. To change either, press ${replaces(kind)}.`)] : []), form);
  };
  page.actions(asks(ground, page, "Add a credential", "secret_form", list)).add(
    part("Your credentials", list.element, details.element),
  );
}
