// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The kernel's own forms: a new secret, who to share with, and a chat to
// pair. They are pages of the kernel document, in its top layer, so what is
// typed in them is typed to the kernel alone, and is gone when one closes.
// Submitting one is an ordinary call, which the home answers with a card
// where its person has to sign.

import { codeOf } from "../../shared/src/code.ts";
import type { Guard } from "./guard.ts";
import { type Home, readList, readWays } from "./home.ts";
import { el } from "./dom.ts";
import { type Filled, FormDialog, field, hidden, line, told } from "./form.ts";
import { type Credential, type Destination, type Held, destinationOf, documentOf, newEntry, readIntake, sealedPut, tradedAt, unfit } from "./intake.ts";
import { AT_WORK, type Asked, DONE_BEFORE, DONE_ELSEWHERE, NOT_COPIED, OVER, PUBLISHED, SHOWN_NO_MORE, type Outcome, cardOf, undone, unreadable } from "./outcome.ts";
import { isPlaced, misplaced, placeAt, placementOf } from "./placement.ts";
import { isByLink } from "../../shared/src/address.ts";
import { misdirected } from "../../shared/src/destinations.ts";
import { byLines, bySpaces, byWords } from "../../shared/src/lists.ts";
import { type Choice, type Names, type Sits, account as accountSaid, apart, called as calledHere, lendable, quoted, sharedThreads } from "../../shared/src/names.ts";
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

/** What is said of a provider where it has no address to send a browser back to. */
const NO_WAY_BACK = "A provider sends the browser back to this CYFR, which has no address that one opens. “cyfr access browser” gives it one.";
/** And of a script or a chat app, which has none to write to. */
const NO_ADDRESS = "This CYFR has no address that a script or a chat app reaches. “cyfr access browser” gives it one.";

/** What becomes of a credential of each kind at a home, as the card that is signed for it says it too. `seen` is whether code may see a key, and `at` where a browser opens the home: undefined where none does, and null until the home has said it. */
function becomes(of: keyof typeof KINDS, seen: boolean, at: string | undefined | null): string {
  switch (of) {
    case "bundle":
      return "It is for code to see. Code that you allow on a card can send it anywhere it may reach. CYFR sends it nowhere itself.";
    case "signing":
      return "CYFR compares signatures with it and sends it nowhere. Nobody can read it back.";
    case "oauth":
      return `You sign in at the provider. What it allows is used at the addresses you name. The card shows where its tokens come from.${at === undefined ? ` ${NO_WAY_BACK}` : ""}`;
    case "registry":
      return "CYFR sends it to the registry you name and nowhere else. One that only gets entries goes with GET and HEAD. A publishing key, which a registry makes for one namespace, goes with POST and PUT too: tick that below. Nobody can read it back.";
    case "oauth_client":
      return `Everyone in this CYFR connects their accounts at this provider with it. Only an administrator stores one.${at === undefined ? ` ${NO_WAY_BACK}` : at === null ? "" : ` Give the provider this address to send people back to: ${at}/auth/oauth/callback`}`;
    default:
      return seen
        ? "CYFR sends it to the addresses you name. Code that you allow on a card sees it, and can send it anywhere it may reach."
        : "CYFR sends it to the addresses you name and nowhere else. Nobody can read it back.";
  }
}

/** What every key begins with that the page of an account service made to publish with. */
const PUBLISHING = "cyfr_pt_";

/** Which way a provider's page brings its person back, as `vault.authorize` is told it. */
const RETURNS = { browser: "browser", app: "native" } as const;

const NO_PROVIDER = "This CYFR has no client at any provider yet. An administrator adds one first.";

/** The most secrets one bundle is made of. */
const BUNDLED = 16;

/** A chat app this CYFR has no bridge to, as `channel.list` calls it: its person's own script or app, which calls with a token. */
const OWN = "external";
/** What the form to share with is called, read too while it is fetched. */
export const SHARE = "Share a credential";
const NOTHING = "You have nothing to share yet. What can be shared is an API key that code may not see: store one under Credentials first.";
const NARROW = "Whoever uses one could reach everything at its address. Name a path below / for it under Credentials first, such as /v1.";
const CHOOSE = "Choose one";
/** What has to be stored to pair with a bot in the chat app `platform`, and where that is done. */
const stored = (platform: string): string => `${CHATS[platform]?.[0]} takes ${CHATS[platform]?.[1]}. Store what is missing first: in Settings, under Credentials.`;
/** What a token of one's own is let to: what any paired chat is. */
const LETS = "It writes as you, to your Aqua and in any thread you sit in, and reads what comes of that. It can stop your Aqua, and refuse whatever waits for your answer. It can allow something once only where you let it in Security.";

/** What became of a tool server that was signed for: it is asked what it offers after that, and may not answer. */
/** What is said in the place of what is shown once and was taken away as the computer was locked: that it was made, and where to end it and make another. By the operation that made it, with the key to begin again where that is a form's here. */
const TAKEN_AWAY: Readonly<Record<string, [title: (label: string) => string, what: string, again: string]>> = {
  "channel.create": [(label) => `A token for ${label} was made`, "It is shown no more. End it in Settings, under Chats, and make another.", "Make another"],
  "channel.pair": [() => "The pairing code was taken away", "Start again to get another.", "Start again"],
  "invitation.create": [(label) => `A link for ${label} was made`, "Take it back in Settings, under People, then make another.", ""],
};
const SERVED = "It is kept. Settings, under Tool servers, says whether it answers.";
/** What an answer says became of what was signed for, by the answer's own name. */
const BECAME: Record<string, string> = {
  created: "It is there now.",
  updated: "It was changed.",
  removed: "It was removed.",
  revoked: "You are signed out there.",
  revoked_others: "You are signed out everywhere else.",
  promoted: "They are an administrator now.",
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
  const title = Object.hasOwn(PUBLISHED, reason) && PUBLISHED[reason];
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

/** What is said of an invitation at an address that leads whoever opens it to their own computer, before its link is made and with it. */
const LOCAL = "The link opens for nobody you send it to. “cyfr access” gives this CYFR an address that others reach.";
/** Whom an invitation's link lets in, said wherever one is made or shown. */
const ONE = "It lets in one person: whoever signs in with it first. Anyone who has the link can use it, so send it to them privately.";
/** Who does not come in by one, said where it is made. */
const NOT_BACK = "Whoever was removed does not come back by it: press “Let back in” at their name, under People.";
/** Whether `host` leads whoever opens it to their own computer: `localhost` and every name under it, that of a private link too, and the loopback addresses. */
export const isOwn = (host: string): boolean => host === "localhost" || host.endsWith(".localhost") || /^127(\.\d+){3}$/.test(host) || host === "[::1]";
/** A time, as its reader's clock has it. */
export const timed = (at: unknown): string => new Date(Number(at)).toLocaleString(undefined, { dateStyle: "medium", timeStyle: "short" });
/** That, where an invitation is made or shown whose link leads there. */
const LEADS_HOME = (): HTMLElement => el("p", { class: "warning" }, LOCAL);
/** Where the link of an invitation opens that is no address of everybody's. */
const BY_APP = "It opens in the CYFR app. Whoever does not have that yet is told there where to get it.";
const BY_NETWORK = "It opens only for people in the Tailscale network this CYFR is in.";
/** What is said of a home that no way leads to but its own computer. */
const LOCAL_ALONE = "This CYFR is reached from its own computer alone. “cyfr access” gives it a way that others reach.";
/** What the link for a new computer does, said before it is asked for: for one's own, and for somebody else's. By the private link a new computer may ask to come in only for a while, which the home calls expecting one. */
const BY_IT = (whose: string) => `By it a new computer of ${whose} can ask to come in for ten minutes, or until one has come.`;
const OWN_LINK = `You get a link to open in the CYFR app on the new computer. ${BY_IT("yours")} You confirm it there with your passkey.`;
/** The same, to whoever the home has not told whether it has a private link: no link is promised. */
const OWN_LINK_MAYBE = `Where this CYFR has a private link, you get it here, to open in the CYFR app on the new computer. ${BY_IT("yours")} You confirm it there with your passkey.`;
const THEIR_LINK = `When someone who is let in here has a new computer, and no other one left to add it from, you do it for them. You get a link to send them. ${BY_IT("theirs")}`;
/** How one's own link gets to one's other computer. */
const TO_YOURSELF = "Send it to yourself, in a message or an e-mail, and open it on the other computer. It lets nobody in without your passkey.";
/** What that does not do, said before and with the link. */
const LETS_NOBODY_IN = "It lets nobody in by itself: they confirm with their own passkey on the new computer. While it works, their Security page says that an administrator made it.";
/** What the forms have of the page they are in. */
export interface Host {
  /** Takes the application down, so that nothing of it is there while a secret is typed. */
  alone(): void;
  /** A form is shown, now: who is signed in is read anew for it. */
  shown(): void;
  /** Writes text to the clipboard, within the press that asked for it, or says why it did not. */
  copy(text: string): Promise<Outcome>;
  /** Something was done here for its person that nothing was signed for: the application may show what was there before. */
  changed(): void;
  /** Signs its person out of their account on this computer, where the account is the app's own. */
  signOut?(): Promise<Outcome>;
  /** The desktop app's own window shows its forms, and no browser. */
  inApp?: true;
  /** Its person is done with the form that stands there, which stands until `goes`. Where there is none to hear it, a form goes by itself. */
  leaves?(): void;
}

export class Forms extends FormDialog {
  /** The home its forms are of. */
  readonly home: Home;
  /** Whether a card waits for its person: nothing is opened over one. */
  readonly asked: () => boolean;
  /** Says that something was done here that nothing was signed for. */
  readonly changed: () => void;
  /** Signs out of the account on this computer, where that is for the forms to do. */
  readonly signOut: (() => Promise<Outcome>) | undefined;
  readonly #host: Host;
  /** What is said once nothing else of the kernel's stands there: how something ended whose form was closed meanwhile. */
  readonly #late: (() => void)[] = [];
  /** How often all was over (`over`): what was asked for before that is said no more. */
  #over = 0;

  constructor(home: Home, asked: () => boolean, guard: Guard, host: Host) {
    super(guard, () => host.shown(), host.leaves?.bind(host));
    [this.home, this.asked, this.#host, this.changed, this.signOut] = [home, asked, host, () => host.changed(), host.signOut];
  }

  /**
   * Has the home change something for a form, which is `live` until its person closes it. Whoever closes it before the
   * home has answered hears how that ended, as of what they signed for: over nothing that they went on to, and not once
   * all is over (`over`). Of a good end that has no words nothing is said.
   */
  async does(op: string, args: Record<string, unknown>, live: () => boolean): Promise<Outcome> {
    const over = this.#over;
    const outcome = await this.home.call(op, args);
    if (over !== this.#over) return outcome;
    // It is done, and nobody signed for it.
    if (!("refusal" in outcome)) this.changed();
    if (!live()) {
      this.#late.push(() => this.done({ op, args, idem: "" }, outcome));
      this.frees();
    }
    return outcome;
  }

  /** Tells `says` the address at which whoever is not in the app reaches the home, or that there is none: at once where this page is at it, and where the app came by the private link once the home has said it. */
  #address(says: (at: string | undefined) => void): void {
    const { origin } = this.home;
    if (!isByLink(origin)) return says(origin);
    void readWays(this.home).then((ways) => says(ways?.browser ?? ways?.network));
  }

  /** What a script or a chat app is given, each by its name: a word, or what is made of the home's address. */
  #given(rows: readonly (readonly [name: string, value: string | ((at: string) => string)])[]): HTMLElement[] {
    const [list, none] = [el("dl"), el("p", { class: "warning", hidden: "" }, NO_ADDRESS)];
    const draws = (at?: string) => list.replaceChildren(...rows.flatMap(([name, value]) => (typeof value === "string" ? [el("dt", {}, name), el("dd", {}, value)] : at ? [el("dt", {}, name), el("dd", {}, value(at))] : [])));
    draws();
    this.#address((at) => {
      draws(at);
      none.hidden = at !== undefined;
    });
    return [list, none];
  }

  /** Something of the kernel's may have gone: what waited for that is said. */
  frees(): void {
    while (this.#late.length > 0 && !this.dialog.open && !this.asked()) this.#late.shift()?.();
  }

  /** The session is over, or what a host behind this page presented: the form that stands there ends, and nothing more is said here of what was asked for. */
  over(): void {
    this.#over++;
    this.#late.length = 0;
    this.end();
  }

  /** Asks for a new secret, seals it and stores it, or for an account its person signs in to at its provider. With `entry`, for what that credential of theirs holds instead: it stays the one it is for whatever names it. Whoever opens it, the application is down before it is drawn. */
  async secret(called?: AbortSignal, entry?: string): Promise<Filled> {
    let held: Held | undefined;
    if (entry !== undefined) {
      const before = this.open;
      const answer = await this.home.call("vault.list", { entry });
      // Another form or a card came meanwhile, or the session ended: this one is opened over neither, nor after it.
      if (called?.aborted || this.asked() || this.open !== before) return { state: "closed" };
      const said = "ok" in answer && isObject(answer.ok) && isObject(answer.ok.entry) ? answer.ok.entry.entry : undefined;
      if (!isObject(said)) return this.ask("That cannot be replaced", ("refusal" in answer ? answer.refusal : unreadable()).message, [], undefined, { called });
      held = said as Held;
    }
    this.#host.alone();
    const name = line({ required: "", maxlength: "80" });
    const kind = choice(Object.entries(KINDS).map(([of, [label]]) => [of, label]));
    const secret = hidden(this.#host.inApp);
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
      const [key, value] = [line({ required: "", maxlength: "64" }), hidden(this.#host.inApp)];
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
    let back: string | undefined | null = null;
    const says = () => void (note.textContent = becomes(chosen(), seen.checked, back));
    this.#address((at) => {
      back = at;
      says();
    });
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
      knows.textContent = !isPublishing ? "" : theirs === undefined ? "This CYFR does not know which registry the key is for. The page it was made on names the host." : `Keys made at ${this.home.accounts} are for ${theirs}.`;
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
          return this.does("vault.authorize", { ...as, name: named, provider: at.value, ...sent, returns: RETURNS[this.home.shownIn], ...(asked.length > 0 ? { scopes: asked } : {}) }, live);
        }
        const client = of === "oauth_client" ? { id: kept(id, held?.client?.id), sign_in_url: kept(page, held?.client?.sign_in_url), exchange_url: kept(exchange, held?.client?.exchange_url) } : undefined;
        const trades = client && (client.exchange_url === held?.client?.exchange_url ? held.destination : tradedAt(client.exchange_url));
        const unread = client && (["sign_in_url", "exchange_url"] as const).find((one) => !isAddress(client[one]));
        if (unread || (client && !trades)) return { refusal: refused("invalid_argument", "client_addresses_refused", unread === "sign_in_url" ? `${quoted(PAGE)}: write the whole address, such as https://id.example.com/authorize.` : `${quoted(EXCHANGE)}: write the whole address, such as https://id.example.com/token.`) };
        const names = bundled.map(({ key }) => key.value.trim());
        if (new Set(names).size < names.length) return { refusal: refused("invalid_argument", "fields_alike", "Give each secret of the bundle a name of its own.") };
        const document = of === "bundle" ? Object.fromEntries(bundled.map(({ value }, nth) => [names[nth], value.value])) : documentOf(of, secret.value);
        const to = trades ? { destination: trades } : (sent ?? {});
        const why = unfit(of, document);
        if (why) return { refusal: refused("invalid_argument", "secret_unfit", why) };
        const typed: Credential = { name: named, kind: of, disclosable: of === "bundle" || seen.checked, provider: kept(provider, held?.provider), ...to, ...(client ? { client } : {}) };
        const answer = await this.home.call("vault.intake", {});
        if (!live() || "refusal" in answer) return answer;
        const intake = readIntake(answer.ok);
        if (!intake) return { refusal: unreadable() };
        const args = await sealedPut(intake, typed, document, as);
        // Cancelled while it was sealed: nothing of it is sent.
        if (!live()) return answer;
        return this.does("vault.put", args, live);
      },
      { called },
    );
    asks();
    if (held) opens(held);
    return filled;
  }

  /** Fills `at` with the providers an account can be connected at, while the form is open and `wanted` is so. */
  async #providers(at: HTMLSelectElement, wanted: () => boolean): Promise<void> {
    const form = this.open;
    at.replaceChildren();
    const providers = await readList(this.home, "vault.providers", "providers", "provider");
    if (this.open !== form || !wanted()) return;
    at.replaceChildren(...(providers ?? []).map(({ provider }) => el("option", { value: String(provider) }, String(provider))));
    if (!providers?.length) this.status.textContent = providers ? NO_PROVIDER : "The providers could not be read. Close this and try again.";
  }

  /** The host of the one registry its person or this home uses that is under the host of its accounts, as an account service's own is: what that service makes keys for. */
  async #registry(): Promise<string | undefined> {
    const answer = await this.home.call("registry.inspect", {});
    const said = "ok" in answer && isObject(answer.ok) && isObject(answer.ok.registries) ? answer.ok.registries : {};
    const own = Array.isArray(said.registries) ? said.registries.map((one) => (isObject(one) ? one.address : undefined)) : [];
    const everyones = isObject(said.defaults) && Array.isArray(said.defaults.registries) ? said.defaults.registries : [];
    const hosts = [...own, ...everyones].flatMap((address) => (typeof address === "string" && URL.canParse(address) ? [new URL(address).hostname] : []));
    const [host, ...others] = new Set(hosts.filter((one) => one.endsWith(`.${this.home.accounts}`)));
    return others.length === 0 ? host : undefined;
  }

  /** What can be shared, who is here and which threads its person sits in, each by what it is called now, or nothing where not all of it was read. */
  async #shareable(): Promise<Shareable | undefined> {
    const { home } = this;
    const [entries, own, everyone, threads] = await Promise.all([
      readList(home, "vault.list", "entries", "entry"),
      home.call("athanor.get", {}),
      readList(home, "shared_thread.everyone", "everyone", "person", "people"),
      readList(home, "shared_thread.list", "threads", "thread"),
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
    const before = this.open;
    let held = await this.#shareable();
    // Another form or a card came meanwhile, or the session ended: this one is opened over neither, nor after it.
    if (called?.aborted || this.asked() || this.open !== before) return { state: "closed" };
    if (!held) return this.ask(SHARE, "What you have and who is here could not be read. Close this and try again.", [], undefined, { called });
    const narrowed = ({ wide }: Shareable) => wide.map(([, words]) => el("li", {}, words));
    if (held.what.length === 0) return this.ask(SHARE, held.wide.length > 0 ? `Nothing you have can be shared as it is. ${NARROW}` : NOTHING, held.wide.length > 0 ? [el("ul", {}, ...narrowed(held))] : [], undefined, { called });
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
      SHARE,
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
        return this.does("share.create", { subject: what.value, audience: to === undefined ? { everyone: {} } : of === "thread" ? { thread: to.value } : { person: to.value } }, live);
      },
      { called },
    );
  }

  /** Asks which chat to pair with which bot, of those whose token its person stored, or what to call a script or an app of theirs that needs none. */
  async pair(called?: AbortSignal): Promise<Filled> {
    const before = this.open;
    const entries = await readList(this.home, "vault.list", "entries", "entry");
    // Another form or a card came meanwhile, or the session ended: this one is opened over neither, nor after it.
    if (!entries || called?.aborted || this.asked() || this.open !== before) return { state: "closed" };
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
      async (live) => {
        if (platform.value === OWN) return this.does("channel.create", { label: name.value.trim() }, live);
        if (!bot.value) return { refusal: refused("setup_required", "bot_required", stored(platform.value)) };
        return this.does("channel.pair", { platform: platform.value, bot: bot.value, ...beside() }, live);
      },
      { called },
    );
  }

  /** Says what became of a call that was made again once its card was signed, unless another card is asked for it: what it gave where it gives something to pass on, how a publication ended (`published`), and otherwise what its answer says became of what its card was called (`signed`). Of an answer it knows no word for, it says nothing. Of a door that an administrator opened, `whose` it is where that is known by a name. */
  done(asked: Asked | undefined, outcome: Outcome, signed?: string, whose?: string): void {
    // Another card is asked for it, which says that something changed since.
    const card = cardOf(outcome);
    if (card !== undefined && this.home.holds(card)) return;
    const release = asked?.op === "entry.publish" ? published(asked, outcome) : undefined;
    if (release) return void this.ask(...release, []);
    if ("refusal" in outcome) {
      // One whose answer was lost may be done. It is not asked for twice: its person starts another. A pairing takes the place of the one that waits, and a token is one more, beside one that nobody holds.
      const isLost = outcome.refusal.class === "uncertain" || outcome.refusal.reason === DONE_BEFORE;
      const first = isLost && asked?.op === "channel.create" ? [el("p", {}, `${asked.args.label} may stand in Settings → Chats already, with a token that nobody was shown. If it does, end it there before you start again.`)] : [];
      const anew = { "channel.create": () => void this.pair(), "channel.pair": () => void this.pair(), "vault.authorize": () => void this.secret(undefined, asked?.args.revision === 1 ? undefined : String(asked?.args.entry)) }[asked?.op ?? ""];
      const [title, what, again] = (outcome.refusal.reason === SHOWN_NO_MORE && TAKEN_AWAY[asked?.op ?? ""]) || [];
      if (title) return void this.ask(title(quoted(String(asked?.args.label))), `${outcome.refusal.message} ${what}`, [], undefined, { next: again && anew ? [again, anew] : undefined });
      // What became of it elsewhere is said as it is, and nothing beside it says that it was not done.
      if (outcome.refusal.reason === OVER || outcome.refusal.reason === DONE_ELSEWHERE) return void this.ask(outcome.refusal.message, "", []);
      return void this.ask(...undone(outcome.refusal), first, undefined, { next: isLost && anew ? ["Start again", anew] : undefined });
    }
    const [given = {}] = isObject(outcome.ok) ? Object.values(outcome.ok).filter(isObject) : [];
    if (asked?.op === "vault.authorize") {
      const url = String(given.url);
      if (!URL.canParse(url) || new URL(url).protocol !== "https:") return this.done(asked, { refusal: unreadable() });
      return void this.ask(`Sign in at ${asked.args.provider}`, `Allow there what you asked for, at ${new URL(url).host}. You come back here after it.`, [], undefined, { next: ["Continue", () => this.home.visit(url)] });
    }
    if (asked?.op === "invitation.create" && typeof given.code === "string") return this.#invited(given.code, given.expires_at, isObject(given.links) ? given.links : {});
    if (asked?.op === "pairing.remove") return this.#removed(String(asked.args.device));
    // A door that was opened is shown with its link, also where its page was closed before the home answered: it stands open all the same.
    if ((asked?.op === "pairing.expect" || asked?.op === "door.expect") && asked.args.open === true && "expires_at" in given) {
      const { open: _, ...of } = asked.args;
      return this.#expected(asked.op, of, given, asked.op === "pairing.expect" ? undefined : (whose ?? accountSaid(String(asked.args.account), undefined)));
    }
    const said: Record<string, [title: string, what: unknown]> = {
      "vault.put": ["Stored", asked?.args.name],
      "share.create": ["Shared", "It can be used from now on. What you share is listed in Settings under Shares, and you can end it there."],
      "channel.pair": ["Send this code to your bot", given.code],
      "channel.create": [`Give this token to ${asked?.args.label}. It is shown once`, given.token],
    };
    const [became] = isObject(outcome.ok) ? Object.keys(outcome.ok) : [];
    const [title, what] = said[asked?.op ?? ""] ?? [signed, asked?.op === "toolserver.create" ? SERVED : BECAME[became ?? ""]];
    // An app that posts what is written to it asks where to, and for a word that is said here and never again.
    const { channel, verify_token: word, token, expires_at: until } = given;
    const posts = word
      ? [
          el("p", {}, "First give the chat app these two. They are shown once."),
          ...this.#given([["Address", (at) => `${at}/chat/${asked?.args.platform}/${channel}`], ["Verify token", String(word)]]),
        ]
      : token
        ? [
            el("p", {}, LETS),
            el("p", {}, "What it writes, and your Aqua's answer, stand in your Daily thread of today. CYFR's README has a script that asks and hears the answer, under “A script of yours”."),
            ...this.#given([["Writes to", (at) => `${at}/api/v2/call/message.send`], ["Hears at", (at) => `${at.replace("http", "ws")}/sync`]]),
          ]
        : asked?.op === "channel.pair" && Number.isSafeInteger(until)
          ? [el("p", {}, `It works for ten minutes, until ${new Date(until as number).toLocaleTimeString("en-GB", { hour: "2-digit", minute: "2-digit" })}.`)]
          : [];
    if (title && what) void this.ask(title, String(what), posts, undefined, { next: token ? this.#copies(String(token)) : undefined });
  }

  /** Says that the device whose key has the id `kid` is shut out here, and where else one that is lost has to be, in the order in which that helps, with the way to the first. A CYFR knows of none of its own people's other CYFRs, and of no passkey that lies there. */
  #removed(kid: string): void {
    const { accounts } = this.home;
    const steps = [
      ...(accounts ? [`At ${accounts}, under “Your devices”, remove ${codeOf(kid)} too. Then it can’t open any of your CYFRs, usually within five minutes.`] : []),
      "Sign it out of your Google or Apple account or password manager. Your passkey may be in there, and would let it in again.",
    ];
    void this.ask("That device can’t open this CYFR anymore", "Is it lost, or in other hands? Then shut it out everywhere:", [el("ol", {}, ...steps.map((step) => el("li", {}, step)))], undefined, { next: accounts ? ["Open “Your devices”", () => this.home.devices()] : undefined });
  }

  /** Has `over` happen once `ends` has come, where the page that stands there now does still, and gives what looks whether it has. It is looked at again and again, and as the window comes back: no clock of a page's goes on while the computer sleeps. */
  #lasts(ends: number, over: () => void): () => boolean {
    const form = this.open;
    const done = new AbortController();
    const looks = () => {
      const is = Date.now() >= ends;
      if (!is && this.open === form) return false;
      clearInterval(every);
      done.abort();
      if (is && this.open === form) over();
      return is;
    };
    const every = setInterval(looks, 1_000);
    // A page that nobody closes holds nothing up by waiting.
    (every as { unref?(): void }).unref?.();
    for (const back of ["focus", "visibilitychange", "pageshow"]) addEventListener(back, looks, { signal: done.signal });
    looks();
    return looks;
  }

  /** The key that copies `text`, which its page shows this once, as what there is to do after that, unless it `isOver`. What was copied is said of the page it was pressed on: another that is open by then is told nothing of it. */
  #copies(text: string, isOver = () => false): [label: string, go: () => void] {
    return ["Copy", () => {
      if (isOver()) return;
      const form = this.open;
      const says = (said: string) => void (form !== undefined && this.open === form && (this.status.textContent = said));
      void this.#host.copy(text).then((came) => says(!("refusal" in came) ? "Copied." : came.refusal.reason === NOT_COPIED ? `${came.refusal.message} Select it and copy it.` : came.refusal.message));
    }];
  }

  /** Shows a link under `title`, whole and by itself, with what `says` of it and a key that copies it, unless it `isOver`. Every link a form gives is shown so. */
  #link(title: string, sentence: string, link: string, says: readonly (HTMLElement | string)[], isOver?: () => boolean): Promise<Filled> {
    return this.ask(title, sentence, [el("p", { class: "link" }, link), ...says.map((one) => (typeof one === "string" ? el("p", {}, one) : one))], undefined, { next: this.#copies(link, isOver) });
  }

  /** Shows an invitation's link, once: with what limits it, for as long as it opens anything. Of the `links` the home has for it, it is the one that most people open: an address of everybody's, then the private link, then an address in its operator's own network. A home that has none is reached from its own computer alone. */
  #invited(code: string, until: unknown, links: Record<string, unknown>): void {
    const { browser, app, network } = links;
    const [given, where] = browser ? [browser, []] : app ? [app, [BY_APP]] : network ? [network, [BY_NETWORK]] : [undefined, isOwn(new URL(this.home.origin).hostname) ? [LEADS_HOME()] : []];
    const link = String(given ?? `${this.home.origin}/invite#${code}`);
    const ends = Number.isSafeInteger(until) ? (until as number) : undefined;
    let isOver = () => false;
    void this.#link("Send them this link", "It is shown once.", link, [ends === undefined ? ONE : `${ONE} It works until ${timed(ends)}.`, ...where], () => isOver());
    if (ends !== undefined) isOver = this.#lasts(ends, () => void this.ask("This invitation has expired", "Its link lets nobody in any more.", [], undefined, { next: ["Invite someone", () => void this.invite()] }));
  }

  /**
   * Shows the private link as the door stands open for a new computer: one's
   * own, or that of `whose` an administrator opened it for. It says until
   * when, and has the way to close the door again. A home that answers with
   * no private link has no door to open: it says where a new computer signs
   * in instead.
   */
  #expected(op: "pairing.expect" | "door.expect", args: Record<string, unknown>, given: Record<string, unknown>, whose?: string): void {
    const { app, browser, network } = isObject(given.links) ? given.links : ({} as Record<string, unknown>);
    if (typeof app !== "string") {
      // There is no link to come by: what was opened for it is closed again before that is said.
      void this.home.call(op, { ...args, open: false });
      const at = browser ?? network;
      return void this.ask("This CYFR has no private link", typeof at === "string" ? `A new computer signs in at ${at}.` : LOCAL_ALONE, []);
    }
    const ends = Number.isSafeInteger(given.expires_at) ? (given.expires_at as number) : undefined;
    const until = ends === undefined ? "for ten minutes" : `until ${new Date(ends).toLocaleTimeString(undefined, { timeStyle: "short" })}`;
    const closes = this.guard.button("Call it off", () => {
      closes.disabled = true;
      void this.callsOff(op, args, whose).then((came) => void (came && "refusal" in came && (closes.disabled = false)));
    }, {}, "guard");
    const stands = el("p", {}, `A new computer of ${whose ?? "yours"} can ask to come in by this link ${until}, or until one has come.`);
    const row = el("div", { class: "row" }, stands, closes);
    const sends = el("p", {}, TO_YOURSELF);
    void (whose === undefined
      ? this.#comes(this.#link("Open this link on the new computer", "It opens in the CYFR app there.", app, [sends, row]))
      : this.#link("Send them this link", "They open it in the CYFR app on their new computer.", app, [row, LETS_NOBODY_IN]));
    // The page has the time: once that is up it says so by itself, and there is nothing left to call off.
    if (ends !== undefined) this.#lasts(ends, () => {
      stands.textContent = "The time you allowed for this is up.";
      closes.remove();
      sends.remove();
    });
  }

  /** Says in the place of the page that was `shown` that a computer of its person's came in, by its name, for as long as that page stands. Of somebody else's computers nobody is told. */
  #comes(shown: Promise<Filled>): void {
    const form = this.open;
    const readIn = async () => (await readList(this.home, "session.list", "listed", "device", "devices"))?.filter(({ state }) => state === "admitted");
    const before = readIn();
    const following = this.home.follows("session.changes", {
      heard: async () => {
        const [were, are] = await Promise.all([before, readIn()]);
        const come = were && are?.find(({ device }) => !were.some((one) => one.device === device));
        if (come && this.open === form) void this.ask(`${quoted(String(come.name))} is in.`, "", [], undefined, { closes: "Done", callsOff: false });
      },
      lost() {},
    });
    void shown.finally(() => following.end());
  }

  /**
   * Takes back that a new computer may ask to come in by the link, and says
   * what this press took back: one's own takes back whatever anybody gave for
   * one's account, and an administrator's what administrators gave for
   * `whose`. The link itself goes on leading computers that are in, and
   * whoever has asked already still waits, so it says nothing of who else may
   * come. Where the home refuses, the page that stands says so: its person
   * has to know that it still holds.
   */
  async callsOff(op: "pairing.expect" | "door.expect" = "pairing.expect", args: Record<string, unknown> = {}, whose?: string): Promise<Outcome | undefined> {
    const form = this.open;
    const came = await this.does(op, { ...args, open: false }, () => this.open === form);
    if (this.open !== form) return undefined;
    if ("refusal" in came) return void (this.status.textContent = came.refusal.message), came;
    void this.ask("Called off", `${whose === undefined ? "What was allowed for a new computer of yours is taken back." : `What administrators allowed for a new computer of ${whose} is taken back.`} One that has asked already still waits.`, []);
    return came;
  }

  /** Has a new computer of whoever asks be expected, and shows the link to open there. Whether the home has a link is `known` where it said so: else none is promised. */
  async addComputer(known: boolean): Promise<void> {
    let came: Outcome | undefined;
    const { state } = await this.ask("Add another computer of yours", known ? OWN_LINK : OWN_LINK_MAYBE, [], async (live) => (came = await this.does("pairing.expect", { open: true }, live)), { sends: "Get a link" });
    if (state === "done" && came) this.done({ op: "pairing.expect", args: { open: true }, idem: "" }, came);
  }

  /** Asks an administrator whose new computer may knock, opens the door for that account, and shows the link to send them. */
  async expects(): Promise<void> {
    const people = await readList(this.home, "door.list", "people", "account", "people", { show: "people" });
    const known = apart((people ?? []).filter(({ admitted }) => admitted === true).map(({ account, name }) => [String(account), accountSaid(String(account), typeof name === "string" ? name : undefined)]));
    const whom = el("select", { required: "" });
    offers(whom, known);
    let came: Outcome | undefined;
    const send = async (live: () => boolean) => (came = await this.does("door.expect", { account: whom.value, open: true }, live));
    const asked = this.ask("Let someone add a new computer", `${THEIR_LINK} ${LETS_NOBODY_IN}`, [field("Whose", whom)], send, { sends: "Get a link" });
    if (!people) this.status.textContent = "The people here could not be read. Open this page again.";
    const { state } = await asked;
    if (state === "done" && came) this.done({ op: "door.expect", args: { account: whom.value, open: true }, idem: "" }, came, undefined, known.find(([account]) => account === whom.value)?.[1]);
  }

  /** Asks who an invitation is for, and says its link once. */
  async invite(): Promise<void> {
    const label = el("input", { required: "", maxlength: "80", autocomplete: "off" });
    // At an address that leads to one's own computer, the home says whether it has another.
    const warning = LEADS_HOME();
    warning.hidden = true;
    if (isOwn(new URL(this.home.origin).hostname)) void readWays(this.home, true).then((ways) => void (warning.hidden = ways !== undefined && (ways.app || ways.browser !== undefined || ways.network !== undefined)));
    let invited: Outcome | undefined;
    const send = async (live: () => boolean) => (invited = await this.does("invitation.create", { label: label.value.trim() }, live));
    const { state } = await this.ask("Invite someone", `You get a link to send them. ${ONE} ${NOT_BACK}`, [field("Who it is for", label), warning], send);
    if (state === "done" && invited) this.done({ op: "invitation.create", args: {}, idem: "" }, invited);
  }
}
