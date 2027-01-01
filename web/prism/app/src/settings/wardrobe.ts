// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The face of one of the crew, as its person chooses it: a slot at a time,
// from the parts and colours CYFR comes with. Each choice is kept by the home
// at once (`avatar` of `crew.set`), which holds it to what it ships: nothing
// is drawn here that the home did not take. *Shuffle* draws one by chance, and
// *Start over* gives the face back to the name.

import { button, el, focuses } from "../dom.ts";
import { type Parts, byName, drawings, faceOf, partOf, wears } from "../faces.ts";
import type { Avatar, Whole } from "../gen/crew.ts";
import type { Ground, Page } from "../parts.ts";

type Worn = NonNullable<Avatar["worn"]>[number];
/** One thing to choose: what a face is with it, and what it is called. */
interface Choice {
  title: string;
  is: boolean;
  with: Avatar;
  /** The part it is, where it is one: it is shown by itself. */
  part?: Worn;
}

/** What a part is called to a person, by its name in the set. */
const titled = (name: string): string => `${name.charAt(0).toUpperCase()}${name.slice(1).replaceAll("-", " ")}`;
/** One of `all` by chance. */
const any = <One>(all: readonly One[]): One => all[crypto.getRandomValues(new Uint32Array(1))[0]! % all.length] as One;

/** `whole` as `crew.set` takes it, wearing `avatar`: all else of it stays as its person chose it. */
export function wearing({ name, revision, release, text, tools, brain, retired }: Whole, avatar: Avatar | undefined) {
  return { name, seen: revision, ...(text === undefined ? { release: release.revision } : { text }), ...(tools ? { tools } : {}), ...(brain ? { brain } : {}), ...(retired ? { retired } : {}), ...(avatar ? { avatar } : {}) };
}

/** A face by chance: every slot that is never empty filled, and about half of the others. */
function shuffled({ furs, glows, slots }: Parts): Avatar {
  const worn = slots.flatMap(({ slot, always, parts }) => {
    const part = any(always ? parts : [...parts, ...parts.map(() => undefined)]);
    return part ? [{ slot, part: part[0] }] : [];
  });
  return { fur: any(furs)[0], glow: any(glows), worn };
}

/**
 * The wardrobe of `name`, opened on what they wear now. `done` is told once its person is through with it, and `changed`
 * each time the home took a choice.
 */
export async function wardrobe({ kernel }: Ground, page: Page, name: string, done: () => void, changed: () => void): Promise<HTMLElement | undefined> {
  const look = async (): Promise<Whole> => (await kernel.call("crew.inspect", { name })).crew.crew;
  const read = await page.does(async () => [await look(), await drawings()] as const, "The faces could not be read.");
  if (!read) return undefined;
  let [whole] = read;
  const [, parts] = read;
  const element = el("section", { class: "wardrobe", "aria-label": `The face of ${name}` });
  /** Which of the things to choose is open: the colours of the character, a slot, or the light. */
  let open = "fur";
  /** Nothing is sent while the last is on its way. */
  let isBusy = false;

  /** What they wear, whole: as chosen, and by the name where nobody chose. */
  const now = (): Avatar => {
    const named = byName(parts, name);
    const chosen = whole.avatar;
    if (!chosen) return named;
    const worn = parts.slots.flatMap(({ slot, always }) => {
      const one = chosen.worn?.find((it) => it.slot === slot) ?? (always ? named.worn?.find((it) => it.slot === slot) : undefined);
      return one ? [one] : [];
    });
    const fur = chosen.fur ?? named.fur;
    return { ...(fur === undefined ? {} : { fur }), ...(chosen.glow ? { glow: chosen.glow } : {}), worn };
  };

  /** Has the home keep `avatar`, or none, and shows what it took. */
  async function keeps(avatar: Avatar | undefined, at: string): Promise<void> {
    if (isBusy) return;
    isBusy = true;
    const answer = await page.does(() => kernel.call("crew.set", wearing(whole, avatar)), "That face was not saved. Choose again.");
    isBusy = false;
    if (answer && "changed" in answer) {
      page.say(`${name} was changed elsewhere since this was opened, and nothing was saved. It shows them as they are now: choose again.`);
      whole = (await page.does(look, "They could not be read again.")) ?? whole;
    } else if (answer) {
      const { avatar: _, ...rest } = whole;
      whole = { ...rest, revision: answer.set.revision, ...(avatar ? { avatar } : {}) };
    }
    wears(name, whole.avatar);
    changed();
    draw(at);
  }

  /** What there is to choose of the open thing, each as the face would be with it. */
  function choices(): Choice[] {
    const wears = now();
    const worn = wears.worn ?? [];
    if (open === "fur") return parts.furs.map(([fur, title]) => ({ title, is: wears.fur === fur, with: { ...wears, fur } }));
    if (open === "glow") return parts.glows.map((glow, nth) => ({ title: `Light ${nth + 1}`, is: (wears.glow ?? parts.glows[0]) === glow, with: { ...wears, glow } }));
    const slot = parts.slots.find((it) => it.slot === open);
    if (!slot) return [];
    const others = worn.filter((it) => it.slot !== open);
    const none: Choice[] = slot.always ? [] : [{ title: "None", is: !worn.some((it) => it.slot === open), with: { ...wears, worn: others } }];
    return [...none, ...slot.parts.map(([part]) => ({ title: titled(part), is: worn.some((it) => it.slot === open && it.part === part), with: { ...wears, worn: [...others, { slot: open, part }] }, part: { slot: open, part } }))];
  }

  /** The two colours of its own that the part in the open slot has, each to choose from the set's or to leave as it comes. */
  function tones(made: Map<string, HTMLElement>): HTMLElement[] {
    const wears = now();
    const one = wears.worn?.find((it) => it.slot === open);
    const has = parts.slots.find((it) => it.slot === open)?.parts.find(([part]) => part === one?.part)?.[3];
    if (!one || !has) return [];
    return (["main", "accent"] as const).filter((tone) => has[tone] !== undefined).map((tone) => {
      const label = tone === "main" ? "Colour" : "Trim";
      const toned = (colour: string | undefined): Avatar => {
        const { [tone]: _, ...rest } = one;
        const next: Worn = { ...rest, ...(colour ? { [tone]: colour } : {}) };
        return { ...wears, worn: (wears.worn ?? []).map((it) => (it === one ? next : it)) };
      };
      const swatch = (colour: string | undefined, says: string) => {
        const at = `${tone} ${colour ?? ""}`;
        const key = button(colour ? "" : "As drawn", () => keeps(toned(colour), at), { class: colour ? "swatch" : "", "aria-label": says, title: says, "aria-pressed": String(one[tone] === colour) });
        if (colour) key.style.setProperty("--swatch", colour);
        made.set(at, key);
        return key;
      };
      return el("div", { class: "wardrobe-tones", role: "group", "aria-label": label }, el("span", { class: "quiet" }, label), swatch(undefined, `${label} as drawn`), ...parts.swatches.map((colour, nth) => swatch(colour, `${label} ${nth + 1}`)));
    });
  }

  function draw(at?: string): void {
    const made = new Map<string, HTMLElement>();
    const key = (id: string, label: string, run: () => unknown, attributes: Record<string, string | undefined> = {}) => {
      const one = button(label, run, attributes);
      made.set(id, one);
      return one;
    };
    const things: [id: string, title: string][] = [["fur", "Fur"], ...parts.slots.map(({ slot, title }): [string, string] => [slot, title]), ["glow", "Light"]];
    const pictured = (address: string, look?: string) => {
      // A picture's address is its own to have, and is put there as one: it is drawn of the shapes of the build alone.
      const one = el("img", { class: look, alt: "", draggable: "false" });
      one.src = address;
      return one;
    };
    const picture = pictured(faceOf(parts, name, true, whole.avatar), "face wardrobe-face");
    const title = things.find(([id]) => id === open)?.[1] ?? "";
    element.replaceChildren(
      el("div", { class: "wardrobe-head" },
        picture,
        el("div", { class: "what" }, el("p", {}, el("strong", {}, name), el("span", { class: "quiet", role: "status" }, whole.avatar ? " Avatar, as you chose it" : " Avatar, by their name")), key("shuffle", "Shuffle", () => keeps(shuffled(parts), "shuffle"))),
        el("div", { class: "acts" }, key("over", "Start over", () => keeps(undefined, "over"), { class: "quiet", disabled: whole.avatar ? undefined : "" }), key("done", "Done", done)),
      ),
      el("div", { class: "wardrobe-things", role: "group", "aria-label": "What to change" }, ...things.map(([id, label]) => key(`thing ${id}`, label, () => {
        open = id;
        draw(`thing ${id}`);
      }, { "aria-pressed": String(id === open) }))),
      el("div", { class: "wardrobe-choices", role: "group", "aria-label": title }, ...choices().map((choice) => {
        const one = key(`choice ${choice.title}`, "", () => keeps(choice.with, `choice ${choice.title}`), { "aria-pressed": String(choice.is) });
        // A part is shown by itself, and named to whoever does not see it. The colours of a character and its light are seen on the face.
        const shown = choice.part ? partOf(parts, name, choice.with.worn?.find((it) => it.slot === open) ?? choice.part, choice.with) : choice.title === "None" ? undefined : faceOf(parts, name, true, choice.with);
        if (shown) one.replaceChildren(pictured(shown));
        else one.textContent = choice.title;
        one.setAttribute("aria-label", choice.title);
        one.setAttribute("title", choice.title);
        return one;
      })),
      ...tones(made),
    );
    // What was pressed is drawn anew, and may be nothing to press now.
    const pressed = at === undefined ? undefined : made.get(at);
    if (at !== undefined) focuses(pressed && !pressed.hasAttribute("disabled") ? pressed : made.get("done"));
  }

  draw();
  return element;
}
