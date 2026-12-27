// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The kernel's own forms: a new secret, who to share with, and a chat to
// pair. They are pages of the kernel document, in its top layer, so what is
// typed in them is typed to the kernel alone, and is gone when one closes.
// Submitting one is an ordinary call, which the home answers with a card
// where its person has to sign.

import type { Asked, Confirmations, Heard } from "./confirm.ts";
import { el, trapFocus } from "./dom.ts";
import { type Credential, destinationOf, readIntake, sealedPut } from "./intake.ts";
import { type Outcome, refused } from "./sync.ts";
import { isObject } from "./wire/port.ts";

/** What became of a form: done, waiting for a signature, or closed. */
export type Filled = { state: "done" | "signing" | "closed" };

/** The chat apps there is a bridge to, and what each is called. */
export const PLATFORMS: Record<string, string> = { telegram: "Telegram" };

function field(label: string, control: HTMLElement): HTMLElement {
  return el("label", {}, el("span", {}, label), control);
}

function choice(options: [value: string, label: string][]): HTMLSelectElement {
  return el("select", {}, ...options.map(([value, label]) => el("option", { value }, label)));
}

export class Forms {
  readonly dialog = el("dialog", { class: "form", "aria-labelledby": "form-title" });
  readonly #confirmations: Confirmations;
  readonly #asked: () => boolean;
  /** The form that is open, and who waits to hear how it ends. What a form began is finished only while it is this one. */
  #open: { form: HTMLFormElement; resolve(filled: Filled): void } | undefined;

  /** `asked` says whether a card waits for its person: no form is opened over one. */
  constructor(confirmations: Confirmations, asked: () => boolean) {
    [this.#confirmations, this.#asked] = [confirmations, asked];
    // A browser says a form closed after the fact: by then another may be open, and this is not its end.
    this.dialog.addEventListener("close", () => void (this.dialog.open || this.#end("closed")));
    // Escape closes a form before the browser says so: it is ended as it is pressed, and what it began goes no further.
    this.dialog.addEventListener("cancel", () => this.#end("closed"));
    trapFocus(this.dialog, () => [...this.dialog.querySelectorAll<HTMLElement>("input, select, button")]);
  }

  /** The session is over: whatever was being filled in is closed. */
  clear(): void {
    this.#end("closed");
  }

  /**
   * Asks for the secret the tincture `app` calls `name`, and resolves to
   * whether one was stored: at once, or once its person signed for it on
   * another of their screens while this page stands.
   */
  async credential(name: string, app: string): Promise<boolean> {
    let raised: [card: string, heard: Heard] | undefined;
    const { state } = await this.secret({ name, app, raised: (...card) => void (raised = card) });
    if (state !== "signing" || !raised) return state === "done";
    const ended = await this.#confirmations.ended(...raised);
    const saved = ended !== undefined && !("refusal" in ended.outcome);
    // What its person has open by then is not taken from them to say so.
    if (ended && !this.dialog.open) this.done(ended.asked, ended.outcome);
    return saved;
  }

  /** Asks for a new secret, seals it and stores it. `by` is the tincture that asks for one, where one does: what it calls the secret, and who hears which card is to be signed. */
  secret(by?: { name: string; app: string; raised(card: string, heard: Heard): void }): Promise<Filled> {
    const name = el("input", { required: "", maxlength: "80", autocomplete: "off", value: by?.name ?? "" });
    const kind = choice([["api_key", "API key"], ["chat", "Chat bot token"]]);
    const secret = el("input", { type: "password", required: "", autocomplete: "off" });
    const hosts = el("input", { required: "", autocomplete: "off", placeholder: "api.openai.com" });
    const paths = el("input", { autocomplete: "off", placeholder: "/v1" });
    const methods = el("input", { required: "", autocomplete: "off", value: "POST" });
    return this.ask(
      "Add a credential",
      "It is sealed here, sent only over HTTPS to the addresses you name, and nobody can read it back.",
      [field("Name", name), field("Kind", kind), field("Secret", secret), field("Hosts it may be sent to", hosts), field("Paths", paths), field("Methods", methods)],
      async (live) => {
        const answer = await this.#confirmations.call("vault.intake", {});
        if (!live() || "refusal" in answer) return answer;
        const intake = readIntake(answer.ok);
        if (!intake) return { refusal: refused("corrupt", "unreadable_answer", "The answer could not be read.") };
        // What is sealed is what is shown: the form says the destination as it is bound.
        const destination = destinationOf(hosts.value, paths.value, methods.value);
        hosts.value = destination.hosts.join(", ");
        paths.value = destination.paths.join(", ");
        methods.value = destination.methods.join(", ");
        const typed: Credential = { name: name.value.trim(), kind: kind.value as Credential["kind"], destination };
        const args = await sealedPut(intake, typed, secret.value);
        secret.value = "";
        // Cancelled while it was sealed: nothing of it is sent.
        if (!live()) return answer;
        const { outcome, heard } = await this.#confirmations.heeding("vault.put", args);
        if ("refusal" in outcome && outcome.refusal.class === "confirmation_required") by?.raised(outcome.refusal.card, heard);
        return outcome;
      },
      undefined,
      by?.app,
    );
  }

  /** Asks what to share and who may use it: one person, a shared thread's members, or everyone here. */
  share(): Promise<Filled> {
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
    );
  }

  /** Asks which chat to pair with which bot, of those whose token its person stored. */
  async pair(): Promise<Filled> {
    const before = this.#open;
    const entries = await this.#confirmations.list("vault.list", "entries", "entry");
    // Another form or a card came meanwhile, or the session ended: this one is opened over neither, nor after it.
    if (!entries || this.#asked() || this.#open !== before) return { state: "closed" };
    const bots = entries.filter(({ kind, state }) => kind === "chat" && state === "live");
    const platform = choice(Object.entries(PLATFORMS));
    const bot = choice(bots.map(({ entry, name }) => [String(entry), String(name)]));
    return this.ask(
      "Pair a chat",
      bots.length > 0 ? "Whoever sends the code to your bot can talk to your Aqua as you." : "Add your bot's token as a credential first.",
      bots.length > 0 ? [field("Chat app", platform), field("Bot", bot)] : [],
      () => this.#confirmations.call("channel.pair", { platform: platform.value, bot: bot.value }),
    );
  }

  /** Says what became of a call that was made again once its card was signed. */
  done(asked: Asked | undefined, outcome: Outcome): void {
    if ("refusal" in outcome) {
      // A pairing whose answer was lost is not asked for twice: its person starts one again.
      const again = outcome.refusal.class === "uncertain" && asked?.op === "channel.pair";
      return void this.ask("That was not done", outcome.refusal.message, [], undefined, again ? () => void this.pair() : undefined);
    }
    const [given = {}] = isObject(outcome.ok) ? Object.values(outcome.ok).filter(isObject) : [];
    const said: Record<string, [title: string, what: unknown]> = {
      "vault.put": ["Stored", asked?.args.name],
      "share.create": ["Shared", asked?.args.subject],
      "channel.pair": ["Send this code to your bot", given.code],
      "channel.create": ["Give this token to your chat app. It is shown once", given.token],
      "invitation.create": ["Send them this link. It is shown once", given.code && `${location.origin}/invite#${given.code}`],
    };
    const [title, what] = said[asked?.op ?? ""] ?? [];
    if (title && what) void this.ask(title, String(what), []);
  }

  /** Asks who an invitation is for, or what a chat app is called, and says once what is given for it. */
  async label(op: "invitation.create" | "channel.create"): Promise<void> {
    const label = el("input", { required: "", maxlength: "80", autocomplete: "off" });
    const [title, sentence, named] =
      op === "invitation.create"
        ? ["Invite someone", "Whoever opens the link first joins this CYFR.", "Who it is for"]
        : ["Connect another chat app", "Whoever holds the token can talk to your Aqua as you. The chat app can read every message you and your Aqua send there.", "Chat app"];
    let answered: Outcome | undefined;
    const args = { label: "" };
    const { state } = await this.ask(title, sentence, [field(named, label)], async () => {
      args.label = label.value.trim();
      return (answered = await this.#confirmations.call(op, args));
    });
    if (state === "done" && answered) this.done({ op, args, idem: "" }, answered);
  }

  /** Shows a page of the kernel's own with `fields` in it, which `submit` sends where there is anything to send, and resolves to how it ended. */
  ask(title: string, sentence: string, fields: HTMLElement[], submit?: (live: () => boolean) => Promise<Outcome>, again?: () => void, app?: string): Promise<Filled> {
    this.#end("closed", false);
    const status = el("p", { class: "status", role: "status" });
    const close = el("button", { type: "button", class: "safe" }, submit ? "Cancel" : "Close");
    const send = el("button", { type: "submit", class: "approve" }, "Continue");
    const restart = el("button", { type: "button", class: "approve" }, "Start again");
    if (again) restart.addEventListener("click", again);
    const more = again ? [restart] : submit && fields.length > 0 ? [send] : [];
    const form = el("form", { method: "dialog" }, ...fields, status, el("div", { class: "answers" }, close, ...more));
    const live = () => this.#open?.form === form && this.dialog.open;
    close.addEventListener("click", () => void (live() && this.#end("closed")));
    form.addEventListener("submit", (event) => {
      event.preventDefault();
      if (!submit || send.disabled) return;
      send.disabled = true;
      const failed = (): Outcome => ({ refusal: refused("internal", "not_done", "That could not be done here. Nothing was sent.") });
      void submit(live).catch(failed).then((outcome) => {
        // Its answer is this form's alone: one that was closed since hears nothing of it, and neither does the next.
        if (!live()) return;
        send.disabled = false;
        if (!("refusal" in outcome)) return this.#end("done");
        if (outcome.refusal.class === "confirmation_required") return this.#end("signing");
        status.textContent = outcome.refusal.message;
      });
    });
    // Whoever asks is named by the kernel, over what they ask for: it is not CYFR that wants it.
    const from = app ? [el("p", { class: "from" }, `${app} asks you for this`)] : [];
    this.dialog.replaceChildren(...from, el("h2", { id: "form-title" }, title), el("p", {}, sentence), form);
    if (!this.dialog.open) this.dialog.showModal();
    // Where there is nothing to fill in, a key that was on its way presses nothing but this.
    if (!submit) close.focus();
    return new Promise((resolve) => void (this.#open = { form, resolve }));
  }

  /** Ends the open form: whoever waits is told how, and what was typed is in no field any more, shown or not. */
  #end(state: Filled["state"], shut = true): void {
    this.#open?.resolve({ state });
    this.#open = undefined;
    for (const field of this.dialog.querySelectorAll("input")) field.value = "";
    this.dialog.replaceChildren();
    if (shut && this.dialog.open) this.dialog.close();
  }
}
