// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The kernel's own forms: a new secret, who to share with, and a chat to
// pair. They are pages of the kernel document, in its top layer, so what is
// typed in them is typed to the kernel alone, and is gone when one closes.
// Submitting one is an ordinary call, which the home answers with a card
// where its person has to sign.

import type { Guard } from "./cards.ts";
import { AT_WORK, type Asked, type Confirmations, DONE_ELSEWHERE, NOT_KEPT, OVER, cardOf } from "./confirm.ts";
import { el, trapFocus } from "./dom.ts";
import { type Credential, type Destination, type Held, destinationOf, documentOf, newEntry, readIntake, sealedPut, tradedAt, unfit } from "./intake.ts";
import { isPlaced, misplaced, placeAt, placementOf } from "./placement.ts";
import { type Outcome, unreadable } from "./sync.ts";
import { misdirected } from "../../shared/src/destinations.ts";
import { byLines, bySpaces, byWords } from "../../shared/src/lists.ts";
import { type Choice, type Names, type Sits, apart, called as calledHere, lendable, quoted, sharedThreads } from "../../shared/src/names.ts";
import { isObject } from "./wire/port.ts";
import { refused } from "./wire/rejection.ts";

/** The chat apps a bot may be in, what has to be stored to pair with one, and what else than a bot's token `channel.pair` takes of it: its name there, its person's word for it, and its kind. */
export const CHATS: Record<string, [name: string, stored: string, beside?: [arg: string, label: string, kind: Credential["kind"]]]> = {
  telegram: ["Telegram", "a Chat bot token for api.telegram.org"],
  slack: ["Slack", "two Chat bot tokens for slack.com: your bot's own, and the app-level one it connects with", ["opened_with", "Connects with", "chat"]],
  discord: ["Discord", "a Chat bot token for discord.com and *.discord.gg, with the methods GET and POST"],
  whatsapp: ["WhatsApp", "a Chat bot token for graph.facebook.com, and your app's secret as a Signing secret", ["signed_with", "Signed with", "signing"]],
};

/** What a credential may be, and the methods it is sent with unless its person says others: none for what CYFR sends nowhere. An account is none that is typed: its person signs in at its provider. */
const KINDS: Record<Credential["kind"] | "oauth", [label: string, methods?: string]> = {
  api_key: ["API key", "POST"],
  bundle: ["Bundle of secrets for code"],
  chat: ["Chat bot token", "POST"],
  signing: ["Signing secret"],
  registry: ["Registry login", "GET, HEAD"],
  oauth: ["Account you sign in to", "GET, POST"],
  oauth_client: ["Client at a provider, for everyone here"],
};

/** What becomes of a credential of each kind, as the card that is signed for it says it too. `seen` is whether code may see a key. */
function becomes(of: keyof typeof KINDS, seen: boolean): string {
  switch (of) {
    case "bundle":
      return "It is for code to see. Code that you allow on a card can send it anywhere it may reach. CYFR sends it nowhere itself.";
    case "signing":
      return "CYFR compares signatures with it and sends it nowhere. Nobody can read it back.";
    case "oauth":
      return "You sign in at the provider. What it allows is used at the addresses you name. The card shows where its tokens come from.";
    case "registry":
      return "CYFR sends it to the registry you name and nowhere else. One that only gets entries goes with GET and HEAD. A publishing key, which a registry makes for one namespace, goes with POST and PUT too: tick that below. Nobody can read it back.";
    case "oauth_client":
      return `Everyone in this CYFR connects their accounts at this provider with it. Only an administrator stores one. Give the provider this address to send people back to: ${location.origin}/auth/oauth/callback`;
    default:
      return seen
        ? "CYFR sends it to the addresses you name. Code that you allow on a card sees it, and can send it anywhere it may reach."
        : "CYFR sends it to the addresses you name and nowhere else. Nobody can read it back.";
  }
}

/** What every key begins with that the page of an account service made to publish with. */
const PUBLISHING = "cyfr_pt_";

const NO_PROVIDER = "This CYFR has no client at any provider yet. An administrator adds one first.";

/** The most secrets one bundle is made of. */
const BUNDLED = 16;

/** A chat app this CYFR has no bridge to, as `channel.list` calls it: its person's own script or app, which calls with a token. */
const OWN = "external";
const NOTHING = "You have nothing to share yet. What can be shared is an API key that code may not see: store one under Credentials first.";
const NARROW = "Whoever uses one could reach everything at its address. Name a path below / for it under Credentials first, such as /v1.";
const CHOOSE = "Choose one";
/** What has to be stored to pair with a bot in the chat app `platform`, and where that is done. */
const stored = (platform: string): string => `${CHATS[platform]?.[0]} takes ${CHATS[platform]?.[1]}. Store what is missing first: in Settings, under Credentials.`;
/** What a token of one's own is let to: what any paired chat is. */
const LETS = "It writes as you, to your Aqua and in any thread you sit in, and reads what comes of that. It can stop your Aqua, and refuse whatever waits for your answer. It can allow something once only where you let it in Security.";

/** What is said while the home is out of reach. */
export const RECONNECTS = "Reconnecting…";

/** What became of a tool server that was signed for: it is asked what it offers after that, and may not answer. */
const SERVED = "It is kept. Settings, under Tool servers, says whether it answers.";
/** What an answer says became of what was signed for, by the answer's own name. */
const BECAME: Record<string, string> = {
  created: "It is there now.",
  updated: "It was changed.",
  removed: "It was removed.",
  promoted: "They are an administrator now.",
  readmitted: "It was let back in.",
  broadened: "It is allowed for any reagent now.",
  reenabled: "It is in use again.",
  shared: "Who it is shared with was changed.",
  erasing: "Erasing has begun.",
  registries: "It is used from now on.",
  defaults: "Everyone here can use it from now on.",
};

/**
 * What became of a publication that was signed for, where more is so than that it was done or was not: where the version is public, and whether its
 * signature was put beside it by this call, was not, or is not known; that the registry took it down or has it no more; and, of a call made again whose first is still
 * at work or was answered nowhere it could be read, that it is not known and where to look. Nothing for an ending that left nothing public.
 */
function published({ args }: Asked, outcome: Outcome): [title: string, what: string] | undefined {
  const where = (of: Record<string, unknown>) => `${of.entry} at ${of.registry}, as ${of.digest}`;
  if (!("refusal" in outcome)) {
    const made = isObject(outcome.ok) && isObject(outcome.ok.published) ? outcome.ok.published : undefined;
    // What this call did: of a signature that stands beside the version from a call before, it says nothing.
    if (!made) return undefined;
    return made.signed === true ? ["Published, signed", `${where(made)}. Its signature is public beside it.`] : ["The version is public", `You sent no signature this time. It is ${where(made)}.`];
  }
  const { reason, message } = outcome.refusal;
  const said = `${message} It is ${where(args)}.`;
  const title = {
    signature_not_published: "Published, without its signature",
    signatures_full: "Published, without this signature",
    signature_unknown: "Published, signature not known",
    release_not_taken: "The registry took this version down",
    release_not_there: "The registry has this version no more",
  }[reason];
  if (title) return [title, said];
  const look = `Look whether ${args.registry} has ${args.entry} before you publish it again.`;
  const unknown: Record<string, string> = {
    [AT_WORK]: `Your CYFR is still publishing it. ${look}`,
    answer_lost: look,
    release_unknown: `The registry was handed it and gave no clear answer. ${look}`,
    send_uncertain: `No answer came from the registry. ${look}`,
    [DONE_ELSEWHERE]: `Another window sent it, and what became of it is said there. ${look}`,
  };
  return reason in unknown ? ["Whether this was published is not known", unknown[reason] as string] : undefined;
}

/** What became of a form: done, waiting for a signature, or closed. */
export type Filled = { state: "done" | "signing" | "closed" };

type Control = HTMLInputElement | HTMLSelectElement | HTMLTextAreaElement | HTMLButtonElement;
const field = (label: string, control: HTMLElement) => el("label", {}, el("span", {}, label), control);
/** The same, with what it holds whatever is filled in to, and what it means to leave it empty. */
const told = (label: string, control: HTMLElement, says: string) => {
  const id = `told-${++count}`;
  control.setAttribute("aria-describedby", id);
  return el("div", { class: "told" }, field(label, control), el("small", { id }, says));
};
let count = 0;
/** What each field of a credential does, for whoever does not know the word. */
const TELLS = {
  hosts: "CYFR sends it to these servers and to no other. *.example.com is every name under example.com.",
  paths: "CYFR sends it only to these paths and all below them: /v1 is /v1 itself and all under it, such as /v1/chat, and not /v10. Left empty, or with / among them, it goes to every path on those servers.",
  methods: "The kinds of request CYFR sends it with, and no other: GET reads, POST sends something, DELETE removes. Name one at least.",
  placement: "The one place in a request where it stands.",
  provider: "The service it is for, such as openai.com. Where a reagent names that service, the keys for it come before others that fit. Left empty, it is known only by where it goes.",
  bundled: "The service it is for. Code that names that service can ask for it by that, as for any other of the same. Left empty, code asks for it by its name.",
  scopes: "What to ask the provider to let CYFR do there, in the provider’s own words. It may allow less. Left empty, it decides.",
  client: "What everyone here connects their accounts at, such as github.com.",
  id: "What the provider calls this CYFR. It gives you this together with the secret.",
  page: "Where people are sent to sign in and to allow it. The provider names the address.",
  exchange: "The provider names this address too. The secret is sent there and nowhere else.",
};
/** What the two addresses of a client are called, and whether what was typed for one is an address over TLS, with its path. */
const [PAGE, EXCHANGE] = ["Its sign-in page", "Where it trades a code for tokens"];
const isAddress = (typed: string) => URL.canParse(typed) && /^https:\/\/[^/?#]+\//.test(typed);
/** A field for one line of text, which nothing but its person fills in. */
const line = (attributes: Record<string, string> = {}) => el("input", { autocomplete: "off", ...attributes });
/** A field for a secret: no keyboard learns it, and nothing checks how it is spelled. */
const hidden = () => line({ type: "password", required: "", autocorrect: "off", autocapitalize: "none", spellcheck: "false" });
const choice = (options: readonly Choice[]) => el("select", {}, ...apart(options).map(([value, label]) => el("option", { value }, label)));
/** Has `select` offer `options` by what each is called: none is chosen for its person, and what they chose stays while it is there. */
function offers(select: HTMLSelectElement, options: readonly Choice[]): void {
  const chosen = select.value;
  select.replaceChildren(...[["", CHOOSE] as Choice, ...options].map(([value, label]) => el("option", { value }, label)));
  select.value = options.some(([of]) => of === chosen) ? chosen : "";
}
/** A choice of one among what a home lists. */
const among = (options: readonly Choice[]) => {
  const made = el("select", { required: "" });
  offers(made, options);
  return made;
};
/** What a share is made of, as its home lists it: `wide` is what has to be narrowed before it is shared. */
interface Shareable {
  what: readonly Choice[];
  wide: readonly Choice[];
  person: readonly Choice[];
  thread: readonly Choice[];
}

/** What is said of an invitation at an address of this computer's own, before its link is made and with it. */
const LOCAL = "This address opens on this computer alone, and so does the link. Whoever runs this CYFR chooses with “cyfr access” how others reach it. Make the invitation at the address it has then.";
/** Whom an invitation's link lets in, said wherever one is made or shown. */
const ONE = "It lets in one person: whoever signs in with it first. Anyone who has the link can use it, so send it to them privately.";
/** Whether `host` is an address that only this computer answers at: `localhost` and every name under it, and the loopback addresses. */
const isOwn = (host: string): boolean => host === "localhost" || host.endsWith(".localhost") || /^127(\.\d+){3}$/.test(host) || host === "[::1]";
/** That, wherever an invitation is made or shown at such an address. */
const warned = (): HTMLElement[] => (isOwn(new URL(location.origin).hostname) ? [el("p", { class: "warning" }, LOCAL)] : []);
/** What the forms have of the page they are in. */
export interface Host {
  /** Takes the application down, so that nothing of it is there while a secret is typed. */
  alone(): void;
  /** A form is shown, now: who is signed in is read anew for it. */
  shown(): void;
  /** Writes text to the clipboard, within the press that asked for it. */
  copy(text: string): Promise<void>;
  /** Something was done here for its person that nothing was signed for: the application may show what was there before. */
  changed(): void;
}

export class Forms {
  readonly dialog = el("dialog", { class: "form", tabindex: "-1", "aria-labelledby": "form-title", "aria-describedby": "form-whose" });
  readonly #confirmations: Confirmations;
  /** Whether a card waits for its person: nothing is opened over one. */
  readonly asked: () => boolean;
  /** What became of the last thing the open form asked. */
  readonly status = el("p", { class: "status", role: "status" });
  /** What the kernel says of itself while a form is open: nothing of what the form asked. */
  readonly notice = el("div", { class: "notice", role: "status", hidden: "" });
  /** Which CYFR asks, and of which account: the kernel's own line, above whatever a form says. */
  readonly whose = el("div", { class: "whose", id: "form-whose", role: "status" });
  readonly guard: Guard;
  /** Says that something was done here that nothing was signed for. */
  readonly changed: () => void;
  /** The form that is open, and who waits to hear how it ends. What a form began is finished only while it is this one. */
  #open: { form: HTMLFormElement; resolve(filled: Filled): void; says: boolean; kept?: true } | undefined;
  /** What stands there of something that is at work, and stays until that has ended: whether it is a publication, and whether the home is out of reach. */
  #works: { publishes: boolean; lost: boolean } | undefined;

  readonly #host: Host;

  constructor(confirmations: Confirmations, asked: () => boolean, guard: Guard, host: Host) {
    [this.#confirmations, this.asked, this.guard, this.#host, this.changed] = [confirmations, asked, guard, host, () => host.changed()];
    // A browser says a form closed after the fact: by then another may be open, and this is not its end.
    // A second Escape closes a dialog whatever its page says: the word that something is at work comes straight back.
    this.dialog.addEventListener("close", () => void (this.dialog.open || (this.#works ? this.works(this.#works) : this.#keeps() ? this.dialog.showModal() : this.end())));
    // Escape closes a form before the browser says so: it is ended as it is pressed, and what it began goes no further.
    this.dialog.addEventListener("cancel", (event) => void (this.#works || this.#unread() ? event.preventDefault() : this.end()));
    trapFocus(this.dialog, () => [...this.dialog.querySelectorAll<Control>("input, select, textarea, button")].filter(({ disabled }) => !disabled));
  }

  /**
   * Whether what stands there is a word of the kernel's that only just came: one with nothing to send, within the
   * guard's time of its coming. Nothing that was begun before it could be read closes it, by whatever key: not Escape
   * that was on its way to what stood there before, and not Enter or Space on its `Close`, which waits for the guard
   * too. It may be all that is ever said of how something ended, or a token that is shown this once.
   */
  #unread(): boolean {
    const is = this.#open?.says === true && this.guard.holds;
    // A browser does not let every Escape be held back, and says that the dialog closed only later: it is the word that Escape came to that is kept then, whatever the time is by then.
    if (is && this.#open) this.#open.kept = true;
    return is;
  }

  /** Whether the dialog that a browser closed is opened again: over a word that Escape came to before it had stood, once, or one that only just came. */
  #keeps(): boolean {
    const kept = this.#open?.kept === true;
    if (this.#open) delete this.#open.kept;
    return kept || this.#unread();
  }

  /** Asks for a new secret, seals it and stores it, or for an account its person signs in to at its provider. With `entry`, for what that credential of theirs holds instead: it stays the one it is for whatever names it. Whoever opens it, the application is down before it is drawn. */
  async secret(called?: AbortSignal, entry?: string): Promise<Filled> {
    let held: Held | undefined;
    if (entry !== undefined) {
      const before = this.#open;
      const answer = await this.#confirmations.call("vault.list", { entry });
      // Another form or a card came meanwhile, or the session ended: this one is opened over neither, nor after it.
      if (called?.aborted || this.asked() || this.#open !== before) return { state: "closed" };
      const said = "ok" in answer && isObject(answer.ok) && isObject(answer.ok.entry) ? answer.ok.entry.entry : undefined;
      if (!isObject(said)) return this.ask("That cannot be replaced", ("refusal" in answer ? answer.refusal : unreadable()).message, [], undefined, called);
      held = said as Held;
    }
    this.#host.alone();
    const name = line({ required: "", maxlength: "80" });
    const kind = choice(Object.entries(KINDS).map(([of, [label]]) => [of, label]));
    const secret = hidden();
    const hosts = line({ required: "", placeholder: "api.openai.com" });
    const paths = el("textarea", { rows: "2", placeholder: "/v1", spellcheck: "false" });
    const methods = line({ required: "" });
    const placement = line({ required: "", autocapitalize: "none", spellcheck: "false" });
    const place = el("p", { role: "status" });
    const provider = line({ maxlength: "80", placeholder: "openai.com" });
    const seen = el("input", { type: "checkbox" });
    /** Whether a registry's is a publishing key: it is sent to put something there, and not to read alone. */
    const publishes = el("input", { type: "checkbox" });
    /** Which registry a publishing key is for, or that this form cannot say it. */
    const knows = el("p", { role: "status", hidden: "" });
    /** The host of the registry that goes with this home's accounts, once the home has said its registries: nothing where it has none, and null before. */
    let theirs: string | undefined | null = null;
    const reads = KINDS.registry[1] ?? "";
    const puts = `${reads}, POST, PUT`;
    const [id, page, exchange] = [line({ required: "", maxlength: "255" }), line({ required: "", type: "url", maxlength: "512" }), line({ required: "", type: "url", maxlength: "512" })];
    const scopes = line();
    const at = choice([]);
    const note = el("p");
    let bundled: { key: HTMLInputElement; value: HTMLInputElement }[] = [];
    const goes = (...under: HTMLElement[]) => [told("Hosts it may be sent to", hosts, TELLS.hosts), ...under, told("Paths, one on each line", paths, TELLS.paths), told("Methods", methods, TELLS.methods), told("Sent as, with {} for the secret", placement, TELLS.placement), place];
    const whose = () => told("Provider (optional)", provider, chosen() === "bundle" ? TELLS.bundled : TELLS.provider);
    /** One more secret of a bundle, with the name code asks for it by. Any but the first can be taken away again. */
    const another = () => {
      const [key, value] = [line({ required: "", maxlength: "64" }), hidden()];
      const one = { key, value };
      bundled.push(one);
      const away = this.guard.button("Take away", () => {
        key.value = value.value = "";
        bundled = bundled.filter((it) => it !== one);
        row.remove();
        more.disabled = false;
      }, {}, "nothing");
      const row = el("div", {}, field("Name of this secret", key), field("Secret", value), ...(bundled.length > 1 ? [away] : []));
      more.before(row);
      more.disabled = bundled.length === BUNDLED;
    };
    const more = this.guard.button("Add another", another, {}, "nothing");
    const rest = el("div");
    const chosen = () => held?.kind ?? (kind.value as keyof typeof KINDS);
    const says = () => void (note.textContent = becomes(chosen(), seen.checked));
    /** Why what is typed is no place for it in a request, or nothing. */
    const noPlace = () => (isPlaced(chosen()) ? misplaced(placementOf(placement.value), chosen()) : undefined);
    /** The place that fits what is typed so far, until its person says one: then why that is none, as they type it. */
    let isTheirs = false;
    const offer = () => {
      if (isTheirs) return void (place.textContent = noPlace() ?? "");
      const fits = placeAt(chosen(), destinationOf(hosts.value, "", "").hosts);
      [placement.value, place.textContent] = [fits.placement, fits.says];
    };
    /** Fills in the host of a publishing key where it is known and its person said none, and says which that is or where to find it. */
    const goesHome = () => {
      if (chosen() !== "registry" || held || theirs === null) return;
      const isPublishing = publishes.checked || secret.value.trim().startsWith(PUBLISHING);
      if (isPublishing && theirs !== undefined && hosts.value.trim() === "") {
        hosts.value = theirs;
        offer();
      }
      knows.hidden = !isPublishing;
      knows.textContent = !isPublishing ? "" : theirs === undefined ? "This CYFR does not know which registry the key is for. The page it was made on names the host." : `Keys made at ${this.#confirmations.accounts} are for ${theirs}.`;
    };
    const asks = () => {
      const of = chosen();
      // What is asked for no more is kept nowhere.
      for (const left of rest.querySelectorAll("input")) if (left !== hosts) left.value = "";
      [bundled, seen.checked, methods.value, isTheirs] = [[], false, KINDS[of][1] ?? "", false];
      ticks();
      offer();
      provider.required = of === "oauth_client";
      [knows.textContent, knows.hidden, theirs] = ["", true, null];
      this.status.textContent = "";
      says();
      const fields: Record<typeof of, () => HTMLElement[]> = {
        api_key: () => [field("Secret", secret), ...goes(), whose(), el("label", { class: "check" }, seen, el("span", {}, "Code may see it, once you allow that on a card"))],
        bundle: () => [more, whose()],
        chat: () => [field("Secret", secret), ...goes()],
        signing: () => [field("Secret", secret)],
        registry: () => [field("Secret", secret), ...goes(knows), el("label", { class: "check" }, publishes, el("span", {}, "It is a publishing key"))],
        oauth: () => [field("Provider", at), ...goes(), told("What to ask it for (scopes, with a space between)", scopes, TELLS.scopes)],
        oauth_client: () => [told("Provider", provider, TELLS.client), told("Client ID", id, TELLS.id), field("Secret", secret), told(PAGE, page, TELLS.page), told(EXCHANGE, exchange, TELLS.exchange)],
      };
      rest.replaceChildren(note, ...fields[of]());
      if (of === "bundle") another();
      if (of === "oauth" && !held) void this.#providers(at, () => chosen() === "oauth");
      if (of === "registry" && !held)
        void this.#registry().then((host) => {
          theirs = host;
          goesHome();
        });
    };
    /** The tick says what the methods say, whoever wrote them: a publishing key is one that is sent with POST and PUT. */
    const ticks = () => {
      const sent = destinationOf("", "", methods.value).methods as string[];
      publishes.checked = ["POST", "PUT"].every((method) => sent.includes(method));
    };
    const shows = (to: Destination) => void ([hosts.value, paths.value, methods.value] = [byWords.shown(to.hosts), byLines.shown(to.paths), byWords.shown(to.methods)], ticks());
    /** Has the form say what is so of a credential that is there: all of it but what it holds. */
    const opens = ({ destination, placement: there, client, ...its }: Held) => {
      [name.value, provider.value, seen.checked] = [its.name, its.provider ?? "", its.disclosable];
      if (destination) shows(destination);
      [id.value, page.value, exchange.value] = [client?.id ?? "", client?.sign_in_url ?? "", client?.exchange_url ?? ""];
      scopes.value = bySpaces.shown(its.scopes ?? []);
      at.replaceChildren(el("option", { value: provider.value }, provider.value));
      if (there) [placement.value, isTheirs] = [there, true];
      offer();
      says();
    };
    seen.addEventListener("change", says);
    publishes.addEventListener("change", () => {
      methods.value = publishes.checked ? puts : reads;
      goesHome();
    });
    secret.addEventListener("input", goesHome);
    methods.addEventListener("input", () => {
      ticks();
      goesHome();
    });
    kind.addEventListener("change", asks);
    hosts.addEventListener("input", offer);
    placement.addEventListener("input", () => {
      isTheirs = true;
      offer();
    });
    /** Where it goes, and where in a request, as it is bound: the form says it so, and what is sealed or signed is what is shown. */
    const said = () => {
      const { scheme, port } = held?.destination ?? { scheme: "https", port: 443 };
      const destination = { ...destinationOf(hosts.value, paths.value, methods.value, held?.destination), scheme, port };
      shows(destination);
      placement.value = placementOf(placement.value);
      return { destination, placement: placement.value };
    };
    /** What is in `control`, and exactly what `was` there where its person left that alone. */
    const kept = (control: HTMLInputElement, was = "") => (control.value === was ? was : control.value.trim());
    const as = held ? { entry: held.entry, revision: held.revision + 1 } : { entry: newEntry(), revision: 1 };
    const filled = this.ask(
      !held ? "Add a credential" : held.kind === "oauth" ? `Connect ${quoted(held.name)} again` : `Replace ${quoted(held.name)}`,
      held
        ? `${held.kind === "oauth" ? "It stays as it is until you have signed in." : "What it holds now is gone once this is done."} Tool servers and programs that have it go on with the new one where it may be used as they use it. The card names each. What you allowed on a card asks you again.`
        : "It is sealed here, before it leaves this page.",
      [field("Name", name), ...(held ? [] : [field("Kind", kind)]), rest],
      async (live) => {
        const of = chosen();
        const named = kept(name, held?.name);
        // Said before anything is sealed or signed. What is read here is what is sent: the form stands still until it is answered.
        const sent = isPlaced(of) ? said() : undefined;
        const wrong = sent && (misdirected(sent.destination) ?? misplaced(sent.placement, of));
        if (wrong) return { refusal: refused("invalid_argument", "destination_unread", wrong) };
        if (of === "oauth") {
          if (!at.value) return { refusal: refused("setup_required", "oauth_client_required", NO_PROVIDER) };
          const asked = bySpaces.read(scopes.value, held?.scopes);
          return this.#confirmations.call("vault.authorize", { ...as, name: named, provider: at.value, ...sent, returns: "browser", ...(asked.length > 0 ? { scopes: asked } : {}) });
        }
        const client = of === "oauth_client" ? { id: kept(id, held?.client?.id), sign_in_url: kept(page, held?.client?.sign_in_url), exchange_url: kept(exchange, held?.client?.exchange_url) } : undefined;
        const trades = client && (client.exchange_url === held?.client?.exchange_url ? held.destination : tradedAt(client.exchange_url));
        const unread = client && (["sign_in_url", "exchange_url"] as const).find((one) => !isAddress(client[one]));
        if (unread || (client && !trades)) return { refusal: refused("invalid_argument", "client_addresses_refused", unread === "sign_in_url" ? `“${PAGE}”: write the whole address, such as https://id.example.com/authorize.` : `“${EXCHANGE}”: write the whole address, such as https://id.example.com/token.`) };
        const names = bundled.map(({ key }) => key.value.trim());
        if (new Set(names).size < names.length) return { refusal: refused("invalid_argument", "fields_alike", "Give each secret of the bundle a name of its own.") };
        const document = of === "bundle" ? Object.fromEntries(bundled.map(({ value }, nth) => [names[nth], value.value])) : documentOf(of, secret.value);
        const to = trades ? { destination: trades } : (sent ?? {});
        const why = unfit(of, document);
        if (why) return { refusal: refused("invalid_argument", "secret_unfit", why) };
        const typed: Credential = { name: named, kind: of, disclosable: of === "bundle" || seen.checked, provider: kept(provider, held?.provider), ...to, ...(client ? { client } : {}) };
        const answer = await this.#confirmations.call("vault.intake", {});
        if (!live() || "refusal" in answer) return answer;
        const intake = readIntake(answer.ok);
        if (!intake) return { refusal: unreadable() };
        const args = await sealedPut(intake, typed, document, as);
        // Cancelled while it was sealed: nothing of it is sent.
        if (!live()) return answer;
        return this.#confirmations.call("vault.put", args);
      },
      called,
    );
    asks();
    if (held) opens(held);
    return filled;
  }

  /** Fills `at` with the providers an account can be connected at, while the form is open and `wanted` is so. */
  async #providers(at: HTMLSelectElement, wanted: () => boolean): Promise<void> {
    const form = this.#open;
    at.replaceChildren();
    const providers = await this.#confirmations.list("vault.providers", "providers", "provider");
    if (this.#open !== form || !wanted()) return;
    at.replaceChildren(...(providers ?? []).map(({ provider }) => el("option", { value: String(provider) }, String(provider))));
    if (!providers?.length) this.status.textContent = providers ? NO_PROVIDER : "The providers could not be read. Close this and try again.";
  }

  /** The host of the one registry its person or this home uses that is under the host of its accounts, as an account service's own is: what that service makes keys for. */
  async #registry(): Promise<string | undefined> {
    const answer = await this.#confirmations.call("registry.inspect", {});
    const said = "ok" in answer && isObject(answer.ok) && isObject(answer.ok.registries) ? answer.ok.registries : {};
    const own = Array.isArray(said.registries) ? said.registries.map((one) => (isObject(one) ? one.address : undefined)) : [];
    const everyones = isObject(said.defaults) && Array.isArray(said.defaults.registries) ? said.defaults.registries : [];
    const hosts = [...own, ...everyones].flatMap((address) => (typeof address === "string" && URL.canParse(address) ? [new URL(address).hostname] : []));
    const [host, ...others] = new Set(hosts.filter((one) => one.endsWith(`.${this.#confirmations.accounts}`)));
    return others.length === 0 ? host : undefined;
  }

  /** What can be shared, who is here and which threads its person sits in, each by what it is called now, or nothing where not all of it was read. */
  async #shareable(): Promise<Shareable | undefined> {
    const calls = this.#confirmations;
    const [entries, own, everyone, threads] = await Promise.all([
      calls.list("vault.list", "entries", "entry"),
      calls.call("athanor.get", {}),
      calls.list("shared_thread.everyone", "everyone", "person", "people"),
      calls.list("shared_thread.list", "threads", "thread"),
    ]);
    const mine = "ok" in own && isObject(own.ok) && isObject(own.ok.athanor) ? own.ok.athanor.person : undefined;
    if (!entries || !everyone || !threads || typeof mine !== "string") return undefined;
    const names: Names = new Map(everyone.map(({ person, name }) => [String(person), typeof name === "string" ? name : undefined]));
    const name = (person: string) => calledHere(person, names, mine);
    // The home says of each whether it can be shared. One that has to be narrowed first is shown with that, and is no choice.
    const lent = entries.filter(({ shareable }) => shareable !== undefined);
    const called = new Map(lendable(lent.map(({ entry, name }) => [String(entry), String(name)])));
    const offered = lent.map(({ entry, hosts }): Choice => [String(entry), `${called.get(String(entry))}, sent to ${(hosts as string[]).join(", ")}`]);
    const isWide = (of: string) => entries.some(({ entry, shareable }) => entry === of && shareable !== "now");
    return {
      what: offered.filter(([of]) => !isWide(of)),
      wide: offered.filter(([of]) => isWide(of)),
      person: apart([...names.keys()].filter((person) => person !== mine).map((person): Choice => [person, name(person)]).sort(([, one], [, other]) => one.localeCompare(other)), [CHOOSE]),
      thread: sharedThreads(threads as unknown as Sits[], name),
    };
  }

  /**
   * Asks which credential to share and who may use it: one person, a shared
   * thread's members, or everyone here. Each is chosen by what it is called.
   * All of it is read once more as the form is sent: where what was chosen is
   * gone, or is called something else by now, nothing is sent, and its person
   * looks again. It is read as it is called: whoever sits in a thread and is not
   * named may be another, and the home's own card is signed for all who do.
   */
  async share(called?: AbortSignal): Promise<Filled> {
    const before = this.#open;
    let held = await this.#shareable();
    // Another form or a card came meanwhile, or the session ended: this one is opened over neither, nor after it.
    if (called?.aborted || this.asked() || this.#open !== before) return { state: "closed" };
    if (!held) return this.ask("Share", "What you have and who is here could not be read. Close this and try again.", [], undefined, called);
    const narrowed = ({ wide }: Shareable) => wide.map(([, words]) => el("li", {}, words));
    if (held.what.length === 0) return this.ask("Share", held.wide.length > 0 ? `Nothing you have can be shared as it is. ${NARROW}` : NOTHING, held.wide.length > 0 ? [el("ul", {}, ...narrowed(held))] : [], undefined, called);
    const [what, person, thread] = [among(held.what), among(held.person), among(held.thread)];
    const audience = choice([["person", "One person"], ["thread", "The members of a shared thread"], ["everyone", "Everyone in this CYFR"]]);
    const [who, wide] = [el("div"), el("div")];
    const chosen = () => {
      const of = audience.value;
      this.status.textContent = "";
      if (of === "person") who.replaceChildren(held?.person.length ? field("Who", person) : el("p", {}, "Nobody else is here yet."));
      else if (of === "thread") who.replaceChildren(...(held?.thread.length ? [field("Which thread", thread), el("p", {}, "Everybody who sits there can use it, named here or not, and so can whoever joins a group later. They read the same of it then.")] : [el("p", {}, "You sit in no shared thread.")]));
      else who.replaceChildren();
    };
    const shows = (now: Shareable) => {
      for (const [select, options] of [[what, now.what], [person, now.person], [thread, now.thread]] as const) offers(select, options);
      wide.replaceChildren(...(now.wide.length > 0 ? [el("p", {}, `Not to be shared as they are. ${NARROW}`), el("ul", {}, ...narrowed(now))] : []));
      chosen();
    };
    audience.addEventListener("change", chosen);
    shows(held);
    const missing = (message: string): Outcome => ({ refusal: refused("invalid_argument", "missing", message) });
    return this.ask(
      "Share",
      "They can use it, and read that it is yours, what you call it, what kind it is and the hosts it goes to, also when you change them. They never see what it holds. You can end the share at any time.",
      [field("What", what), field("With", audience), who, wide],
      async (live) => {
        const of = audience.value;
        const to = of === "person" ? person : of === "thread" ? thread : undefined;
        // Where nobody is there to choose, the form has no field that asks for one.
        if (to && !to.value) return missing("Choose who to share it with first.");
        const words = ({ what: whats, person, thread }: Shareable) => [whats.find(([one]) => one === what.value)?.[1], to && (of === "person" ? person : thread).find(([one]) => one === to.value)?.[1]];
        const [was, now] = [words(held as Shareable), await this.#shareable()];
        if (!live()) return missing("Nothing was sent.");
        if (!now) return missing("What you have and who is here could not be read again. Nothing was sent. Try again.");
        const is = words(now);
        held = now;
        shows(now);
        if (is[0] === undefined || (to && is[1] === undefined)) return missing("What you chose is not there any more. Nothing was sent. Choose again.");
        if (is[0] !== was[0] || is[1] !== was[1]) return missing("What you chose is called something else by now. Nothing was sent. Look at it again, and then continue.");
        return this.#confirmations.call("share.create", { subject: what.value, audience: to === undefined ? { everyone: {} } : of === "thread" ? { thread: to.value } : { person: to.value } });
      },
      called,
    );
  }

  /** Asks which chat to pair with which bot, of those whose token its person stored, or what to call a script or an app of theirs that needs none. */
  async pair(called?: AbortSignal): Promise<Filled> {
    const before = this.#open;
    const entries = await this.#confirmations.list("vault.list", "entries", "entry");
    // Another form or a card came meanwhile, or the session ended: this one is opened over neither, nor after it.
    if (!entries || called?.aborted || this.asked() || this.#open !== before) return { state: "closed" };
    const live = (of: Credential["kind"]) => choice(entries.filter(({ kind, state }) => kind === of && state === "live").map(({ entry, name }) => [String(entry), String(name)]));
    const platform = choice([...Object.entries(CHATS).map(([app, [name]]): [string, string] => [app, name]), [OWN, "A script or app of your own"]]);
    const [bot, name, needs] = [live("chat"), el("input", { required: "", maxlength: "80", autocomplete: "off" }), el("div")];
    /** The other credential the chosen app needs, as `channel.pair` takes it. */
    let beside = (): Record<string, string> => ({});
    const chosen = () => {
      // What was said of the one chosen before is not of this one.
      this.status.textContent = "";
      const [, , [arg, label, kind] = []] = CHATS[platform.value] ?? [];
      const held = kind && live(kind);
      beside = () => (arg && held?.value ? { [arg]: held.value } : {});
      if (platform.value === OWN) needs.replaceChildren(field("Name", name), el("p", {}, LETS));
      else needs.replaceChildren(...(bot.value ? [field("Bot", bot), ...(label && held ? [field(label, held)] : [])] : []), el("p", {}, stored(platform.value)));
    };
    platform.addEventListener("change", chosen);
    chosen();
    return this.ask(
      "Pair a chat",
      "Whoever sends the code to your bot, or holds the token of your script, can talk to your Aqua as you.",
      [field("Chat app", platform), needs],
      async () => {
        if (platform.value === OWN) return this.#confirmations.call("channel.create", { label: name.value.trim() });
        if (!bot.value) return { refusal: refused("setup_required", "bot_required", stored(platform.value)) };
        return this.#confirmations.call("channel.pair", { platform: platform.value, bot: bot.value, ...beside() });
      },
      called,
    );
  }

  /** Says which CYFR this is. A browser's page is of one, and another is at its own address. */
  home(called?: AbortSignal): Promise<Filled> {
    return this.ask("This CYFR", `${location.origin}. Another of yours is at its own address.`, [], undefined, called);
  }

  /**
   * Says that what was signed for is being done, until it is said how it ended or it is at rest (`rests`). Its person
   * closes it by nothing: what they went on to meanwhile would be in the way of how it ended, or have a card over it.
   * While the home is out of reach it says that, as the bar does, and not that anything is done.
   */
  works(is: { publishes: boolean; lost: boolean }): void {
    this.end("closed", false);
    this.#works = is;
    this.dialog.setAttribute("aria-busy", "true");
    const title = is.lost ? RECONNECTS : "Your CYFR is doing what you signed for";
    this.dialog.replaceChildren(this.whose, el("h2", { id: "form-title" }, title), el("p", {}, "How it ended is said here."), ...(is.publishes && !is.lost ? [el("p", {}, "Publishing can take a few minutes. Leave this tab open: you can go on in another.")] : []), this.notice);
    if (!this.dialog.open) this.dialog.showModal();
    this.#host.shown();
  }

  /** What was signed for is at work no longer, and nothing is said of how it ended. */
  rests(): void {
    if (this.#works) this.end();
  }

  /** Says what became of a call that was made again once its card was signed, unless another card is asked for it: what it gave where it gives something to pass on, how a publication ended (`published`), and otherwise what its answer says became of what its card was called (`signed`). Of an answer it knows no word for, it says nothing. */
  done(asked: Asked | undefined, outcome: Outcome, signed?: string): void {
    // Another card is asked for it, which says that something changed since.
    const card = cardOf(outcome);
    if (card !== undefined && this.#confirmations.holds(card)) return;
    const release = asked?.op === "entry.publish" ? published(asked, outcome) : undefined;
    if (release) return void this.ask(...release, []);
    if ("refusal" in outcome) {
      // One whose answer was lost may be done. It is not asked for twice: its person starts another. A pairing takes the place of the one that waits, and a token is one more, beside one that nobody holds.
      const isLost = outcome.refusal.class === "uncertain";
      const first = isLost && asked?.op === "channel.create" ? [el("p", {}, `${asked.args.label} may stand in Settings → Chats already, with a token that nobody was shown. If it does, end it there before you start again.`)] : [];
      const anew = { "channel.create": () => void this.pair(), "channel.pair": () => void this.pair(), "vault.authorize": () => void this.secret(undefined, asked?.args.revision === 1 ? undefined : String(asked?.args.entry)) }[asked?.op ?? ""];
      // What became of it elsewhere is said as it is, and nothing beside it says that it was not done.
      if (outcome.refusal.reason === OVER || outcome.refusal.reason === DONE_ELSEWHERE) return void this.ask(outcome.refusal.message, "", []);
      // Nor is one that is still at work: whoever does it again would have it twice.
      if (outcome.refusal.reason === AT_WORK) return void this.ask("Your CYFR is still doing this", "How it ends is not said here. In a moment, open the page again and look whether it is there, before you do it again.", []);
      return void this.ask(isLost ? "That may have been done" : "That was not done", outcome.refusal.message, first, undefined, undefined, isLost && anew ? ["Start again", anew] : undefined);
    }
    const [given = {}] = isObject(outcome.ok) ? Object.values(outcome.ok).filter(isObject) : [];
    if (asked?.op === "vault.authorize") {
      const url = String(given.url);
      if (!URL.canParse(url) || new URL(url).protocol !== "https:") return this.done(asked, { refusal: unreadable() });
      return void this.ask(`Sign in at ${asked.args.provider}`, `Allow there what you asked for, at ${new URL(url).host}. You come back here after it.`, [], undefined, undefined, ["Continue", () => this.#confirmations.visit(url)]);
    }
    if (asked?.op === "invitation.create" && typeof given.code === "string") return this.#invited(given.code, given.expires_at);
    const said: Record<string, [title: string, what: unknown]> = {
      "vault.put": ["Stored", asked?.args.name],
      "share.create": ["Shared", "It can be used from now on. What you share is listed in Settings under Shares, and you can end it there."],
      "channel.pair": ["Send this code to your bot", given.code],
      "channel.create": [`Give this token to ${asked?.args.label}. It is shown once`, given.token],
    };
    const [became] = isObject(outcome.ok) ? Object.keys(outcome.ok) : [];
    const [title, what] = said[asked?.op ?? ""] ?? [signed, asked?.op === "toolserver.create" ? SERVED : BECAME[became ?? ""]];
    // An app that posts what is written to it asks where to, and for a word that is said here and never again.
    const { channel, verify_token: word, token } = given;
    const posts = word
      ? [
          el("p", {}, "First give the chat app these two. They are shown once."),
          el("dl", {}, el("dt", {}, "Address"), el("dd", {}, `${location.origin}/chat/${asked?.args.platform}/${channel}`), el("dt", {}, "Verify token"), el("dd", {}, String(word))),
        ]
      : token
        ? [
            el("p", {}, LETS),
            el("p", {}, "What it writes, and your Aqua's answer, stand in your Daily thread of today. CYFR's README has a script that asks and hears the answer, under “A script of yours”."),
            el("dl", {}, el("dt", {}, "Writes to"), el("dd", {}, `${location.origin}/api/v2/call/message.send`), el("dt", {}, "Hears at"), el("dd", {}, `${location.origin.replace("http", "ws")}/sync`)),
          ]
        : [];
    if (title && what) void this.ask(title, String(what), posts, undefined, undefined, token ? this.#copies(String(token)) : undefined);
  }

  /** The key that copies `text`, which its page shows this once, as what there is to do after that. What was copied is said of the page it was pressed on: another that is open by then is told nothing of it. */
  #copies(text: string): [label: string, go: () => void] {
    return ["Copy", () => {
      const form = this.#open?.form;
      const says = (said: string) => void (form !== undefined && this.#open?.form === form && (this.status.textContent = said));
      void this.#host.copy(text).then(() => says("Copied."), () => says("This browser did not let that be copied. Select it and copy it."));
    }];
  }

  /** Shows an invitation's link, once: with what limits it, and a key that copies it. */
  #invited(code: string, until: unknown): void {
    const link = `${location.origin}/invite#${code}`;
    const day = Number.isSafeInteger(until) ? ` It works until ${new Date(until as number).toLocaleDateString("en-GB", { day: "numeric", month: "long", year: "numeric" })}.` : "";
    void this.ask("Send them this link", "It is shown once.", [el("p", { class: "link" }, link), el("p", {}, `${ONE}${day}`), ...warned()], undefined, undefined, this.#copies(link));
  }

  /** Asks who an invitation is for, and says its link once. */
  async invite(): Promise<void> {
    const label = el("input", { required: "", maxlength: "80", autocomplete: "off" });
    let invited: Outcome | undefined;
    const send = async () => {
      invited = await this.#confirmations.call("invitation.create", { label: label.value.trim() });
      // It is there though its form was closed before the home had said so.
      if (!("refusal" in invited)) this.changed();
      return invited;
    };
    const { state } = await this.ask("Invite someone", `You get a link to send them. ${ONE}`, [field("Who it is for", label), ...warned()], send);
    if (state === "done" && invited) this.done({ op: "invitation.create", args: {}, idem: "" }, invited);
  }

  /** Shows a page of the kernel's own with `fields` in it, which `submit` sends where there is anything to send, and resolves to how it ended. `next` is what there is to do after it. Where whoever asked for it calls it off (`called`), it closes. */
  ask(title: string, sentence: string, fields: HTMLElement[], submit?: (live: () => boolean) => Promise<Outcome>, called?: AbortSignal, next?: [label: string, go: () => void]): Promise<Filled> {
    this.end("closed", false);
    this.status.textContent = "";
    const live = () => this.#open?.form === form && this.dialog.open;
    called?.addEventListener("abort", () => void (live() && this.end()));
    // A page with nothing to send is only read, and its one key has the focus as it comes: a key that was pressed at what stood there before closes it no more than Escape does.
    const close = this.guard.button(submit ? "Cancel" : "Close", () => void (live() && this.end()), { class: "safe" }, submit ? "nothing" : "guard");
    const send = el("button", { type: "submit", class: "approve" }, "Continue");
    const more = next ? [this.guard.button(...next, { class: "approve" }, "nothing")] : submit && fields.length > 0 ? [send] : [];
    const form = el("form", { method: "dialog" }, ...fields, this.status, el("div", { class: "answers" }, close, ...more));
    // A browser sends no form here: not for Enter that takes a word in a field, and not for anything else.
    form.addEventListener("submit", (event) => event.preventDefault());
    // A form is sent by a press of its key, or of Enter in one of its fields, where all it asks for is filled in, and by nothing else.
    this.guard.on(send, (event) => {
      event.preventDefault();
      if (!submit || send.disabled || !form.reportValidity()) return;
      // What is sent is what was there as it was sent: nothing is changed until it is answered, and only Cancel is pressed.
      const held = [...form.querySelectorAll<Control>("input, select, textarea, button")].filter((it) => it !== close && !it.disabled);
      for (const it of held) it.disabled = true;
      void submit(live).catch((): Outcome => ({ refusal: refused("internal", "not_done", "That could not be done here. Nothing was sent.") })).then((outcome) => {
        // Its answer is this form's alone: one that was closed since hears nothing of it, and neither does the next.
        if (!live()) return;
        for (const it of held) it.disabled = false;
        if (!("refusal" in outcome)) return this.end("done");
        if (outcome.refusal.class === "confirmation_required") return this.end("signing");
        // Its card is there all the same, and was the end of what was typed for it.
        if (outcome.refusal.reason === NOT_KEPT) for (const it of form.querySelectorAll("input")) if (it.getAttribute("type") === "password") it.value = "";
        this.status.textContent = outcome.refusal.message;
      });
    }, "all", form);
    this.dialog.replaceChildren(this.whose, el("h2", { id: "form-title" }, title), ...(sentence ? [el("p", {}, sentence)] : []), form, this.notice);
    if (!this.dialog.open) this.dialog.showModal();
    this.#host.shown();
    // Where there is nothing to fill in, a key that was on its way presses nothing but this. It is not scrolled to: the form is read from its beginning.
    if (!submit) close.focus({ preventScroll: true });
    // A dialog that stood open gives the focus to nothing as what was in it goes: what is asked now has it, as where it opens.
    else if (!form.contains(document.activeElement)) (form.querySelectorAll<Control>("input, select, textarea")[0] ?? close).focus({ preventScroll: true });
    return new Promise((resolve) => void (this.#open = { form, resolve, says: !submit }));
  }

  /** Ends the open form: whoever waits is told how, and what was typed is in no field any more, shown or not. */
  end(state: Filled["state"] = "closed", shut = true): void {
    // Whatever it covered is bare, or it is another's place now.
    this.guard.arm();
    this.#open?.resolve({ state });
    this.#open = undefined;
    this.#works = undefined;
    this.dialog.removeAttribute("aria-busy");
    for (const field of this.dialog.querySelectorAll<HTMLInputElement | HTMLTextAreaElement>("input, textarea")) field.value = "";
    this.dialog.replaceChildren();
    if (shut && this.dialog.open) this.dialog.close();
  }
}
