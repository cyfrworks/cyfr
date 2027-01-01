// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The window that sets a program up for a person's Aqua, in two steps: it is
// installed, and its person signs in to it in its own way. It may be closed
// at any time. What goes on then goes on, and whoever comes back finds it as
// it is by then.

import { type Child, button, el, focuses } from "./dom.ts";
import type { Program } from "./gen/program.ts";
import { type Keyed, keyed } from "./keyed.ts";
import { type Known, knownOf } from "./known.ts";
import { type Ground, type Page, turns } from "./parts.ts";
import { type Watched, watched } from "./session.ts";
import { uses } from "./settings/aqua.ts";
import { addsKnown, isAquas, isReady, says, standingsOf, stepOf, thereOf, titleOf } from "./standing.ts";
import { sizeIn } from "./terminal.ts";

/** What is set up, among the programs that are there: one that CYFR knows and that is not there yet, or one that is. */
export type Sets = ({ known: Known } | { program: Program }) & { beside: readonly Program[] };
/** What the page does that a window is opened on. */
export interface Opener {
  /** The step that is begun as the window opens, where its person pressed for that. */
  begins?: "install" | "sign_in" | undefined;
  /** Reads anew what the page shows of the programs and the Aqua. */
  changed(): unknown;
  /** Brings its person to where a key is added. */
  keys(): unknown;
  /** Where the page goes on with what is called `title`, for whoever closed the window and finds what opened it gone. */
  at(title: string): HTMLElement | undefined;
}

/** One step: its number, which becomes a mark once it is done, what it is, how it stands, and what there is to do. */
function step(nth: number, title: string, about: string) {
  const mark = el("span", { class: "step-mark", "aria-hidden": "true" }, String(nth));
  const stands = el("span", { class: "quiet", role: "status" });
  const trouble = el("p", { class: "row-trouble", role: "alert" });
  const acts = el("div", { class: "acts" });
  // While it goes on by itself the keyboard is at it: the next thing to do comes after it.
  const element = el("li", { class: "step", tabindex: "-1" }, mark, el("div", { class: "step-body" }, el("div", { class: "step-head" }, el("h3", {}, title), stands), el("p", { class: "quiet" }, about), trouble, acts));
  return {
    element,
    /** Whether it is the one to do now, or that goes on. */
    get isNext() {
      return element.getAttribute("data-stands") === "now";
    },
    /** Has it be as it is now. What was there already stays, with whatever is pointed at in it. */
    draws(is: "done" | "now" | "later", word: string, why: string, pressed: HTMLButtonElement | undefined): void {
      element.setAttribute("data-stands", is);
      const sign = is === "done" ? "✓" : String(nth);
      if (mark.textContent !== sign) mark.textContent = sign;
      if (stands.textContent !== word) stands.textContent = word;
      if (trouble.textContent !== why) trouble.textContent = why;
      const [there] = acts.children;
      if (there === pressed) return;
      const isAt = there !== undefined && document.activeElement === there;
      acts.replaceChildren(...(pressed ? [pressed] : []));
      if (isAt) focuses(pressed);
    },
  };
}

/** A window that is open. */
export interface Open {
  closes(): void;
  /** The programs that are there are these by now: one that was added or changed elsewhere since is the one that is set up. */
  sees(programs: readonly Program[]): void;
}

/** Opens the window over `page`. It is gone with the page, or once it was closed. */
export function setsUp(ground: Ground, page: Page, of: Sets, { begins, changed, keys, at: goesTo }: Opener): Open {
  const { kernel } = ground;
  const standings = standingsOf(kernel);
  /** It as it is there, once it is. */
  let program = "program" in of ? of.program : undefined;
  const known = "known" in of ? of.known : knownOf(of.program.command);
  const title = program ? titleOf(program, of.beside) : (known?.title ?? "");
  const isFree = known?.isFree === true;
  /** What the person's Aqua uses, as far as that is known once it was read. */
  let aqua: Keyed | undefined;
  let isAquaRead = false;
  /** What is done by itself now, and what stood in the way of the last press. */
  let [doing, trouble]: [doing: "adding" | "opening" | "using" | undefined, trouble: string] = [undefined, ""];
  let isOpen = true;
  const say = (sentence: string) => {
    trouble = sentence;
    draws();
  };
  const readsAqua = async () => {
    aqua = await keyed(ground).catch(() => undefined);
    isAquaRead = true;
    draws();
  };

  const installs = async () => {
    say("");
    if (!program && "known" in of) {
      doing = "adding";
      draws();
      const added = await page.does(() => addsKnown(ground, of.known), undefined, say);
      doing = undefined;
      // In a browser its person signed on another page, and this one is gone: it is opened anew there.
      if (!added) return draws();
      program = added.program;
      void changed();
      // One that somebody added elsewhere may be installed by now, or signed in to.
      if (!added.isNew) await standings.again(program);
      if (!added.isNew && standings.of(program)?.state !== "missing") return;
    }
    if (program) await standings.install(program);
  };

  // ── its terminal ───────────────────────────────────────────

  const turn = turns();
  const terminal = el("div", { class: "window-body", hidden: "" });
  /** The terminal that is shown, and whether it is the one to sign in at, which is there for no longer than that. */
  let at: { shown: Watched; isToSignIn: boolean } | undefined;
  /** Puts the steps back in its place, and `ends` the session first. How the program stands is asked then, unless it `said` that since. */
  const leaves = async (ends: boolean, said = false) => {
    const was = at;
    turn();
    if (!was) return;
    if (ends && !was.shown.terminal.isOver && !(await was.shown.ends()) && isOpen) return;
    at = undefined;
    was.shown.terminal.end();
    terminal.replaceChildren();
    draws();
    if (program && !said) void standings.again(program);
  };
  const isNowhere = () => [null, document.body].includes(document.activeElement as HTMLElement | null);
  /** What of the window had the keyboard last, which a browser takes from what goes or takes no press. */
  let had: HTMLElement | undefined;
  const isGone = (one: HTMLElement) => !element.contains(one) || one.hidden || (one as HTMLButtonElement).disabled || (offer.hidden && offer.contains(one));
  /** Has the keyboard be at the next thing to do: what the window asks, or else the button of the step that is next, or that step while it goes on. */
  const goesOn = () => focuses([takes, asks, sign, again, install].find((one) => !isGone(one)) ?? [first, second].find((step) => step.isNext)?.element ?? close);
  /** A browser takes the keyboard from a button that takes no press for a while, and gives it back to nothing. */
  const stays = () => void (isOpen && isNowhere() && goesOn());
  const opens = async (isToSignIn: boolean) => {
    if (!program || doing) return;
    const of = program;
    const isMine = turn();
    doing = "opening";
    say("");
    // It is as large as there is room for it here, in the place of the steps.
    [steps.hidden, terminal.hidden] = [true, false];
    const size = sizeIn(terminal);
    draws();
    const answer = await page.does(() => kernel.call("program.session", { program: of.program, act: { open: { ...size, ...(isToSignIn && { sign_in: of.revision }) } } }), undefined, say);
    doing = undefined;
    if (answer && "opened" in answer) {
      const { session } = answer.opened;
      if (isOpen && isMine()) {
        const shown = watched(ground, page, { program: of.program, called: title, session, opened: size, over() {
          // A sign-in that is done ends by itself: its program says so, and the steps are back.
          if (at?.shown === shown && isToSignIn) void standings.again(of).then(() => void (at?.shown === shown && isReady(standings.of(of), of) && leaves(false, true)));
        } });
        at = { shown, isToSignIn };
        terminal.replaceChildren(shown.element);
        draws();
        shown.terminal.comes();
        return;
      }
      if (isToSignIn) await kernel.call("program.session", { program: of.program, act: { close: { session } } }).catch(() => undefined);
    }
    draws();
    stays();
  };

  // ── the window ─────────────────────────────────────────────

  const name = el("h2", { id: "setup-name" });
  const about = el("p", { class: "quiet" });
  const first = step(1, "Install", `CYFR installs ${title} with its maker’s own installer, in a folder of its own.`);
  const second = step(2, isFree ? "Sign in" : "Sign in with your own plan", isFree ? `${title}’s free models need no sign-in. Sign in to use a provider of your own.` : `You sign in on ${title}’s own page, so your password stays with them.`);
  const install = button("Install", () => installs());
  const sign = button("Sign in", () => opens(true));
  /** Asks how the program stands, or, where it is not there yet, any that is: that says whether one could run. */
  const again = button("Refresh", () => (program ? standings.again(program) : standings.asks(of.beside.filter(isAquas), true)));
  const question = el("p", { id: "setup-question" });
  const takes = button("Use it", async () => {
    if (!program) return;
    const { program: name } = program;
    doing = "using";
    draws();
    const isDone = await page.does(() => uses(ground, { program: { name } }), undefined, say);
    doing = undefined;
    if (isDone === false) say("Your Aqua was changed elsewhere just now. Press Use it again.");
    if (isDone) void changed();
    await readsAqua();
    stays();
  });
  const asks = button("Ask Aqua", () => {
    closes();
    ground.go({ page: "thread" });
  });
  const notNow = button("Not now", () => closes());
  const offer = el("div", { class: "window-asks", role: "group", "aria-labelledby": "setup-question", hidden: "" }, question, el("div", { class: "acts" }, takes, asks, notNow));
  const steps = el("div", { class: "window-body" }, el("ol", { class: "steps" }, first.element, second.element), offer);
  const own = button("Use its own terminal", () => opens(false), { class: "link" });
  const key = button("Use an API key instead", () => {
    closes();
    void keys();
  }, { class: "link" });
  const others = el("p", { class: "quiet" }, "Other ways: ", own, " · ", key);
  const back = button("Back to the steps", () => leaves(false));
  const close = button("", () => (at?.isToSignIn ? leaves(true) : closes()));
  const element = el("dialog", { class: "window", "aria-labelledby": "setup-name" }, el("header", {}, name, about), steps, terminal, el("footer", {}, others, back, close));

  /** Has all of it be as it is by now. */
  function draws(): void {
    if (!isOpen) return;
    const is = program && standings.of(program);
    const state = is?.state === "asking" ? (is.was ?? "asking") : is?.state;
    const next = is && program ? stepOf({ ...is, state: state ?? is.state }, program, false) : undefined;
    const isThere = is !== undefined && state !== undefined && !["asking", "installing", "install_failed", "missing", "blocked", "outdated", "no_folder", "no_answer", "unversioned"].includes(state);
    const isDone = isThere && program !== undefined && isReady({ state }, program);
    const isAsked = is?.state === "asking";

    const word = doing === "adding" ? "Waiting for you to confirm it" : !is ? "" : isThere ? (is.version ? `Version ${is.version}` : "Installed") : says(is, program as Program).word;
    install.textContent = next?.step === "update" ? "Update" : next?.says === "Install again" ? "Install again" : "Install";
    install.disabled = doing === "adding" || state === "installing" || (program !== undefined && state === "asking");
    install.classList.add("primary");
    again.disabled = isAsked;
    const asksAgain = ["no_answer", "unversioned"].includes(state ?? "");
    // Nobody signs for what could not run, or presses for it.
    const nowhere = standings.isAway ? "This CYFR can’t run programs right now. Try again in a few minutes." : "";
    const canInstall = !program || ["asking", "installing", "missing", "install_failed", "outdated"].includes(state ?? "");
    first.draws(isThere ? "done" : "now", word, isThere ? "" : trouble || nowhere || (is?.why ?? ""), isThere ? undefined : asksAgain || standings.isAway ? again : canInstall && !(state === "missing" && is?.why) ? install : undefined);

    sign.disabled = doing === "opening";
    sign.textContent = doing === "opening" ? "Opening…" : "Sign in";
    sign.classList.toggle("primary", !isDone && state !== "unknown");
    const unsure = state === "unknown" && !isFree ? `${title} can’t say whether it is signed in. Your Aqua’s first answer shows it.` : "";
    // Free models answer without it: whoever has a provider of their own may sign in, and nobody has to.
    const isSigned = isDone && (!isFree || state === "signed_in" || state === "key");
    second.draws(isSigned ? "done" : isThere && !isFree ? "now" : "later", isFree && !isSigned ? "Optional" : isThere && is && program ? (isAsked ? says(is, program).word : says({ ...is, state }, program).word) : "", isThere ? trouble || unsure : "", isThere && (!isDone || isFree) ? (state === "unsaid" ? again : sign) : undefined);

    // It is offered to the Aqua once it can answer, or nobody can tell but by asking.
    const isUsed = aqua !== undefined && "program" in aqua && aqua.program === program?.program;
    const isWell = aqua !== undefined && !isUsed && ("program" in aqua ? false : aqua.fits);
    offer.hidden = !(isThere && (isDone || state === "unknown") && isAquaRead);
    question.textContent = isUsed ? `Your Aqua uses ${title}.` : `Use ${title} for your Aqua?`;
    takes.hidden = notNow.hidden = isUsed;
    takes.disabled = doing === "using";
    asks.hidden = !isUsed;
    takes.classList.toggle("primary", !isWell);
    asks.classList.add("primary");

    const isAtTerminal = at !== undefined;
    name.textContent = at?.isToSignIn ? `Sign in to ${title}` : isAtTerminal ? `${title}’s own terminal` : `Set up ${title}`;
    about.textContent = at?.isToSignIn ? "Sign in here. Close this when you are finished." : isAtTerminal ? "It keeps running when you close this. You find it under Programs." : "You can close this and come back.";
    steps.hidden = isAtTerminal;
    terminal.hidden = !isAtTerminal;
    others.hidden = isAtTerminal;
    back.hidden = !isAtTerminal || at?.isToSignIn === true;
    own.disabled = !isThere || doing !== undefined;
    close.textContent = isAtTerminal ? "Close" : isDone || isUsed ? "Done" : "Close, finish later";

    // Whoever was at what is gone by this goes on at the next thing, once what they pressed is done. Elsewhere in the window they stay.
    if (had && doing !== "opening" && doing !== "using" && isGone(had) && (isNowhere() || document.activeElement === had)) goesOn();
  }

  element.addEventListener("focusin", ({ target }) => void (had = target as HTMLElement));
  // Escape is the program's while its terminal has the keyboard.
  element.addEventListener("cancel", (event) => void (at?.shown.element.contains(document.activeElement) && event.preventDefault()));
  const unwatched = standings.watch(draws);
  const closes = () => {
    if (!isOpen) return;
    element.close();
  };
  element.addEventListener("close", async () => {
    isOpen = false;
    unwatched();
    void leaves(at?.isToSignIn === true);
    element.remove();
    await changed();
    // The browser gives the keyboard back to what opened the window. What added the program is gone once that is there.
    if (page.element.isConnected && [null, document.body].includes(document.activeElement as HTMLElement | null)) focuses(goesTo(title));
  });
  draws();
  page.element.append(element);
  element.showModal();
  if (begins !== "sign_in") goesOn();
  void readsAqua();
  if (program) standings.asks([program]);
  if (begins === "install") void installs();
  if (begins === "sign_in") void opens(true);
  return {
    closes,
    sees(programs) {
      const now = program ? programs.find((one) => one.program === program?.program) : "known" in of && thereOf(of.known, programs);
      if (!now || now.revision === program?.revision) return;
      program = now;
      standings.asks([now]);
      draws();
    },
  };
}
