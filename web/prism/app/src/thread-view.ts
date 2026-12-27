// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A thread on a screen: what was said, the cards placed in it, what is
// said next, and how the thread itself is kept. A card of a thread is its
// Aqua's content: what a person does with one is an ordinary call, and a
// look-alike of the kernel's own cards settles nothing.

import { Pictures, fromBase64, isPicture, textOf, toBase64 } from "./blobs.ts";
import { type View, button, el, icon, sure } from "./dom.ts";
import type { Attachment } from "./gen/message.ts";
import type { Attached, PlacedCard, Thread as Listed } from "./gen/thread.ts";
import { drawn } from "./markdown.ts";
import { type Ground, bytes, facts, row, when } from "./parts.ts";
import { FILE_BYTES, type Item, type Said, type State, Thread, attachment, isShared, why } from "./thread.ts";

/** The most files a message carries. */
const FILES = 2;

/** What the threads' list says of the one that is shown, and hears of it. */
export interface Kept {
  /** Today's has none until something is said in it. */
  listed?: Listed;
  /** What a shared one is called, where this page knows. */
  title?: string;
  /** Something was said in a thread nobody had named: this is it. */
  known(thread: string): void;
  /** It was renamed, put away or left. */
  changed(change: { title?: string; gone?: true }): void;
}

/** A thread's view. Today's is shown before it is known which thread it is, and is told once it is. */
export interface ThreadView extends View {
  adopt(thread: string): void;
}

export function threadView(ground: Ground, kept: Kept, named?: string): ThreadView {
  const { kernel, people } = ground;
  const said = el("ol", { class: "said", "aria-label": "Messages", "aria-live": "polite" });
  const turn = el("p", { class: "turn", role: "status" });
  const trouble = el("p", { class: "trouble", role: "alert" });
  const body = el("textarea", { rows: "2", placeholder: "Say something to your Aqua", "aria-label": "Message" });
  const files = el("input", { type: "file", multiple: "", "aria-label": "Attach files", hidden: "" });
  const chosen = el("div", { class: "chosen", hidden: "" });
  const aside = el("input", { type: "checkbox" });
  const send = button("Send", say, { class: "send" });
  const stop = button("Stop", () => void thread.stop(), { hidden: "" });
  const pictures = new Pictures();
  /** The bytes of what was attached here, by the message that carried them: they are shown as they were, and not read back. */
  const sentHere = new Map<string, Attachment[]>();
  let attached: Attachment[] = [];
  /** Each thing in the thread as it is drawn: what did not change is not drawn anew. */
  let shown = new Map<number, { item: Item; element: HTMLElement }>();
  let known = named;
  /** Nobody looks at it any more: a picture that comes now would be let go by nobody. */
  let over = false;

  const thread = new Thread(kernel, draw, named, people.me?.person);
  if (isShared(named)) body.placeholder = "Say something to everyone here";

  function draw(state: State): void {
    if (state.thread && !known) kept.known((known = state.thread));
    // Read while it is at its end, a thread stays there. One that was scrolled back stays where it is.
    const follows = said.scrollHeight - said.scrollTop - said.clientHeight < 48;
    const now = new Map(state.items.map((item) => [item.place, shown.get(item.place)?.item === item ? (shown.get(item.place) as { item: Item; element: HTMLElement }) : { item, element: drawItem(item) }]));
    const isNew = now.size !== shown.size || [...now].some(([place, held]) => shown.get(place) !== held);
    shown = now;
    if (isNew) said.replaceChildren(...[...now.values()].map(({ element }) => element));
    if (isNew && follows) said.lastElementChild?.scrollIntoView({ block: "end" });
    const does = thread.working ? "Your Aqua is working…" : state.turn?.state === "failed" ? "Your Aqua could not answer." : "";
    turn.textContent = [state.elsewhere, does].filter(Boolean).join(" ");
    trouble.textContent = state.trouble ?? "";
    send.disabled = state.sending;
    stop.hidden = !thread.working;
  }

  const drawItem = (item: Item) => ("said" in item ? drawSaid(item.said) : drawCard(item.card));

  function drawSaid(message: Said): HTMLElement {
    const { id, mine, author, at, attachments = [] } = message;
    const cls = mine ? "mine" : author && "home" in author ? "home" : "theirs";
    const by = isShared(known) && !mine ? el("span", { class: "by" }, people.by(author)) : undefined;
    const here = sentHere.get(id) ?? [];
    const with_ = attachments.map((file, nth) => drawFile(file, id, nth, here[nth]?.base64));
    // What a person wrote is shown as they wrote it. What an Aqua wrote is Markdown.
    const what = mine || !author || "person" in author ? [message.body] : drawn(message.body, ground.asks);
    const attributes = { class: cls, title: [people.by(author), when(at)].filter(Boolean).join(", ") };
    return el("li", attributes, by, ...what, ...with_, icon("Copy", "copy", () => ground.asks.copy(message.body)));
  }

  /** One file of a message's: what it is, itself once its person asks to see it, and the way to save it. */
  function drawFile(file: Attached, message: string, index: number, bytesHere?: string): HTMLElement {
    const { name, media_type, size } = file;
    const element = el("figure", {});
    const save = button("Save", () => asked(() => kernel.download({ kind: "attachment", thread: known as string, message, index }), "That file could not be saved."));
    const label = el("figcaption", { class: "file" }, `${name}, ${bytes(size)} `, save);
    const show = button("Show", async () => {
      show.disabled = true;
      const read = await asked(() => attachment(kernel, { thread: known as string, message, index }, () => over), "That file could not be read.");
      show.disabled = false;
      if (read) shows(read);
    });
    // A picture is shown as one, and all else as the text it is: nothing in a file is run, followed or drawn as a page.
    const shows = (whole: Uint8Array<ArrayBuffer>) => {
      show.remove();
      element.replaceChildren(isPicture(media_type) ? pictures.show(whole, media_type, name) : el("pre", {}, textOf(whole) ?? "It is no text and no picture this page shows. Save it to open it elsewhere."), label);
    };
    element.append(label);
    if (bytesHere !== undefined && isPicture(media_type)) shows(fromBase64(bytesHere));
    else label.append(show);
    return element;
  }

  /** What `does` comes to, or nothing where it was refused, which is said. */
  async function asked<Done>(does: () => Promise<Done>, otherwise: string): Promise<Done | undefined> {
    trouble.textContent = "";
    try {
      return await does();
    } catch (error) {
      trouble.textContent = why(error, otherwise);
      return undefined;
    }
  }

  function drawCard(card: PlacedCard): HTMLElement {
    const { title, text, ...rest } = card.content;
    const heading = typeof title === "string" ? title : card.kind;
    return el(
      "li",
      { class: "card", "aria-label": `Card: ${heading}` },
      el("span", { class: "by" }, `${people.by(card.author)}: ${card.kind}`),
      el("strong", {}, heading),
      ...(typeof text === "string" ? drawn(text, ground.asks) : []),
      Object.keys(rest).length > 0 && facts(rest),
      card.acted && el("p", { class: "quiet" }, `${card.acted.act}, by ${people.name(card.acted.by)}`),
      card.acts.length > 0 && el("div", { class: "acts" }, ...card.acts.map((act) => button(act, () => thread.act(card, act)))),
    );
  }

  async function say(): Promise<void> {
    const text = body.value;
    const carried = attached;
    if (text.trim() === "" && carried.length === 0) return;
    body.value = "";
    attach([]);
    const id = await thread.send(text, carried, aside.checked);
    if (id !== undefined) {
      // What is said next is said to everyone again, unless its person says otherwise.
      aside.checked = false;
      return void (carried.length > 0 && sentHere.set(id, carried));
    }
    // What was not said is not lost: it is there to be said again.
    if (body.value === "") body.value = text;
    if (attached.length === 0) attach(carried);
  }
  body.addEventListener("keydown", (event) => {
    if (event.key === "Enter" && !event.shiftKey && !event.isComposing) {
      event.preventDefault();
      void say();
    }
  });

  function attach(files: Attachment[]): void {
    attached = files;
    chosen.hidden = files.length === 0;
    chosen.replaceChildren(...files.map((file) => button(`${file.name} ×`, () => attach(attached.filter((held) => held !== file)), { "aria-label": `Take ${file.name} off` })));
  }
  files.addEventListener("change", async () => {
    const picked = [...(files.files ?? [])];
    files.value = "";
    const tooBig = picked.find(({ size }) => size > FILE_BYTES);
    if (tooBig) return void (trouble.textContent = `${tooBig.name} is over ${bytes(FILE_BYTES)}, the most a message carries. Put it among your files instead.`);
    if (attached.length + picked.length > FILES) return void (trouble.textContent = `A message carries ${FILES} files at most.`);
    const read = await Promise.all(picked.map(async (file) => ({ name: file.name, media_type: file.type || "application/octet-stream", base64: toBase64(new Uint8Array(await file.arrayBuffer())) })));
    attach([...attached, ...read]);
  });

  const title = named === undefined || kept.listed?.kind === "daily" ? undefined : (kept.listed?.title ?? kept.title ?? "Shared thread");
  const heading = title === undefined ? el("h1", {}, "Today") : el("h1", {}, title);
  const canvas = button("Canvas", () => (known ? ground.go({ page: "canvas", thread: known }) : void (trouble.textContent = "Say something first: a canvas draws what is in a thread.")));
  const element = el(
    "section",
    { class: "thread" },
    el("header", {}, heading, canvas, title !== undefined && manage(ground, kept, named as string, title, (sentence) => void (trouble.textContent = sentence))),
    said,
    turn,
    trouble,
    chosen,
    el("div", { class: "composer" }, files, icon("Attach files", "attach", () => files.click()), body, send, stop),
    isShared(named) && el("label", { class: "aside" }, aside, " To your Aqua alone"),
  );
  return {
    element,
    adopt: (of) => thread.adopt(of),
    end() {
      over = true;
      thread.end();
      pictures.end();
    },
  };
}

/** How a thread is kept: its name, whether it is put away, and who sits in it. */
function manage(ground: Ground, kept: Kept, thread: string, title: string, say: (sentence: string) => void): HTMLElement {
  const { kernel, people } = ground;
  const shared = isShared(thread);
  const does = async (run: () => Promise<unknown>, then: () => void) => {
    say("");
    try {
      await run();
      then();
    } catch (error) {
      say(why(error, "That could not be done."));
    }
  };
  const name = el("input", { "aria-label": "Title", maxlength: "120", value: title });
  const update = (change: { title?: string; archived?: boolean; aqua_listens?: boolean }) => (shared ? kernel.call("shared_thread.update", { thread, ...change }) : kernel.call("thread.update", { thread, ...change }));
  const rename = button("Rename", () => name.value.trim() !== "" && does(() => update({ title: name.value.trim() }), () => kept.changed({ title: name.value.trim() })));
  const archived = kept.listed?.archived === true;
  const putAway = button(archived ? "Bring back" : "Put away", () => does(() => update({ archived: !archived }), () => kept.changed({ gone: true })));
  const seats = el("div", { class: "rows" });
  const read = () =>
    does(async () => {
      const seated: string[] = [];
      for (let more = true; more; ) {
        const after = seated.at(-1);
        const { people: page } = await kernel.call("shared_thread.people", { thread, ...(after ? { after } : {}) });
        for (const one of page.people) {
          people.learn(one);
          seated.push(one.person);
        }
        more = page.more && page.people.length > 0;
      }
      seats.replaceChildren(
        ...seated.map((person) => {
          const isMe = person === people.me?.person;
          const leaves = () => does(() => kernel.call("shared_thread.remove", { thread, person }), () => (isMe ? kept.changed({ gone: true }) : void read()));
          return row(people.name(person), "", sure(isMe ? "Leave" : "Remove", leaves));
        }),
      );
    }, () => {});
  const person = el("input", { "aria-label": "Who to seat, by their id here", placeholder: "usr_…" });
  const add = button("Add someone", () => person.value.trim() !== "" && does(() => kernel.call("shared_thread.add", { thread, person: person.value.trim() }), () => (void read(), void (person.value = ""))));
  const listens = (on: boolean) => button(on ? "Have your Aqua listen" : "Stop your Aqua listening", () => does(() => update({ aqua_listens: on }), () => say(on ? "Your Aqua listens here." : "Your Aqua listens here no more.")));
  const folded = el(
    "details",
    { class: "manage" },
    el("summary", {}, shared ? "People and settings" : "Settings"),
    el("div", { class: "acts" }, name, rename, putAway),
    ...(shared ? [el("p", { class: "quiet" }, "Everyone seated here is equal: anyone may rename it, seat someone or take a seat away."), seats, el("div", { class: "acts" }, person, add), el("div", { class: "acts" }, listens(true), listens(false))] : []),
  );
  // Who sits here is read once somebody looks.
  if (shared) folded.addEventListener("toggle", () => folded.open && void read());
  return folded;
}
