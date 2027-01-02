// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// An account that is made in the desktop app, step by step as the host says
// it: the name and the terms, the system's own window for the passkey, the
// recovery code and whether it is saved, the wait for the account, and what is
// in the way. Each is a page of the app's own frame: one heading, at most one
// line, and the key that goes on. What a press does is the host's to decide,
// as of every page, and a step that this document does not know is no page.

import { type Block, type Inline, read } from "../../shared/src/markdown.ts";
import { el } from "./dom.ts";
import { type FormDialog, line } from "./form.ts";
import type { Outcome } from "./outcome.ts";
import type { Draws } from "./signin.ts";
import { refused } from "./wire/rejection.ts";
import type { FromSurface, Making, Submission, Terms, Trouble } from "./wire/surface.ts";
import { WINDOW_FAILED, aqua, goesOn, leaves, moving, trouble } from "./yours.ts";

type Act = Extract<Submission, { page: "making" }>["act"];
type Step<Name extends Making["step"]> = Extract<Making, { step: Name }>;
/** Which of the desktop app's own pages these are, for how they are laid out: the column in the middle of the window. */
const FACE = "signin";
/** What a name is: one for every CYFR, which nobody else has. */
const ONE_NAME = "One name for every CYFR, and nobody else gets it.";
/** What the code is for, and how it is kept: whoever has it has the account, and a copy that is on this computer alone goes with the computer. */
const KEEP = "If you lose your passkeys, this code is the only way back. Anyone who has it can open your account, so keep it apart from this computer, at home for example.";
/** What is left to whoever comes back, by how often the system asks for their passkey: each touch is said, so that the second is no sign that the first failed. */
const TOUCHES = { 2: "Two touches of your passkey finish it: one for the terms, one for your name.", 1: "One touch of your passkey finishes it." } as const;
/** Why the last try to finish it came to nothing. */
const NOT_FINISHED: Record<Exclude<NonNullable<Step<"finish">["why"]>, "no_passkey">, (accounts: string) => string> = {
  unknown_passkey: () => "That was another passkey.",
  window_failed: () => `${WINDOW_FAILED}; try again.`,
  unreached: (accounts) => `Couldn’t reach ${accounts}.`,
  too_often: () => "Too many tries. Try again in a while.",
};
/** Where the passkey that began it is on this computer no more, no touch finishes it: the way on is to begin anew, under the same name. */
const GONE = (name: string) => `Its passkey is no longer on this computer. Start again with a new one; @${name} is still free.`;
/** Why no account came of it, and what to do about it. */
const FAILED: Record<Step<"failed">["why"], (accounts: string) => string> = {
  no_key: () => "This computer has no keyring for CYFR’s key. Set one up or unlock it, then try again.",
  no_window: () => "This Mac can’t make a passkey for CYFR right now.",
  unfit: () => "CYFR can’t use that passkey. Make one on this computer.",
  clock: () => "This computer’s clock may be wrong. Set it, then try again.",
  refused: (accounts) => `${accounts} didn’t accept it.`,
};
/** What the system asks a passkey for, in its window over the page: to make one, or as they finish it later to accept the terms or to have the name. */
const ASKS: Record<Step<"passkey">["what"], (name: string, accounts: string) => [title: string, says: string]> = {
  new: (_, accounts) => ["Making your passkey", `This computer asks to save a passkey for ${accounts}. You sign in with it from now on.`],
  terms: () => ["Accepting the terms", "One touch of your passkey accepts them."],
  name: (name) => [`Getting @${name}`, "One touch of your passkey makes it yours."],
};
/** What a name that was taken meanwhile, or that nobody gets, is said with. Whatever was made for it stays good. */
const ANOTHER: Record<Step<"another">["why"], (name: string) => [title: string, says: string]> = {
  taken: (name) => [`@${name} was just taken`, "Choose another. Your passkey and your recovery code still work."],
  reserved: (name) => [`@${name} is reserved`, "Choose another. Your passkey and your recovery code still work."],
};
/** How long somebody has stopped typing before it is asked whether their name is free. */
const STOPS_MS = 400;
/** What its person typed on a page that is told again, as the terms come or something is in the way: the name, and whether the terms are ticked. It is of one step, and gone with it. */
let typed: { step: string; name: string; ticked: boolean } | undefined;

/** What holds it up, in one sentence: the app goes on trying by itself. */
function heldUp(held: Trouble, accounts: string): string {
  if ("unreached" in held) return `Couldn’t reach ${accounts}. Check that this computer is online.`;
  if ("too_often" in held) return `Too many tries. Try again ${held.too_often.until === undefined ? "in a while" : `at ${new Date(held.too_often.until).toLocaleTimeString("en-GB", { hour: "2-digit", minute: "2-digit" })}`}.`;
  if ("closed" in held) return `${accounts} isn’t taking new accounts right now.`;
  if ("full" in held) return `${accounts} has no room for new accounts right now.`;
  return "This computer’s disk is full. Free some space, and it continues automatically.";
}

/** What a line of the terms holds, as its letters alone. */
const told = (parts: Inline[]): string => parts.map((part) => (typeof part === "string" ? part : part.t === "code" ? part.text : part.t === "break" ? " " : told(part.in))).join("");
/** What stands in a line of the terms, by text nodes and the few elements that say how it is meant. A link is its words with its address after them, and leads nowhere: nothing of the terms is an address that the app follows. */
const words = (parts: Inline[]): (string | HTMLElement)[] =>
  parts.flatMap((part): (string | HTMLElement)[] => {
    if (typeof part === "string") return [part];
    if (part.t === "code") return [part.text];
    if (part.t === "break") return [el("br", {})];
    if (part.t === "link") return told(part.in) === part.url ? [part.url] : [...words(part.in), ` (${part.url})`];
    return part.t === "del" ? words(part.in) : [el(part.t, {}, ...words(part.in))];
  });
/** One thing of the terms, drawn: a paragraph, a heading in stronger letters, a list by its items, a table by its rows. */
function laid(block: Block): HTMLElement[] {
  switch (block.t) {
    case "p":
      return [el("p", {}, ...words(block.in))];
    case "heading":
      return [el("p", {}, el("strong", {}, ...words(block.in)))];
    case "code":
      return [el("p", {}, block.text)];
    case "quote":
      return block.in.flatMap(laid);
    case "list":
      return [el(block.from === undefined ? "ul" : "ol", block.from === undefined || block.from === 1 ? {} : { start: String(block.from) }, ...block.items.map((item) => el("li", {}, ...item.in.flatMap((one) => (one.t === "p" ? words(one.in) : laid(one))))))];
    case "table":
      return [block.head, ...block.rows].map((row) => el("p", {}, ...row.flatMap((cell, nth) => [...(nth > 0 ? [" · "] : []), ...words(cell)])));
    case "rule":
      return [];
  }
}
/** The terms, drawn in the window: their title and version, and their text as it is meant, read by the one reader of Markdown there is (`shared/src/markdown.ts`). What the text begins with as its own heading is the title, and is not said twice. */
function drawn({ version, title, text }: Terms): HTMLElement {
  const blocks = read(text);
  const [first] = blocks;
  const body = first?.t === "heading" && told(first.in).trim() === title ? blocks.slice(1) : blocks;
  return el("div", { class: "terms", tabindex: "0", role: "group", "aria-label": title }, el("p", {}, el("strong", {}, title), `, version ${version}`), ...body.flatMap(laid));
}

/** Draws the step of the making that `page` is at, and answers whether it is one that this document knows. */
export function making<Mine extends { no: FromSurface }>(by: Draws<Mine>, mine: Mine, form: FormDialog, page: Making): boolean {
  const { sends, goes, calls } = by;
  const does = (act: Act): Submission => ({ page: "making", act });
  const key = (label: string, act: Act, look: string) => {
    const made = goes(mine, form, label, does(act));
    made.setAttribute("class", look);
    return made;
  };
  const quiet = (...parts: (string | HTMLElement)[]) => el("p", { class: "quiet-line" }, ...parts);
  /** What drops it here: nobody is signed in before the name is theirs. */
  const cancel = () => quiet(key("Cancel", { cancel: {} }, "plain"));
  const above = [aqua()];
  if (typed?.step !== page.step) typed = undefined;
  /** The field for a name, with the @ that every name begins with before it, and under it whether that name is free, which is asked as they stop typing. */
  const named = (value: string): [field: HTMLInputElement, parts: HTMLElement[]] => {
    const field = line({ "aria-label": "Your @name", autocapitalize: "none", spellcheck: "false", required: "" });
    field.value = typed?.name ?? value;
    const said = el("p", { class: "said", role: "status" });
    let asked = 0;
    const looks = () => {
      const nth = ++asked;
      const name = field.value.trim().replace(/^@/, "");
      typed = { step: page.step, name: field.value, ticked: typed?.ticked ?? false };
      said.textContent = "";
      if (name === "") return;
      setTimeout(() => {
        if (nth !== asked) return;
        void calls(mine, "name", { name }).then((came) => {
          if (nth !== asked || !("ok" in came)) return;
          const { name: as, is } = came.ok as { name?: unknown; is?: unknown };
          said.textContent = is === "free" ? `@${as} is free.` : is === "yours" ? `@${as} is yours.` : is === "taken" ? `@${as} is taken.` : is === "none" ? "That can’t be a name." : "";
          said.setAttribute("class", is === "free" || is === "yours" ? "said good" : "said bad");
        });
      }, STOPS_MS);
    };
    field.addEventListener("input", looks);
    return [field, [el("div", { class: "named" }, el("span", { class: "at", "aria-hidden": "true" }, "@"), field), said]];
  };
  const missing = (says: string): Outcome => ({ refusal: refused("invalid_argument", "missing", says) });

  switch (page.step) {
    case "name": {
      mine.no = { t: "submit", submit: does({ cancel: {} }) };
      const [field, parts] = named(page.name ?? "");
      const tick = el("input", { type: "checkbox" });
      tick.checked = typed?.ticked ?? false;
      tick.addEventListener("change", () => void (typed = { step: page.step, name: field.value, ticked: tick.checked }));
      const { terms } = page;
      const held = page.trouble ? [trouble({ says: heldUp(page.trouble, page.accounts), tries: true })] : [];
      // The terms are fetched, and the key waits for them: nothing is accepted that was not shown.
      const accepts = terms ? [drawn(terms), el("label", { class: "tick" }, tick, " I accept the terms")] : page.trouble ? [] : [goesOn("Getting the terms…")];
      void form.ask("What should we call you?", ONE_NAME, [...parts, ...held, ...accepts], async () => {
        const name = field.value.trim().replace(/^@/, "");
        if (name === "") return missing("Type your @name to continue.");
        if (!terms) return missing("The terms aren’t here yet. Try again in a moment.");
        if (!tick.checked) return missing("Accept the terms to continue.");
        return sends(mine, does({ make: { name, terms: terms.version } }));
      }, { face: FACE, sends: "That’s me", closes: "Cancel", above });
      form.typed(field);
      return true;
    }
    // The system's own window lies over this page: it has no face, stands at the top, and what lets go is at its foot.
    case "passkey":
      mine.no = { t: "submit", submit: does({ cancel: {} }) };
      void form.ask(...ASKS[page.what](page.name, page.accounts), [moving()], undefined, { face: FACE, closes: "Cancel", under: true });
      return true;
    case "code": {
      // The word that every code begins with stands over its groups, in their letters and ink: a code that is written down without it is refused. Each group has its hyphen, as the code is spelled, and is a block of its own: a screen reader on Linux is told nothing of a `span` that is laid out in a grid.
      const groups = page.code?.split("-");
      const code = groups
        ? [el("div", { class: "recovery", role: "group", "aria-label": "Recovery code" }, ...groups.map((group, nth) => el("div", {}, nth < groups.length - 1 ? `${group}-` : group))), key("Copy", { copy: {} }, "quiet wide"), ...(page.copied ? [quiet("Copied.")] : [])]
        : // It is covered since this computer was locked: whoever is back has it shown again.
          [el("p", { class: "recovery covered" }, "Hidden since this computer was locked."), key("Show it", { show: {} }, "quiet wide")];
      void form.ask("Your recovery code", KEEP, [...code, key("I saved it", { saved: {} }, "approve wide"), cancel()], undefined, { face: FACE, callsOff: true });
      return true;
    }
    // That it is saved is its person's word alone, and is asked for once more: nothing shows the code after it. Whoever leaves the question has the code again.
    case "saved":
      mine.no = { t: "submit", submit: does({ show: {} }) };
      void form.ask("Did you save it?", "Once you press Yes, CYFR can’t show it again.", [], () => sends(mine, does({ yes: {} })), { face: FACE, sends: "Yes", closes: "Show it", below: [cancel()] });
      return true;
    case "working":
      mine.no = { t: "submit", submit: does({ cancel: {} }) };
      void form.ask(`Getting @${page.name}…`, "", [page.trouble ? trouble({ says: heldUp(page.trouble, page.accounts), tries: true }) : moving()], undefined, { face: FACE, closes: "Cancel", above });
      return true;
    case "another": {
      if (!(page.why in ANOTHER)) return false;
      mine.no = { t: "submit", submit: does({ cancel: {} }) };
      const [field, parts] = named("");
      void form.ask(...ANOTHER[page.why](page.name), parts, async () => {
        const name = field.value.trim().replace(/^@/, "");
        return name === "" ? missing("Type your @name to continue.") : sends(mine, does({ rename: { name } }));
      }, { face: FACE, sends: "Use this name", closes: "Cancel", above });
      form.typed(field);
      return true;
    }
    case "terms":
      mine.no = { t: "submit", submit: does({ cancel: {} }) };
      // Return accepts nothing and drops nothing there: the dialog has the keyboard, and each key is pressed by whoever means it.
      void form.ask("The terms changed", `Accept them to get @${page.name}.`, [drawn(page.terms)], () => sends(mine, does({ accept: { terms: page.terms.version } })), { face: FACE, sends: "Accept", closes: "Cancel", callsOff: true, above });
      return true;
    case "finish": {
      // Whoever leaves it keeps what was begun, and comes back to it: by a quiet key under the others, too.
      mine.no = { t: "submit", submit: does({ cancel: {} }) };
      const back = quiet(key("Back", { cancel: {} }, "plain"));
      if (page.why === "no_passkey") {
        void form.ask(`Finish getting @${page.name}`, GONE(page.name), [], () => sends(mine, does({ another: {} })), { face: FACE, sends: "Start again", closes: "Close", onward: true, above, below: [back] });
        return true;
      }
      if (!(page.touches in TOUCHES) || (page.why !== undefined && !(page.why in NOT_FINISHED))) return false;
      const why = page.why === undefined ? "" : `${NOT_FINISHED[page.why](page.accounts)} `;
      // Where the system's window went wrong they have read what is left, and read only that it did.
      void form.ask(`Finish getting @${page.name}`, page.why === "window_failed" ? why.trimEnd() : `${why}${TOUCHES[page.touches]}`, [], () => sends(mine, does({ go_on: {} })), { face: FACE, sends: "Continue", closes: "Close", onward: true, above, below: [quiet("Not you? ", key("Get a different @name", { another: {} }, "plain")), back] });
      return true;
    }
    case "failed": {
      if (!(page.why in FAILED)) return false;
      mine.no = { t: "submit", submit: does({ cancel: {} }) };
      // Where the system makes no passkey for this app, the browser does: its key says that it leaves for it, to whoever does not see the mark too.
      const browser = key("Get it in your browser", { browse: {} }, "quiet wide goes-out");
      browser.append(leaves());
      browser.setAttribute("aria-label", "Get it in your browser, opens your browser");
      void form.ask(`@${page.name} isn’t yours yet`, FAILED[page.why](page.accounts), [], () => sends(mine, does({ again: {} })), { face: FACE, sends: "Try again", closes: "Cancel", onward: true, above, below: page.why === "no_window" ? [browser] : [] });
      return true;
    }
    default:
      return false;
  }
}
