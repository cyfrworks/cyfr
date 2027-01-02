// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The face of one of the crew, as its person chooses it: a slot at a time,
// from the parts and colours CYFR comes with. Each choice is kept by the home
// at once (`avatar` of `crew.set`), which holds it to what it ships: nothing
// is drawn here that the home did not take. *Shuffle* draws one by chance,
// *Start over* gives the face back to the name, and *As it was* has the one
// again that stood when the wardrobe was opened, until its person is done.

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
/** One of `all` by chance, each as likely as any other: a number that would make the first of them likelier is drawn again. */
function any<One>(all: readonly One[]): One {
  const even = Math.floor(0x1_0000_0000 / all.length) * all.length;
  for (;;) {
    const [drawn = 0] = crypto.getRandomValues(new Uint32Array(1));
    if (drawn < even) return all[drawn % all.length] as One;
  }
}

/** `whole` as `crew.set` takes it, wearing `avatar`: all else of it stays as its person chose it. */
export function wearing({ name, title, revision, release, text, tools, brain, retired }: Whole, avatar: Avatar | undefined) {
  return { name, seen: revision, ...(title === undefined ? {} : { title }), ...(text === undefined ? { release: release.revision } : { text }), ...(tools ? { tools } : {}), ...(brain ? { brain } : {}), ...(retired ? { retired } : {}), ...(avatar ? { avatar } : {}) };
}

/** A face by chance: every slot that is never empty filled, and about half of the others. */
function shuffled({ furs, glows, slots }: Parts): Avatar {
  const worn = slots.flatMap(({ slot, always, parts }) => {
    const part = any(always ? parts : [...parts, ...parts.map(() => undefined)]);
    return part ? [{ slot, part: part[0] }] : [];
  });
  return { palette: any(furs)[0], glow: any(glows)[0], worn };
}

/**
 * The wardrobe of `name`, opened on what they wear now. `done` is told once its person is through with it.
 */
export async function wardrobe({ kernel }: Ground, page: Page, name: string, done: () => void): Promise<HTMLElement | undefined> {
  const look = async (): Promise<Whole> => (await kernel.call("crew.inspect", { name })).crew.crew;
  const read = await page.does(async () => [await look(), await drawings()] as const, "The avatars couldn’t be read.");
  if (!read) return undefined;
  let [whole] = read;
  const [, parts] = read;
  /** What they wore as this was opened. */
  const was = whole.avatar;
  /** What they are called, which is what its person reads: the name they are known by is shown to nobody. */
  const called = () => whole.title ?? name;
  const element = el("section", { class: "wardrobe", "aria-label": `The avatar of ${called()}` });
  /** Which of the things to choose is open: the colours of the character, a slot, or the light. */
  let open = "fur";
  /** The keys as they are drawn now, by what each is. */
  let keys = new Map<string, HTMLElement>();
  /** Nothing is sent while the last is on its way. */
  let isBusy = false;

  /**
   * `chosen` whole, in the order of the slots, and by the name where nobody chose. What was chosen and the drawings have no
   * more is left out: it is not drawn, and the next choice is sent without it.
   */
  const held = (chosen: Avatar | undefined): Avatar => {
    const named = byName(parts, name);
    if (!chosen) return named;
    const has = (all: readonly (readonly [string, ...unknown[]])[], called: string | undefined) => (called !== undefined && all.some(([one]) => one === called) ? called : undefined);
    const worn = parts.slots.flatMap(({ slot, always, parts: of }) => {
      const kept = chosen.worn?.find((it) => it.slot === slot && of.some(([part]) => part === it.part));
      const one = kept ?? (always ? named.worn?.find((it) => it.slot === slot) : undefined);
      if (!one) return [];
      const [main, accent] = [has(parts.swatches, one.main), has(parts.swatches, one.accent)];
      return [{ slot, part: one.part, ...(main ? { main } : {}), ...(accent ? { accent } : {}) }];
    });
    const [palette, glow] = [has(parts.furs, chosen.palette) ?? named.palette, has(parts.glows, chosen.glow)];
    return { ...(palette === undefined ? {} : { palette }), ...(glow ? { glow } : {}), worn };
  };
  /** What they wear. */
  const now = (): Avatar => held(whole.avatar);
  /** `avatar` with what it wears in the order of the slots, as the home keeps it. */
  const ordered = (avatar: Avatar): Avatar => ({ ...avatar, ...(avatar.worn ? { worn: parts.slots.flatMap(({ slot }) => avatar.worn?.filter((it) => it.slot === slot) ?? []) } : {}) });

  /** Whether they wear what they wore as this was opened, as far as it can be drawn. */
  const isAsItWas = (): boolean => (whole.avatar === undefined) === (was === undefined) && JSON.stringify(ordered(now())) === JSON.stringify(ordered(held(was)));

  /** Has the home keep `avatar`, or none, and shows what it took. */
  async function keeps(avatar: Avatar | undefined, at: string): Promise<void> {
    if (isBusy) return;
    isBusy = true;
    avatar = avatar && ordered(avatar);
    const answer = await page.does(() => kernel.call("crew.set", wearing(whole, avatar)), "That avatar wasn’t saved. Choose again.");
    isBusy = false;
    if (answer && "changed" in answer) {
      page.say(`${called()} was changed elsewhere, so nothing was saved. Choose again.`);
      whole = (await page.does(look, "They couldn’t be read again.")) ?? whole;
    } else if (answer) {
      const { avatar: _, ...rest } = whole;
      whole = { ...rest, revision: answer.set.revision, ...(avatar ? { avatar } : {}) };
    }
    wears(name, whole.avatar);
    draw(at);
  }

  /** What there is to choose of the open thing, each as the face would be with it. */
  function choices(): Choice[] {
    const wears = now();
    const worn = wears.worn ?? [];
    if (open === "fur") return parts.furs.map(([palette, title]) => ({ title, is: wears.palette === palette, with: { ...wears, palette } }));
    if (open === "glow") return parts.glows.map(([glow, title]) => ({ title, is: (wears.glow ?? parts.glows[0]?.[0]) === glow, with: { ...wears, glow } }));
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
      const swatch = (called: string | undefined, colour: string | undefined, says: string) => {
        const at = `${tone} ${called ?? ""}`;
        const key = button(colour ? "" : "As drawn", () => keeps(toned(called), at), { class: colour ? "swatch" : "", ...(colour ? {} : { "aria-label": says }), title: says, "aria-pressed": String(one[tone] === called) });
        if (colour) key.style.setProperty("--swatch", colour);
        made.set(at, key);
        return key;
      };
      return el("div", { class: "wardrobe-tones", role: "group", "aria-label": label }, el("div", { class: "quiet" }, label), swatch(undefined, undefined, `${label} as drawn`), ...parts.swatches.map(([called, title, colour]) => swatch(called, colour, `${label}: ${title}`)));
    });
  }

  function draw(at?: string): void {
    // Where the keyboard is as this is drawn: at one of these keys, lost to the page by an earlier drawing, or somewhere its person went.
    const focused = document.activeElement;
    const stood = [...keys].find(([, one]) => one === focused)?.[0];
    const isElsewhere = stood === undefined && focused !== null && focused !== document.body && !element.contains(focused);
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
        el("div", { class: "what" }, el("p", {}, el("strong", {}, called()), el("span", { class: "quiet", role: "status" }, whole.avatar ? " Avatar, as you chose it" : " Avatar, by their name")), key("shuffle", "Shuffle", () => keeps(shuffled(parts), "shuffle"))),
        el("div", { class: "acts" },
          key("was", "As it was", () => keeps(was && held(was), "was"), { class: "quiet", disabled: isAsItWas() ? "" : undefined }),
          key("over", "Start over", () => keeps(undefined, "over"), { class: "quiet", disabled: whole.avatar ? undefined : "" }),
          key("done", "Done", done),
        ),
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
        // One that is a picture is called by its title alone: a label besides would have it said twice.
        if (!shown) one.setAttribute("aria-label", choice.title);
        one.setAttribute("title", choice.title);
        return one;
      })),
      ...tones(made),
    );
    keys = made;
    // Whoever went on meanwhile keeps the keyboard where they went: on another page's field, or at another key here, as it is drawn anew.
    if (at === undefined || isElsewhere) return;
    // What was pressed is drawn anew, and may be nothing to press now. After Start over that is the way back to the face, and else what changes nothing by itself.
    const stays = made.get(stood ?? at);
    const next = stays && !stays.hasAttribute("disabled") ? stays : at === "over" && !made.get("was")?.hasAttribute("disabled") ? made.get("was") : made.get(`thing ${open}`);
    focuses(next);
  }

  // A key that is held presses nothing here: each press is a choice the home keeps.
  element.addEventListener("keydown", (event) => void (event.repeat && (event.key === "Enter" || event.key === " ") && event.preventDefault()));
  draw();
  return element;
}
