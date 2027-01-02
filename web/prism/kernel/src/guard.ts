// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What holds back every press that answers, sends or changes something: in a
// card, a form, the bar and the kernel's own page alike.

import { el } from "./dom.ts";

/** Nothing that gives anything to anybody is pressed this soon after it is shown. */
export const GUARD_MS = 400;

/** How long the keys rest, once a window of the system's gave the keyboard back, before one is meant for what stands here. */
export const REST_MS = 1_000;

/** What a guard watches: the kernel's window, or what stands for one. */
export interface Watched {
  addEventListener(type: string, heard: (event: Event) => void, capture?: boolean): void;
  setInterval(run: () => void, ms: number): unknown;
  setTimeout(run: () => void, ms: number): unknown;
}

/** How often a guard looks whether its window has the focus: often enough that it never runs out while the window does not. */
const LOOK_MS = GUARD_MS / 8;

/** A pointer, as what a press is by. */
const pointer = ({ pointerType, pointerId }: PointerEvent) => `${pointerType} ${pointerId}`;

/** The one press there is: what went down on a control, and what it presses. */
interface Press {
  /** Which key went down, or which pointer, by its kind and its number: a mouse and a finger may have the same one. */
  by: string;
  /** Which button of a pointer: the left is 0 and the middle 1. */
  button?: number;
  /** Nothing, once it was ended and is still down. */
  on: EventTarget | null;
  /** What it presses: a form's key, for Enter in one of the form's fields. */
  presses: HTMLElement;
  /** It may be pressed: it was armed as this went down, or waits for nothing. */
  armed: boolean;
  /** No key that repeats made it. */
  whole: boolean;
}

/** What a press on a control or anywhere within it does. */
interface Pressed {
  control: HTMLElement;
  waits: Waits;
}

/**
 * What a control waits for before a press of it counts. Whatever says yes,
 * sends or changes something waits for `all`: the guard, and the kernel's
 * line saying who is signed in. What says no or sets something aside waits
 * for the `guard` alone. What closes, looks, or changes only what is typed
 * waits for `nothing`, and needs a press whole.
 */
const traced: string[] = [];
export function trace(what: string): void {
  const at = new Date(Date.now()).toISOString().slice(14, 23);
  traced.push(`${at} ${what}`);
  if (traced.length > 40) traced.shift();
  document.title = traced.join(" ~ ");
}
export type Waits = "all" | "guard" | "nothing";

/**
 * What holds every answer, in a card, a form, the bar and the kernel's own
 * page alike. There is one press at a time: one key or one pointer that
 * goes down on a control once it is armed and comes up on it. A second
 * thing that goes down ends it and begins none, and so does whatever comes,
 * goes or moves in between. A menu or a list that the system shows takes the
 * end of the press that opened it, and nobody hears of that: a press whose end
 * was not heard is over once the same mouse moves with nothing held, or goes
 * down again, whatever it began on. The guard keeps nothing of what was ended,
 * but that it is still down: a
 * pointer's click that is no press is known by itself, and Enter and Space
 * click nothing, since the guard presses for them as they come up. A click
 * that says no pointer made it is what reads the page to its person, and
 * waits for the guard alone.
 *
 * Where the system asks its person something in a window of its own, as for
 * their password, whatever they type is meant for that (`lends`). Its window
 * may go while they type. So no key counts from then on, for nothing at all,
 * until something else is shown here and the keys have rested (`back`).
 */
export class Guard {
  #until = 0;
  /** The press that is down. */
  #press: Press | undefined;
  /** The pointer's press that came up where it went down, until its browser clicks. */
  #up: Press | undefined;
  /** The mouse, as what a press is by. */
  #mouse: string | undefined;
  /** The browser said of a pointer that it went down, and its word of the mouse for that is still to come: at once, or as a finger comes up. */
  #told = false;
  /** What a key presses, by the control or by what the control's press may begin in. */
  readonly #pressed = new WeakMap<object, Pressed>();
  /** What a key presses now, as it comes up: the one click that is taken whole. */
  #pressing: HTMLElement | undefined;
  /** Whether the kernel's line says who is signed in. */
  #sure = false;
  /** Whether a host behind this page has a guard of its own that is not over yet. */
  #awaits = false;
  /** Where Enter is down for something of the field's own, as it takes a word of a way of writing or opens a list to choose from: what a browser makes of that key there is no press. */
  #writing: EventTarget | null | undefined;
  /** The window did not have the focus when the guard last looked. */
  #away = false;
  /** Until when what is typed is meant for a window of the system's: for as long as that is there, and then until the keys have rested. */
  #lent = 0;
  /** The key that went down last is held, and repeats. */
  #repeats = false;
  /** Hears whenever something begins to be held back, or the line comes to say who is signed in. That the guard's time is over is told to nobody. */
  shows: () => void = () => {};
  readonly #now: () => number;

  constructor(now: () => number) {
    this.#now = now;
  }

  /** Something came, went, moved or was come back to: the press that is on its way is over, and whatever is pressed waits anew. What is down yet presses nothing any more, and is still there: what goes down beside it is a second thing. */
  arm(): void {
    trace(`arm ${(new Error().stack ?? "").split("\n").slice(2, 5).map((it) => it.trim().replace(/^at /, "").replace(/\(?http.*\/|file.*\//, "").slice(0, 40)).join("<")}`);
    this.#until = this.#now() + GUARD_MS;
    this.#ends();
    this.shows();
  }

  #ends(): void {
    if (this.#press) this.#press = { ...this.#press, on: null, armed: false };
    this.#up = undefined;
  }

  /** The line says who is signed in, or says it no more. All waits anew as it comes to say it: what was read before is not what is pressed for. */
  sure(is: boolean): void {
    if (is) this.arm();
    this.#sure = is;
    this.shows();
  }

  /** A host behind this page takes no answer by its own guard, or takes one from now on. How long that is, is the host's to know. A press that is on its way as it says so is over. */
  awaits(is: boolean): void {
    trace(`awaits ${is}`);
    this.#awaits = is;
    if (is) this.#ends();
    this.shows();
  }

  /** The system asks its person something in a window of its own: whatever is typed from here on is meant for that. */
  lends(): void {
    trace("lends");
    this.#lent = Infinity;
    this.shows();
  }

  /** Something else is shown here since: what is typed is meant for it once the keys have rested. */
  back(): void {
    if (this.#lent === Infinity) this.#lent = this.#now() + REST_MS;
    this.shows();
  }

  /** They answered that window: nothing more is typed for it. */
  answered(): void {
    trace("answered");
    this.#lent = 0;
    this.shows();
  }

  /** Whether what is typed now is meant for a window of the system's. Nothing here that a key would press or fill in has the focus as it is shown then. */
  get lent(): boolean {
    return this.#now() < this.#lent;
  }

  /** Whether the key that is down is held, and repeats: a browser closes a dialog at each repeat of Escape, and only the first is its person's. */
  get repeats(): boolean {
    return this.#repeats;
  }

  get holds(): boolean {
    return this.#awaits || this.#now() < this.#until || this.lent;
  }

  /** What is held back now, by what it waits for: a press of it does nothing yet. */
  get held(): Waits[] {
    return this.holds ? ["guard", "all"] : this.#sure ? [] : ["all"];
  }

  /**
   * Hears of `page` what its person presses, and what changes beneath them:
   * its size, whether it is seen, and whether its window has the focus,
   * which `away` says it has not. Where a host knows of the window, and says so
   * (`awaits`), there is no `away`: a page may lose the focus to a part of its own
   * window, as it does for a moment when a screen reader presses for its person.
   * In a browser the page's own frame having the focus is
   * the window having it: a click back into the page comes from there. The
   * page looks as it loses the focus and as it gets it back, and again and
   * again besides, since a frame that has the focus hears alone of its going
   * to another window. All waits anew where the window was seen without the
   * focus, and nowhere else.
   */
  watch(page: Watched, away?: () => boolean): void {
    /** What a key that went down on `target` presses: Enter a control or a form's field, Space a button. */
    const keyed = (key: string, target: EventTarget | null): Pressed | undefined => {
      const tag = (target as Element | null)?.tagName?.toLowerCase();
      if (key === " " ? tag !== "button" : key !== "Enter" || !["button", "a", "input"].includes(tag ?? "")) return undefined;
      for (let at = target as Node | null; at; at = at.parentNode) if (this.#pressed.has(at)) return this.#pressed.get(at);
      return undefined;
    };
    /** Whether what is kept of Enter is kept for a list to choose from. */
    const listed = () => (this.#writing as Element | null | undefined)?.tagName?.toLowerCase() === "select";
    /** Begins the press of `by` on `presses`, or ends the one there is: a second thing that goes down is none itself. A pointer that goes down again is no second thing: it came up since, and nobody heard. */
    const begins = (by: string, on: EventTarget | null, { control, waits }: Pressed, button?: number) => {
      this.#up = undefined;
      const isOther = this.#press && (button === undefined || this.#press.by !== by);
      this.#press = isOther ? undefined : { by, on, presses: control, armed: waits === "nothing" || !this.holds, whole: true, ...(button === undefined ? {} : { button }) };
    };
    page.addEventListener("keydown", (event) => {
      const { key, code, repeat, target, isComposing, keyCode, metaKey } = event as KeyboardEvent;
      this.#repeats = repeat;
      if (this.lent) {
        // It is typed for the system's window: nothing here hears of it, and the keys have not rested.
        event.preventDefault();
        event.stopImmediatePropagation();
        this.#lent = Math.max(this.#lent, this.#now() + REST_MS);
        this.#press = this.#up = this.#writing = undefined;
        return this.shows();
      }
      // A key that belongs to a way of writing, as Enter that takes a word of it, is that way's own, and no press. Some browsers send the form it is in all the same: that is held back until the key is up.
      if (isComposing || keyCode === 229) return void ((code || key).endsWith("Enter") && (this.#writing = target));
      // Enter on a list to choose from is that list's, to open it or to choose in it. A browser that sends the form with it presses nothing.
      this.#writing = key === "Enter" ? target : undefined;
      if (!listed()) this.#writing = undefined;
      const by = code || key;
      const pressed = keyed(key, target);
      // The key is the guard's to press with: its browser clicks nothing for it.
      if (pressed) event.preventDefault();
      // A key that goes down with the command key held may never be told to come up: it is a second thing, and no press.
      if (metaKey) this.#press = this.#up = undefined;
      else if (repeat) {
        // A key that is held presses nothing, and one that was down before anything here could be pressed never began.
        if (this.#press?.by === by) this.#press.whole = false;
      } else if (pressed) begins(by, target, pressed);
      // Any other key that goes down is a second thing: Tab that takes the focus elsewhere and back, as much as a letter.
      else this.#press = this.#up = undefined;
    }, true);
    page.addEventListener("keyup", (event) => {
      const { key, code, target } = event as KeyboardEvent;
      this.#repeats = false;
      const press = this.#press;
      // Enter that opened a list comes up in that list, and not here: whatever key comes up next says that the list is done with.
      if ((code || key).endsWith("Enter") || listed()) this.#writing = undefined;
      if (keyed(key, target)) event.preventDefault();
      // What comes up is let go wherever it comes up, and presses only where it went down.
      if (press?.by !== (code || key)) return;
      this.#press = undefined;
      if (target !== press.on || !press.whole || !press.armed) return;
      this.#pressing = press.presses;
      press.presses.click();
      this.#pressing = undefined;
    }, true);
    page.addEventListener("pointerdown", (event) => {
      const { pointerType, button, target } = event as PointerEvent;
      if (listed()) this.#writing = undefined;
      this.#told = pointerType !== "touch";
      begins(pointer(event as PointerEvent), target, { control: target as HTMLElement, waits: "all" }, button);
      trace(`down ${(target as Element).tagName} armed ${this.#press?.armed}`);
    }, true);
    page.addEventListener("pointermove", (event) => {
      const { pointerType, buttons } = event as PointerEvent;
      if (pointerType !== "mouse") return;
      this.#mouse = pointer(event as PointerEvent);
      // It came up, and nobody heard: a list or a menu took the end of the press that opened it.
      if (buttons === 0 && this.#press?.by === this.#mouse) this.#press = undefined;
    }, true);
    page.addEventListener("mousedown", (event) => {
      const { button, buttons, target } = event as MouseEvent;
      const told = this.#told;
      this.#told = false;
      // WebKit takes a mouse whose end a list or a menu took for one that is still down, and tells of no pointer as it goes down again, here or after a list in the application's frame. It is no second button: no other is held.
      if (!told && this.#mouse && [1, 2, 4].includes(buttons)) return begins(this.#mouse, target, { control: target as HTMLElement, waits: "all" }, button);
      // A mouse tells of its second button by no pointer of its own: it ends the press as any second thing does.
      if (button !== (this.#press ?? this.#up)?.button) this.#press = this.#up = undefined;
    }, true);
    const lifts = (event: Event) => {
      if ((event as PointerEvent).pointerType === "touch") this.#told = event.type === "pointerup";
      const press = this.#press;
      trace(`${event.type} ${(event.target as Element).tagName} same ${event.target === press?.on} by ${press?.by === pointer(event as PointerEvent)} armed ${press?.armed}`);
      if (press?.by !== pointer(event as PointerEvent)) return;
      this.#press = undefined;
      // It came up where it went down, by the button that went down, and was not taken away.
      if (event.type === "pointerup" && event.target === press.on && (event as PointerEvent).button === press.button) this.#up = press;
    };
    for (const lifted of ["pointerup", "pointercancel"]) page.addEventListener(lifted, lifts, true);
    for (const moved of ["resize", "visibilitychange", "pageshow"]) page.addEventListener(moved, () => this.arm());
    page.addEventListener("blur", () => trace("blur"));
    page.addEventListener("focus", () => trace("focus"));
    page.addEventListener("blur", () => {
      // A key comes up where the focus went, so its press is over, and so is what is kept of Enter that took a word. A pointer comes up where it went down, whoever has the focus: a script that takes the focus for the page's own frame keeps nobody from pressing.
      if (this.#press?.button === undefined) this.#press = undefined;
      this.#writing = undefined;
    });
    if (!away) return;
    /** Looks whether the window has the focus. */
    const look = () => {
      const was = this.#away;
      this.#away = away();
      if (was || this.#away) this.arm();
    };
    page.addEventListener("blur", () => {
      look();
      // Where the focus went is known a moment later in every browser.
      page.setTimeout(look, 0);
    });
    page.addEventListener("focus", look);
    page.setInterval(look, LOOK_MS);
  }

  /**
   * Has `control` do `pressed` when it is pressed, and nothing when it is
   * clicked any other way: a link is not followed then, and a form is not
   * sent. What it waits for is said by `waits`, and is everything where
   * nothing is said: whatever says yes, sends or changes something is
   * pressed only once it has stood for the guard and the kernel's line says
   * who is signed in. Enter presses it from
   * anywhere in `within`: a form's key is pressed in its fields. A link is
   * followed by the middle button as by the left, and nothing else is
   * pressed by it.
   */
  on<Control extends HTMLElement>(control: Control, pressed: (event: Event) => void, waits: Waits = "all", within: Node = control): Control {
    const heard = (event: Event) => {
      if (event.type === "auxclick" && (event as MouseEvent).button !== 1) return;
      if (this.#counts(event, control, waits, within)) pressed(event);
      else event.preventDefault();
    };
    this.#pressed.set(within, { control, waits });
    control.setAttribute("data-waits", waits);
    control.addEventListener("click", heard);
    if (control.tagName.toLowerCase() === "a") control.addEventListener("auxclick", heard);
    return control;
  }

  /** A button that does `pressed`, and is no form's to send unless it says so. */
  button(label: string, pressed: (event: Event) => void, attributes: Record<string, string> = {}, waits: Waits = "all"): HTMLButtonElement {
    return this.on(el("button", { type: "button", ...attributes }, label), pressed, waits);
  }

  /** Whether the click that is heard now on `control`, whose press may begin `within`, presses it. */
  #counts(event: Event, control: HTMLElement, waits: Waits, within: Node): boolean {
    trace(`click ${control.textContent?.slice(0, 12)} detail ${(event as MouseEvent).detail} up ${this.#up === undefined ? "none" : this.#up.armed} holds ${this.holds} sure ${this.#sure}`);
    if (waits === "all" && !this.#sure) return false;
    const free = waits === "nothing";
    if (this.#pressing === control) return true;
    // A click says whether a pointer made it. One that no pointer made, and no key can make here, is a press whole: but for the one a browser makes of Enter that is a field's own, as it takes a word there or opens a list.
    if (!((event as MouseEvent).detail > 0)) return !(this.#writing && within.contains(this.#writing as Node)) && (free || !this.holds);
    // A pointer's click is the press of the pointer that went down on this control and came up on it, by the button that clicks. Not every browser says which pointer clicked, so the one that came up last is it.
    const press = this.#up;
    this.#press = this.#up = undefined;
    return press !== undefined && press.button === (event.type === "auxclick" ? 1 : 0) && control.contains(press.on as Node | null) && (free || press.armed);
  }
}
