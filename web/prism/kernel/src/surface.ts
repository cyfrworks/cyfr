// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The desktop app's system surface: the host says what is asked, one thing
// at a time, and this shows it in the kernel's own dialogs and hands back
// what its person chose. The host decides what is asked next and whether an
// answer counts, by its own guard: nothing here is more than a wish.

import { Asking } from "./asking.ts";
import { CardDialog } from "./card.ts";
import { el } from "./dom.ts";
import { FormDialog, field, line } from "./form.ts";
import type { Guard } from "./guard.ts";
import type { Outcome } from "./outcome.ts";
import { refused } from "./wire/rejection.ts";
import type { Failure, FromSurface, HomeRow, HostPage, Showing, Submission, ToSurface } from "./wire/surface.ts";

/** What is said while the system asks whether its person is there. */
const PRESENCE = "Your computer asks whether it is you.";
/** What is said of an answer the host did not take: something moved or came between as it was given. */
const NOT_TAKEN = () => refused("conflict", "not_taken", "Something moved as you pressed. Press it again.");
/** What a page comes to that the host shows again as it was, and says nothing of. */
const AS_IT_WAS = () => refused("conflict", "shown_again", "");

/** Why a sign-in came to nothing, and what to do about it. */
const FAILED: Record<Failure, string> = {
  not_answered: "Nothing was signed in your browser. Try again when you are ready.",
  expired: "That took longer than ten minutes. Try again.",
  not_listed: "Your account does not list this computer. Try again, and confirm in your browser that both show the same code.",
  not_trusted: "The record of your account does not hold together, so this app does not go by it. Nobody was signed in.",
  unreachable: "Your account’s record could not be read. This app goes on trying.",
  no_key: "This computer could not make or keep a key for you.",
};

/** How a home stands, in words. */
const STANDS: Record<HomeRow["state"], string> = {
  live: "connected",
  lost: "reconnecting…",
  locked: "locked, as this computer is",
  mismatch: "of another version than this app",
  signed_out: "signed out",
};

/** What each question is called, and its yes. */
const QUESTIONS = { open_link: ["Open this in your browser?", "Open"], download: ["Save this file?", "Save"] } as const;

/** What is presented now. */
interface Presented {
  token: string;
  /** What it shows, where it is a page: the same page told again keeps what was typed in it. */
  page?: string;
  /** The host has said that it takes an answer. It says so again where it held one back since. */
  armed: boolean;
  /** Hears what became of what the page sent. */
  taken?: ((outcome: Outcome) => void) | undefined;
}

/** The surface in this document. `tell` takes what the host says, `answers` hands back an answer, and `looks` is to be called again and again. */
export function surface(guard: Guard, answers: (token: string, answer: FromSurface) => void): { tell(message: ToSurface): void; looks(): void } {
  let now: Presented | undefined;
  const say = (from: Presented | undefined, answer: FromSurface) => void (from && from === now && answers(from.token, answer));
  const asked = new CardDialog({ guard, shown() {}, answered: (_card, verdict) => say(now, { t: "verdict", verdict }), later() {} });
  const form = new FormDialog(guard, () => {});
  const asking = new Asking(guard, [asked.dialog, form.dialog], () => undefined, () => {});
  document.body.append(form.dialog, asked.dialog);

  /** Something is presented from here on, under its home's line: `its` where it is what stood there already. The host's guard is not over before the host says so. */
  function begins({ token, home }: Showing, its: Partial<Presented> = {}): Presented {
    now = Object.assign(its, { token, armed: false });
    guard.awaits(true);
    // Who is signed in is the host's own to know, and stands on the line from the first.
    guard.sure(true);
    for (const { whose } of [asked, form]) {
      whose.hidden = home === null;
      whose.replaceChildren(...(home ? [el("span", {}, home.name), " ", el("span", {}, home.origin), " ", el("span", { class: "who" }, home.account)] : []));
    }
    return now;
  }

  /** Whoever sent what stands there hears what became of it. Answers whether anybody did. */
  function comes(outcome: Outcome): boolean {
    const taken = now?.taken;
    if (now) now.taken = undefined;
    taken?.(outcome);
    return taken !== undefined;
  }

  /** Nothing is presented any more. */
  function ends(): void {
    now = undefined;
    asked.shut();
    form.end("done");
  }

  /** Has the page `mine` send `submit`, and resolves to what the host says of it. */
  const sends = (mine: Presented, submit: Submission) =>
    new Promise<Outcome>((resolve) => {
      mine.taken = resolve;
      say(mine, { t: "submit", submit });
    });

  function signIn(mine: Presented, page: Extract<HostPage, { page: "sign_in" }>): void {
    const act = (act: Extract<Submission, { page: "sign_in" }>["act"]) => sends(mine, { page: "sign_in", act });
    /** Has the page close as its person closes it: a sign-in that is under way is called off, and one that is not only leaves the page. */
    const closes = (filled: ReturnType<FormDialog["ask"]>, isUnderWay: boolean) => void filled.then(({ state }) => state === "closed" && (isUnderWay ? void act({ cancel: {} }) : say(mine, { t: "closed" })));
    switch (page.step) {
      case "start":
        return closes(form.ask("Sign in to CYFR", "Your browser opens on your account’s page. Use your passkey there, and you come back here.", [], () => act({ start: {} }), { sends: "Sign in", closes: "Close" }), false);
      case "failed":
        return closes(form.ask("You are not signed in", FAILED[page.why], [], () => act({ start: {} }), { sends: "Try again", closes: "Close" }), false);
      case "waiting":
        return closes(form.ask("Go on in your browser", "Its page shows the same name and the same code as here. Go on there only if both are the same.", [el("dl", {}, el("dt", {}, "This computer"), el("dd", {}, page.name), el("dt", {}, "Code"), el("dd", { class: "code" }, page.code))], undefined, { closes: "Cancel" }), true);
      case "confirm_account":
        return closes(form.ask("Is this you?", "This app opens your CYFRs as this account, on this computer.", [el("p", { class: "account" }, page.account)], () => act({ confirm: {} }), { sends: "This is me" }), true);
    }
  }

  function homes(mine: Presented, { homes }: Extract<HostPage, { page: "homes" }>): void {
    const address = line({ required: "", autocapitalize: "none", spellcheck: "false", placeholder: "https://" });
    const rows = homes.map(({ home, name, origin, state, waiting, shown }) =>
      el("div", { class: "row" },
        el("p", {}, el("strong", {}, name), ` ${origin}, ${[STANDS[state], waiting > 0 && `${waiting} waiting for you`].filter(Boolean).join(", ")}`),
        ...(shown ? [el("span", {}, "Open now")] : [guard.button("Open", () => void sends(mine, { page: "homes", act: { show: { home } } }).then((outcome) => void ("refusal" in outcome && (form.status.textContent = outcome.refusal.message))))])));
    const filled = form.ask("Your CYFRs", homes.length > 0 ? "" : "None is here yet.", [...rows, el("h3", {}, "Add a CYFR"), field("Its address, or a link you were given to it", address)], () => sends(mine, { page: "homes", act: { add: { address: address.value.trim() } } }), { sends: "Add", closes: "Close" });
    void filled.then(({ state }) => state === "closed" && say(mine, { t: "closed" }));
  }

  function shows(showing: Showing, page: HostPage): void {
    const told = JSON.stringify(page);
    if (now?.page === told && form.open) {
      // The same page again: what was typed in it stands, all waits anew, and whoever sent it hears next what became of that.
      begins(showing, now);
      return guard.arm();
    }
    const mine = begins(showing, { page: told });
    asked.shut();
    if (page.page === "sign_in") signIn(mine, page);
    else if (page.page === "homes") homes(mine, page);
    // One there is nothing to show of stands in nobody's way: the host goes on with what waits.
    else say(mine, { t: "closed" });
  }

  return {
    looks() {
      asked.passes();
      asking.looks();
    },
    tell(message) {
      if (message.t === "card") {
        begins(message.showing);
        form.end("done");
        return asked.show(message.card, { again: false, aside: false });
      }
      if (message.t === "page") return shows(message.showing, message.page);
      if (message.t === "ask") {
        const mine = begins(message.showing);
        asked.shut();
        const [title, yes] = QUESTIONS[message.ask];
        const facts = message.facts.flatMap(({ label, value, untrusted }) => [el("dt", {}, label), el("dd", untrusted ? { class: "untrusted" } : {}, value)]);
        const answered = form.ask(title, "", [el("dl", {}, ...facts)], () => new Promise((resolve) => {
          mine.taken = resolve;
          say(mine, { t: "answer", yes: true });
        }), { sends: yes });
        return void answered.then(({ state }) => state === "closed" && say(mine, { t: "answer", yes: false }));
      }
      // What is said of a presentation that is gone is nobody's.
      if (!now || message.token !== now.token) return;
      switch (message.t) {
        case "arm":
          guard.awaits(false);
          // Said again, it was held back meanwhile: an answer that was on its way was not taken, and may be given anew.
          if (now.armed && asked.card) asked.says("");
          comes({ refusal: now.armed ? NOT_TAKEN() : AS_IT_WAS() });
          now.armed = true;
          return;
        case "wait":
          return asked.waits(PRESENCE);
        case "say":
          if (asked.card) asked.says(message.refusal.message);
          else if (!comes({ refusal: message.refusal })) form.status.textContent = message.refusal.message;
          return;
        case "close":
          // One that is replaced stands until what takes its place is here.
          if (message.why !== "replaced") ends();
      }
    },
  };
}
