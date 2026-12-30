// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The kernel's own forms: a new secret, who to share with, and a chat to
// pair. They are pages of the kernel document, in its top layer, so what is
// typed in them is typed to the kernel alone, and is gone when one closes.
// Submitting one is an ordinary call, which the home answers with a card
// where its person has to sign.

import type { Guard } from "./cards.ts";
import type { Asked, Confirmations } from "./confirm.ts";
import { button, el, trapFocus } from "./dom.ts";
import { type Credential, destinationOf, isPlacement, placementOf, readIntake, sealedPut } from "./intake.ts";
import { type Outcome, unreadable } from "./sync.ts";
import { isObject } from "./wire/port.ts";
import { refused } from "./wire/rejection.ts";

/** The chat apps a bot may be in, and what else some need to pair with one: the credential's name in `channel.pair`, its person's word for it, and its kind. */
export const CHATS: Record<string, [name: string, beside?: [arg: string, label: string, kind: Credential["kind"]]]> = {
  telegram: ["Telegram"],
  slack: ["Slack", ["opened_with", "Connects with", "chat"]],
  discord: ["Discord"],
  whatsapp: ["WhatsApp", ["signed_with", "Signed with", "signing"]],
};

/** Where a secret goes in a request, and who reads it there. The first is filled in, but for a bot's token: each chat app reads that elsewhere. */
const PLACES: Record<Credential["kind"], [placement: string, readers: string][]> = {
  api_key: [["authorization: Bearer {}", "most services"], ["x-api-key: {}", "Anthropic"], ["x-goog-api-key: {}", "Google"], ["?key={}", "a key in the address"]],
  chat: [["/bot{}", "Telegram"], ["authorization: Bearer {}", "Slack, WhatsApp"], ["socket /d/token + authorization: Bot {}", "Discord"]],
  // What signs goes in no request.
  signing: [],
};

/** What became of a form: done, waiting for a signature, or closed. */
export type Filled = { state: "done" | "signing" | "closed" };

const field = (label: string, control: HTMLElement) => el("label", {}, el("span", {}, label), control);
const choice = (options: [value: string, label: string][]) => el("select", {}, ...options.map(([value, label]) => el("option", { value }, label)));

export class Forms {
  readonly dialog = el("dialog", { class: "form", "aria-labelledby": "form-title" });
  readonly #confirmations: Confirmations;
  /** Whether a card waits for its person: nothing is opened over one. */
  readonly asked: () => boolean;
  /** What became of the last thing the open form asked. */
  readonly status = el("p", { class: "status", role: "status" });
  readonly guard: Guard;
  /** The form that is open, and who waits to hear how it ends. What a form began is finished only while it is this one. */
  #open: { form: HTMLFormElement; resolve(filled: Filled): void } | undefined;

  constructor(confirmations: Confirmations, asked: () => boolean, guard: Guard) {
    [this.#confirmations, this.asked, this.guard] = [confirmations, asked, guard];
    // A browser says a form closed after the fact: by then another may be open, and this is not its end.
    this.dialog.addEventListener("close", () => void (this.dialog.open || this.end()));
    // Escape closes a form before the browser says so: it is ended as it is pressed, and what it began goes no further.
    this.dialog.addEventListener("cancel", () => this.end());
    trapFocus(this.dialog, () => [...this.dialog.querySelectorAll<HTMLElement>("input, select, button")]);
  }

  /** Asks for a new secret, seals it and stores it. */
  secret(called?: AbortSignal): Promise<Filled> {
    const name = el("input", { required: "", maxlength: "80", autocomplete: "off" });
    const kind = choice([["api_key", "API key"], ["chat", "Chat bot token"], ["signing", "Signing secret"]]);
    const secret = el("input", { type: "password", required: "", autocomplete: "off" });
    const hosts = el("input", { required: "", autocomplete: "off", placeholder: "api.openai.com" });
    const paths = el("input", { autocomplete: "off", placeholder: "/v1" });
    const methods = el("input", { required: "", autocomplete: "off", value: "POST" });
    const placement = el("input", { required: "", autocomplete: "off", list: "placements" });
    const places = el("datalist", { id: "placements" });
    const readers = el("p", { class: "quiet" });
    const also = el("div", {});
    const placed = [field("Sent as, with {} for the secret", placement), places, readers];
    const typedKind = () => kind.value as Credential["kind"];
    const goes = () => PLACES[typedKind()].length > 0;
    const offer = () => {
      const offered = PLACES[typedKind()];
      placement.value = typedKind() === "chat" ? "" : (offered[0]?.[0] ?? "");
      places.replaceChildren(...offered.map(([value, label]) => el("option", { value, label })));
      readers.textContent = offered.map(([value, label]) => `${value} for ${label}`).join(" · ");
      also.replaceChildren(...(goes() ? placed : []));
    };
    kind.addEventListener("change", offer);
    offer();
    return this.ask(
      "Add a credential",
      "It is sealed here, sent only over HTTPS to the addresses you name, and nobody can read it back.",
      [field("Name", name), field("Kind", kind), field("Secret", secret), field("Hosts it may be sent to", hosts), field("Paths", paths), field("Methods", methods), also],
      async (live) => {
        // Read before anything is sealed: what is typed is in no field after that.
        placement.value = placementOf(placement.value);
        if (goes() && !isPlacement(placement.value, typedKind())) return { refusal: refused("invalid_argument", "placement_unread", "Say one place for the secret under “Sent as”, as in one of the examples there. Nothing was sent.") };
        const answer = await this.#confirmations.call("vault.intake", {});
        if (!live() || "refusal" in answer) return answer;
        const intake = readIntake(answer.ok);
        if (!intake) return { refusal: unreadable() };
        // What is sealed is what is shown: the form says where it goes as it is bound.
        const destination = destinationOf(hosts.value, paths.value, methods.value);
        hosts.value = destination.hosts.join(", ");
        paths.value = destination.paths.join(", ");
        methods.value = destination.methods.join(", ");
        const typed: Credential = { name: name.value.trim(), kind: typedKind(), destination, ...(goes() ? { placement: placement.value } : {}) };
        const args = await sealedPut(intake, typed, secret.value);
        secret.value = "";
        // Cancelled while it was sealed: nothing of it is sent.
        if (!live()) return answer;
        return this.#confirmations.call("vault.put", args);
      },
      called,
    );
  }

  /** Asks what to share and who may use it: one person, a shared thread's members, or everyone here. */
  share(called?: AbortSignal): Promise<Filled> {
    const what = el("input", { required: "", maxlength: "200", autocomplete: "off" });
    const audience = choice([["person", "One person"], ["thread", "The members of a shared thread"], ["everyone", "Everyone in this CYFR"]]);
    const who = el("input", { required: "", maxlength: "200", autocomplete: "off" });
    audience.addEventListener("change", () => void (who.disabled = audience.value === "everyone"));
    return this.ask(
      "Share",
      "They can use it and never see what it holds. You can end the share at any time.",
      [field("What", what), field("With", audience), field("Who, or which thread", who)],
      () => {
        const named = who.value.trim();
        const whom = audience.value === "everyone" ? { everyone: {} } : audience.value === "thread" ? { thread: named } : { person: named };
        return this.#confirmations.call("share.create", { subject: what.value.trim(), audience: whom });
      },
      called,
    );
  }

  /** Asks which chat to pair with which bot, of those whose token its person stored. */
  async pair(called?: AbortSignal): Promise<Filled> {
    const before = this.#open;
    const entries = await this.#confirmations.list("vault.list", "entries", "entry");
    // Another form or a card came meanwhile, or the session ended: this one is opened over neither, nor after it.
    if (!entries || called?.aborted || this.asked() || this.#open !== before) return { state: "closed" };
    const live = (of: Credential["kind"]) => choice(entries.filter(({ kind, state }) => kind === of && state === "live").map(({ entry, name }) => [String(entry), String(name)]));
    const [platform, bot, also] = [choice(Object.entries(CHATS).map(([app, [name]]) => [app, name])), live("chat"), el("div")];
    /** The other credential the chosen app needs, as `channel.pair` takes it. */
    let beside = (): Record<string, string> => ({});
    platform.addEventListener("change", () => {
      const [, [arg, label, kind] = []] = CHATS[platform.value] ?? [];
      const held = kind && live(kind);
      beside = () => (arg && held?.value ? { [arg]: held.value } : {});
      also.replaceChildren(...(label && held ? [field(label, held)] : []));
    });
    return this.ask(
      "Pair a chat",
      bot.value ? "Whoever sends the code to your bot can talk to your Aqua as you." : "Add your bot's token as a credential first.",
      bot.value ? [field("Chat app", platform), field("Bot", bot), also] : [],
      () => this.#confirmations.call("channel.pair", { platform: platform.value, bot: bot.value, ...beside() }),
      called,
    );
  }

  /** Says which CYFR this is. A browser's page is of one, and another is at its own address. */
  home(called?: AbortSignal): Promise<Filled> {
    return this.ask("This CYFR", `${location.origin}. Another of yours is at its own address.`, [], undefined, called);
  }

  /** Says what became of a call that was made again once its card was signed. */
  done(asked: Asked | undefined, outcome: Outcome): void {
    if ("refusal" in outcome) {
      // A pairing whose answer was lost is not asked for twice: its person starts one again.
      const again = outcome.refusal.class === "uncertain" && asked?.op === "channel.pair";
      return void this.ask("That was not done", outcome.refusal.message, [], undefined, undefined, again ? () => void this.pair() : undefined);
    }
    const [given = {}] = isObject(outcome.ok) ? Object.values(outcome.ok).filter(isObject) : [];
    const said: Record<string, [title: string, what: unknown]> = {
      "vault.put": ["Stored", asked?.args.name],
      "share.create": ["Shared", asked?.args.subject],
      "channel.pair": ["Send this code to your bot", given.code],
      "invitation.create": ["Send them this link. It is shown once", given.code && `${location.origin}/invite#${given.code}`],
    };
    const [title, what] = said[asked?.op ?? ""] ?? [];
    // An app that posts what is written to it asks where to, and for a word that is said here and never again.
    const { channel, verify_token: word } = given;
    const posts = word
      ? [
          el("p", {}, "First give the chat app these two. They are shown once."),
          el("dl", {}, el("dt", {}, "Address"), el("dd", {}, `${location.origin}/chat/${asked?.args.platform}/${channel}`), el("dt", {}, "Verify token"), el("dd", {}, String(word))),
        ]
      : [];
    if (title && what) void this.ask(title, String(what), posts);
  }

  /** Asks who an invitation is for, and says its link once. */
  async invite(): Promise<void> {
    const label = el("input", { required: "", maxlength: "80", autocomplete: "off" });
    let invited: Outcome | undefined;
    const send = async () => (invited = await this.#confirmations.call("invitation.create", { label: label.value.trim() }));
    const { state } = await this.ask("Invite someone", "Whoever opens the link first joins this CYFR.", [field("Who it is for", label)], send);
    if (state === "done" && invited) this.done({ op: "invitation.create", args: {}, idem: "" }, invited);
  }

  /** Shows a page of the kernel's own with `fields` in it, which `submit` sends where there is anything to send, and resolves to how it ended. Where whoever asked for it calls it off (`called`), it closes. */
  ask(title: string, sentence: string, fields: HTMLElement[], submit?: (live: () => boolean) => Promise<Outcome>, called?: AbortSignal, again?: () => void): Promise<Filled> {
    this.end("closed", false);
    this.status.textContent = "";
    const live = () => this.#open?.form === form && this.dialog.open;
    called?.addEventListener("abort", () => void (live() && this.end()));
    const close = button(submit ? "Cancel" : "Close", () => void (live() && this.end()), { class: "safe" });
    const send = el("button", { type: "submit", class: "approve" }, "Continue");
    const more = again ? [button("Start again", again, { class: "approve" })] : submit && fields.length > 0 ? [send] : [];
    const form = el("form", { method: "dialog" }, ...fields, this.status, el("div", { class: "answers" }, close, ...more));
    form.addEventListener("submit", (event) => {
      event.preventDefault();
      if (!submit || send.disabled) return;
      send.disabled = true;
      void submit(live).catch((): Outcome => ({ refusal: refused("internal", "not_done", "That could not be done here. Nothing was sent.") })).then((outcome) => {
        // Its answer is this form's alone: one that was closed since hears nothing of it, and neither does the next.
        if (!live()) return;
        send.disabled = false;
        if (!("refusal" in outcome)) return this.end("done");
        if (outcome.refusal.class === "confirmation_required") return this.end("signing");
        this.status.textContent = outcome.refusal.message;
      });
    });
    this.dialog.replaceChildren(el("h2", { id: "form-title" }, title), el("p", {}, sentence), form);
    if (!this.dialog.open) this.dialog.showModal();
    // Where there is nothing to fill in, a key that was on its way presses nothing but this.
    if (!submit) close.focus();
    return new Promise((resolve) => void (this.#open = { form, resolve }));
  }

  /** Ends the open form: whoever waits is told how, and what was typed is in no field any more, shown or not. */
  end(state: Filled["state"] = "closed", shut = true): void {
    // Whatever it covered is bare, or it is another's place now.
    this.guard.arm();
    this.#open?.resolve({ state });
    this.#open = undefined;
    for (const field of this.dialog.querySelectorAll("input")) field.value = "";
    this.dialog.replaceChildren();
    if (shut && this.dialog.open) this.dialog.close();
  }
}
