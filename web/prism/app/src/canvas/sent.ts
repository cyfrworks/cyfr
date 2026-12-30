// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What was sent out of a field that is still typed into. It is followed by
// the edits made of the field and never by what the field says, so that it
// can be taken out once it has arrived, and nothing typed since goes with it.

export class Sent {
  readonly #field: HTMLTextAreaElement;
  /** Where what was sent stands in the field, for as long as no edit touched it. */
  #stands: { from: number; to: number } | undefined;
  /** What the field said before the edit that comes next. */
  #was = "";
  /** What was selected as that edit began: the edit replaces it, though it may put the same letters there. */
  #selected: { from: number; to: number } | undefined;
  #composing = false;

  constructor(field: HTMLTextAreaElement) {
    this.#field = field;
    field.addEventListener("beforeinput", () => {
      const { selectionStart: from, selectionEnd: to } = field;
      this.#selected = from < to ? { from, to } : undefined;
    });
    field.addEventListener("input", (event) => this.#edited((event as InputEvent).inputType));
    field.addEventListener("compositionstart", () => void (this.#composing = true));
    field.addEventListener("compositionend", () => void (this.#composing = false));
  }

  /** All the field says now is on its way. */
  begin(): void {
    this.#was = this.#field.value;
    this.#stands = { from: 0, to: this.#was.length };
    this.#selected = undefined;
  }

  /**
   * It has arrived: takes it out of the field, with the space after it, where
   * no edit touched it. Otherwise all the field says was typed since, and
   * stays. An input method that is composing is let finish first.
   */
  async take(): Promise<void> {
    const field = this.#field;
    if (this.#composing) await new Promise((done) => field.addEventListener("compositionend", done, { once: true }));
    const stands = this.#stands;
    this.#stands = undefined;
    if (!stands) return;
    let { to } = stands;
    while (/\s/.test(field.value.charAt(to))) to++;
    field.setRangeText("", stands.from, to, "preserve");
  }

  /**
   * Finds what the last edit replaced, and with it whether what was sent
   * still stands, and where. An Undo or a Redo can put back what stood there
   * before it, and the field does not tell: after one it stands no more.
   */
  #edited(how: string): void {
    const [was, now, selected, stands] = [this.#was, this.#field.value, this.#selected, this.#stands];
    this.#was = now;
    this.#selected = undefined;
    if (!stands) return;
    if (how === "historyUndo" || how === "historyRedo") return void (this.#stands = undefined);
    // An edit leaves the caret at its end: what follows the caret was there before.
    const behind = Math.min(was.length, now.length - this.#field.selectionEnd);
    let after = 0;
    while (after < behind && was.at(-1 - after) === now.at(-1 - after)) after++;
    const ahead = Math.min(was.length, now.length) - after;
    let before = 0;
    while (before < ahead && was[before] === now[before]) before++;
    const from = Math.min(before, selected?.from ?? before);
    const to = Math.max(was.length - after, selected?.to ?? 0);
    const longer = now.length - was.length;
    if (to <= stands.from) this.#stands = { from: stands.from + longer, to: stands.to + longer };
    else if (from < stands.to) this.#stands = undefined;
  }
}
