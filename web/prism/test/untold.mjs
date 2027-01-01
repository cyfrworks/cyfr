// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a screen reader on Linux is not told of a page. The desktop app's
// engine there (WebKitGTK) may give it nothing of the words in a `span` that
// the style lays out as a block: one that stands in a row or a grid, or that
// is set apart or made a block by itself. Every other element is told, and so
// is a `span` that stays in its line. `told.json` has what that engine told of
// each way to lay words out, and `told.mjs` holds this to it.
//
// So words that are laid out as a block stand in a `div`. A `span` is theirs
// only inside what is named by all that is in it, as a key, a link or a
// paragraph is, which takes no `div`. Such a `span` is found here whether or
// not the engine tells it where it stands: it leaves out some and not others
// that are laid out alike.
//
// The same engine hands the words of an `aria-description` on to nobody,
// whatever they are said of, and does hand on those of what something is
// described by (`aria-describedby`), seen or not. So what is said of something
// besides its name stands in an element of its own (`sayings`, in the
// application), and is found here where it is an `aria-description`, or where
// nothing that it names is in the page.
//
// Both engines hand a `title` on as what its element is described by, unless
// the element is called by that title alone. So a key that is a picture, with
// no words in it, is called by its title and has no label besides: one with a
// label that its title repeats is said twice, and is found here.

/** Thrown as a proof's page closes, where something that was on it is not told. */
export class UntoldError extends Error {}

/** In a page: each run of words in `within` that is not told, by where it stands, with those words. */
export function untold(within = document) {
  /** What is named by all that is in it, or reads all of it as its own text. */
  const NAMED = ':is(button, a[href], h1, h2, h3, h4, h5, h6, li, p, pre, summary, legend):not([role]), [role="button"], [role="link"], [role="option"], [role="tab"], [role="menuitem"], [role="heading"], [role="listitem"], [role="cell"]';
  /** What is told by itself, whatever it stands in. */
  const OWN = 'a[href], button, input, select, textarea, img, svg, code, time, [role], [aria-hidden="true"]';
  /** Whether `span` says itself what it is or how it is called, and is told by that. */
  const says = (span) => ["title", "aria-label", "aria-labelledby"].some((name) => span.hasAttribute(name)) || !["", "none", "presentation"].includes(span.getAttribute("role") ?? "");
  /** The words right in `within`, and in what stays in its line with them. */
  const words = (of) => [...of.childNodes].map((child) => {
    if (child.nodeType === Node.TEXT_NODE) return child.data;
    if (child.nodeType !== Node.ELEMENT_NODE || child.matches(OWN) || !["inline", "inline-block"].includes(getComputedStyle(child).display)) return "";
    return words(child);
  }).join("");
  const where = (made) => {
    const steps = [];
    for (let at = made; at && at !== document.body && steps.length < 4; at = at.parentElement) steps.unshift(at.localName + [...at.classList].map((name) => `.${name}`).join(""));
    return steps.join(" > ");
  };
  const found = [];
  for (const span of within.querySelectorAll("span")) {
    if (!["block", "flow-root", "list-item"].includes(getComputedStyle(span).display)) continue;
    if (says(span) || span.closest('[aria-hidden="true"]') || span.closest(NAMED) || span.closest("label")?.control) continue;
    const said = words(span).replace(/\s+/g, " ").trim();
    if (said) found.push([where(span), said]);
  }
  const heard = (made) => !made.closest('[aria-hidden="true"]');
  for (const made of within.querySelectorAll("[aria-description]")) {
    const said = made.getAttribute("aria-description").replace(/\s+/g, " ").trim();
    if (said && heard(made)) found.push([`${where(made)}[aria-description]`, said]);
  }
  for (const made of within.querySelectorAll("[aria-describedby]")) {
    const names = made.getAttribute("aria-describedby").split(/\s+/).filter(Boolean);
    // What is not shown, as a dialog that is closed, is described to nobody yet.
    if (names.length > 0 && heard(made) && made.checkVisibility() && !names.some((id) => document.getElementById(id))) found.push([`${where(made)}[aria-describedby]`, `nothing is called ${names.join(" or ")}`]);
  }
  /** What a person presses or writes into. */
  const KEYS = 'button, a[href], summary, input, select, textarea, [role="button"], [role="link"], [role="tab"], [role="menuitem"], [role="option"]';
  const plain = (text) => (text ?? "").replace(/\s+/g, " ").trim();
  for (const made of within.querySelectorAll("[title][aria-label]")) {
    const title = plain(made.getAttribute("title"));
    if (title && made.matches(KEYS) && heard(made) && plain(made.textContent) === "" && plain(made.getAttribute("aria-label")) === title) found.push([`${where(made)}[title]`, `said twice: ${title}`]);
  }
  return found;
}
