// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The window that sets a program up for a person's Aqua, in two steps: it is
// installed, and its person signs in to it in its own way. It may be closed
// at any time. What goes on then goes on, and whoever comes back finds it as
// it is by then.

import { type Child, button, el, focuses } from "./dom.ts";
import type { Program } from "./gen/program.ts";
import { type Keyed, keyed } from "./keyed.ts";
import { addsKnown, isAquas, thereOf, titleOf } from "./known.ts";
import { type Ground, type Page, turns } from "./parts.ts";
import { type Watched, closes as closesSession, watched } from "./session.ts";
import { type Given, madeAqua, uses } from "./settings/aqua.ts";
import { isReady, isThere as installed, nextOf, says } from "./standing.ts";
import { AWAY } from "./standing-view.ts";
import { standingsOf } from "./standings.ts";
import { sizeIn } from "./terminal.ts";
import { type Known, knownOf } from "../../shared/src/setups.ts";

/** What is set up, among the programs that are there: one that CYFR knows and that is not there yet, or one that is. */
export type Sets = ({ known: Known } | { program: Program }) & { beside: readonly Program[] };
/** The step that is begun as the window opens. */
type Begins = "install" | "sign_in";
/** What the page does that a window is opened on. */
export interface Opener {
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
interface Open {
  closes(): void;
  /** Ends it with its page: nobody reads or looks at anything for it from then on. */
  ends(): void;
  sees(programs: readonly Program[]): void;
}

/** The window of a page: it is made only while that page stands, one at a time, and goes with it. */
export interface Setups {
  /** Opens it on what is to be set up, in the place of one that is open, at the step that its person pressed for. */
  sets(of: Sets, begins?: Begins): void;
  /** The programs that are there are these by now: one that was added or changed elsewhere since is the one that is set up. */
  sees(programs: readonly Program[]): void;
  ends(): void;
}
export function setups(ground: Ground, page: Page, on: Opener): Setups {
  let [open, isEnded]: [Open | undefined, isEnded: boolean] = [undefined, false];
  return {
    sets(of, begins) {
      if (isEnded) return;
      open?.closes();
      open = setsUp(ground, page, of, on, begins);
    },
    sees: (programs) => open?.sees(programs),
    ends() {
      isEnded = true;
      open?.ends();
    },
  };
}

function setsUp(ground: Ground, page: Page, of: Sets, { changed, keys, at: goesTo }: Opener, begins: Begins | undefined): Open {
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
  /** Who was given the role by the press here. */
  let made: Given | undefined;
  let isOpen = true;
  const say = (sentence: string) => {
    trouble = sentence;
    draws();
  };
  const readsAqua = async () => {
    // Where it cannot be read, what was known of it stands.
    const now = await keyed(ground).then((is) => ({ is }), () => undefined);
    if (now) aqua = now.is;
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
      if (!added.isNew) await standings.again([program]);
      if (!added.isNew && standings.of(program)?.state !== "missing") return;
    }
    if (program) await standings.install(program);
  };

  // ── its terminal ───────────────────────────────────────────

  const turn = turns();
  const terminal = el("div", { class: "window-body", hidden: "" });
  /** The terminal that is shown, and whether it is the one to sign in at, which is there for no longer than that. */
  let at: { shown: Watched; isToSignIn: boolean } | undefined;
  /** It is being left: whoever presses once more ends nothing twice. */
  let isLeaving = false;
  /** Puts the steps back in its place, and `ends` the session first. How the program stands is asked then, unless it `said` that since. */
  const leaves = async (ends: boolean, said = false) => {
    const was = at;
    turn();
    if (!was || isLeaving) return;
    isLeaving = true;
    draws();
    const isEnded = !ends || was.shown.terminal.isOver || (await was.shown.ends());
    isLeaving = false;
    // The window may be gone by then, and its terminal with it.
    if (at !== was) return;
    if (isEnded) {
      at = undefined;
      was.shown.terminal.end();
      terminal.replaceChildren();
      // Whoever leaves it as it runs on may have signed in there too.
      if (program && !said && !ends && !was.shown.terminal.isOver) void standings.again([program]);
    }
    draws();
    stays();
  };
  const isNowhere = () => [null, document.body].includes(document.activeElement as HTMLElement | null);
  /** What of the window had the keyboard last, which a browser takes from what goes or takes no press. */
  let had: HTMLElement | undefined;
  const isGone = (one: HTMLElement) => !element.contains(one) || one.hidden || (one as HTMLButtonElement).disabled || [offer, steps].some((part) => part.hidden && part.contains(one));
  /** Has the keyboard be at the next thing to do: what the window asks, or else the button of the step that is next, or that step while it goes on. From a terminal that is open nothing takes it. */
  const goesOn = () => at === undefined && focuses([takes, asks, sign, again, install].find((one) => !isGone(one)) ?? [first, second].find((step) => step.isNext)?.element ?? close);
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
    const answer = await page.does(() => standings.asItIs(of, ({ revision }) => kernel.call("program.session", { program: of.program, act: { open: { ...size, ...(isToSignIn && { sign_in: revision }) } } })), undefined, say);
    doing = undefined;
    if (answer && "opened" in answer) {
      const { session } = answer.opened;
      if (isOpen && isMine()) {
        const shown = watched(ground, page, { program: of.program, called: title, session, opened: size, over(asked) {
          // A sign-in that is done ends by itself: its program says so, and the steps are back.
          void asked.then(() => void (at?.shown === shown && isToSignIn && program && isReady(standings.of(program), program) && leaves(false, true)));
        } });
        at = { shown, isToSignIn };
        terminal.replaceChildren(shown.element);
        draws();
        shown.terminal.comes();
        return;
      }
      if (isToSignIn) await closesSession(ground, (run) => run().catch(() => undefined), of.program, session);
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
  const again = button("Refresh", () => standings.again(program ? [program] : of.beside.filter(isAquas)));
  const question = el("p", { id: "setup-question" });
  const takes = button("Use it", async () => {
    if (!program) return;
    const { program: name } = program;
    doing = "using";
    draws();
    const given = await page.does(() => uses(ground, { program: { name } }, title), undefined, say);
    doing = undefined;
    if (given === false) say("Your Aqua was changed elsewhere just now. Press Use it again.");
    // Whoever has the role by this press is said by name: it may be one of the crew who used the program already.
    if (given) [made] = [given.isNew ? given : undefined];
    if (given) void changed();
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
  const between = el("span", {}, " · ");
  const others = el("p", { class: "quiet" }, "Other ways: ", own, between, key);
  const back = button("Back to the steps", () => leaves(false));
  const close = button("", () => (at?.isToSignIn ? leaves(true) : closes()));
  const element = el("dialog", { class: "window", "aria-labelledby": "setup-name" }, el("header", {}, name, about), steps, terminal, el("footer", {}, others, back, close));

  /** Has all of it be as it is by now. */
  function draws(): void {
    if (!isOpen) return;
    const is = program && standings.of(program);
    const { state, came, isAsked = false } = is ?? {};
    const next = is && program ? nextOf(is, program, false) : undefined;
    const isThere = state !== undefined && installed(state);
    const isDone = isThere && program !== undefined && isReady(is, program);

    const word = doing === "adding" ? "Waiting for you to confirm it" : !is ? "" : isThere ? (is.version ? `Version ${is.version}` : "Installed") : says(is, program as Program).word;
    install.textContent = next?.act === "update" || next?.act === "install" ? next.says : "Install";
    install.disabled = doing === "adding" || state === "installing" || isAsked;
    install.classList.add("primary");
    again.disabled = isAsked;
    const asksAgain = ["no_answer", "unversioned"].includes(state ?? "");
    // Nobody signs for what could not run, or presses for it.
    const nowhere = standings.isAway ? AWAY : "";
    const canInstall = !program || next?.act === "install" || next?.act === "update" || ["asking", "installing"].includes(state ?? "");
    first.draws(isThere ? "done" : "now", word, isThere ? "" : trouble || nowhere || (came?.says ?? is?.why ?? ""), isThere ? undefined : asksAgain || standings.isAway ? again : next?.act === "sign_in" ? sign : canInstall ? install : undefined);

    sign.disabled = doing === "opening";
    sign.textContent = doing === "opening" ? "Opening…" : "Sign in";
    sign.classList.toggle("primary", !isDone && state !== "unknown");
    const unsure = state === "unknown" && !isFree && !isAsked ? `${title} can’t say whether it is signed in. Your Aqua’s first answer shows it.` : "";
    // Free models answer without it: whoever has a provider of their own may sign in, and nobody has to.
    const isSigned = isDone && (!isFree || state === "signed_in" || state === "key");
    second.draws(isSigned ? "done" : isThere && !isFree ? "now" : "later", isFree && !isSigned ? "Optional" : isThere && is && program ? says(is, program).word : "", isThere ? trouble || (came && !came.isDone ? came.says : unsure) : "", isThere && (!isDone || isFree) ? (state === "unsaid" ? again : sign) : undefined);

    // It is offered to the Aqua once it can answer, or nobody can tell but by asking.
    const isUsed = aqua !== undefined && "program" in aqua && aqua.program === program?.program;
    const isWell = aqua !== undefined && !isUsed && ("program" in aqua || "nobody" in aqua ? false : aqua.fits);
    offer.hidden = !(isThere && (isDone || state === "unknown") && isAquaRead);
    question.textContent = isUsed ? (made === undefined ? `Your Aqua uses ${title}.` : madeAqua(made.title, made)) : `Use ${title} for your Aqua?`;
    takes.hidden = notNow.hidden = isUsed;
    takes.disabled = doing === "using";
    asks.hidden = !isUsed;
    takes.classList.toggle("primary", !isWell);
    asks.classList.add("primary");

    const isAtTerminal = at !== undefined;
    name.textContent = at?.isToSignIn ? `Sign in to ${title}` : isAtTerminal ? `${title}’s own terminal` : `Set up ${title}`;
    // What its sign-in asks first is said where nothing there says which answer is whose.
    about.textContent = at?.isToSignIn ? ["Sign in here. Close this when you’re finished.", known?.signIn].filter(Boolean).join(" ") : isAtTerminal ? "It keeps running when you close this. You find it under Programs." : "You can close this and come back.";
    steps.hidden = isAtTerminal;
    terminal.hidden = !isAtTerminal;
    others.hidden = isAtTerminal;
    back.hidden = !isAtTerminal || at?.isToSignIn === true;
    // Its own terminal is a way once the program is there: before that it would only say that it is not installed.
    own.hidden = between.hidden = !isThere;
    own.disabled = doing !== undefined;
    close.disabled = isLeaving;
    close.textContent = isAtTerminal ? "Close" : isDone || isUsed ? "Done" : "Close, finish later";

    // Whoever was at what is gone by this goes on at the next thing, once what they pressed is done. Elsewhere in the window they stay.
    if (had && doing !== "opening" && doing !== "using" && isGone(had) && (isNowhere() || document.activeElement === had)) goesOn();
  }

  element.addEventListener("focusin", ({ target }) => void (had = target as HTMLElement));
  // Escape is the program's while its terminal has the keyboard.
  element.addEventListener("cancel", (event) => void (at?.shown.element.contains(document.activeElement) && event.preventDefault()));
  const unwatched = standings.watch(draws);
  const closes = () => {
    if (isOpen) element.close();
  };
  /** Ends all that the window has: what its terminal shows is read no more, and a sign-in ends with it. */
  const ends = () => {
    isOpen = false;
    unwatched();
    turn();
    const was = at;
    at = undefined;
    was?.shown.terminal.end();
    element.remove();
    if (!was || !program) return;
    if (was.shown.terminal.isOver || isLeaving) return;
    // Whoever looks at it next is told how it stands since, also where it runs on.
    if (was.isToSignIn) void was.shown.ends();
    else void standings.again([program]);
  };
  element.addEventListener("close", async () => {
    if (!isOpen) return;
    ends();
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
    ends,
    sees(programs) {
      const now = program ? programs.find((one) => one.program === program?.program) : "known" in of && thereOf(of.known, programs);
      // It was removed elsewhere: there is nothing to set up of it.
      if (program && !now) return closes();
      if (!now || now.revision === program?.revision) return;
      program = now;
      standings.asks([now]);
      draws();
    },
  };
}
