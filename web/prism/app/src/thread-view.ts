// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A thread on a screen: what was said, the cards placed in it, what is
// said next, its canvas beside all that, and how the thread itself is kept.
// A card of a thread is its Aqua's content: what a person does with one is
// an ordinary call, and a look-alike of the kernel's own cards settles
// nothing. What a person picks out on the canvas goes with their next words.

import { Pictures, fromBase64, isPicture, textOf, toBase64 } from "./blobs.ts";
import { type CanvasView, canvasView } from "./canvas/board.ts";
import { LIGHTS, type Spoken } from "./canvas/landmarks.ts";
import { canvasPort } from "./canvas/port.ts";
import { Cards, cardView } from "./cards.ts";
import { type View, button, copyButton, el, floating, icon, sure } from "./dom.ts";
import { aquaFace, brew, symbol } from "./icons.ts";
import type { Attachment, Pointing } from "./gen/message.ts";
import type { Attached, PlacedCard, Thread as Listed, Unanswered } from "./gen/thread.ts";
import { Refused } from "./kernel.ts";
import { drawn } from "./markdown.ts";
import { Choices, type Ground, bytes, facts, picker, row, when } from "./parts.ts";
import { Draft, FILE_BYTES, type Item, type Said, type State, Thread, attachment, hasMessage, isShared, why } from "./thread.ts";
import type { Answers } from "./threads.ts";
import { messageSendHasWords } from "./gen/message.ts";
import { UNANSWERED } from "./unanswered.ts";
import { titled as asTitled } from "../../shared/src/names.ts";

/** The most files a message carries. */
const FILES = 2;

/** What is told of the messages while they are out of sight. */
const NEWS = { waiting: "Your Aqua is waiting for an answer", working: "Your Aqua is working", new: "New messages" };

/** Whether the messages have a place of their own beside the canvas, or lie over it: as chosen in one thread, the next one opens. */
let pinned = true;

/** What the threads' list knows of one: each a thing of its own. */
export interface Known {
  /** Today's has none until something is said in it. */
  listed?: Listed;
  /** What whoever sits in a shared one titled it, where this page knows and anyone did. */
  title?: string;
  /** Of a thread of two people: who the other one is. */
  with?: string;
  /** Of a shared one, where this page knows: whether it is two people's or a group's. */
  kind?: "group" | "pair";
}

/** What the threads' list says of the one that is shown, and hears of it. */
export interface Kept extends Known {
  /** This page opened the thread just made by its own create call. */
  fresh?: true;
  /** Something was said in a thread nobody had named: this is it. */
  known(thread: string): void;
  /** What the list says of it is of before, or could not be read: it is to be read again. */
  stale?(): void;
  /** It was renamed, put away or left, or who sits in it is another: the list says it as it is now. */
  changed(change: { title?: string; gone?: true }): void;
}

/** One thing of a thread as it is drawn, and what ends with it. */
type Shown = View & { item: Item };

/** A thread's view. Today's is shown before it is known which thread it is, and is told once it is. */
export interface ThreadView extends View {
  adopt(thread: string): void;
  reach(live: boolean, restarted: boolean): void;
  restoreDraft(draft: string): void;
  rename(title: string): void;
  /** What the list of threads says of this one was read again, or is being read: nothing is sent until it is known who answers. */
  relist(known: Known, answers: Answers): void;
}

export function threadView(ground: Ground, kept: Kept, named?: string, live = true, drafts = new Draft(ground.kernel)): ThreadView {
  const { kernel, people } = ground;
  const said = el("ol", { class: "said", "aria-label": "Messages", "aria-live": "polite" });
  const blank = el("div", { class: "message-empty", hidden: "" }, symbol("threads"), el("strong", {}, "No messages yet"),
    el("p", {}, isShared(named) ? "Send the first message to everyone here." : "Send a message to start working with your Aqua."),
  );
  const history = el("p", { class: "message-empty quiet", role: "status", hidden: "" });
  // The journal has no end-of-replay notice. Only a fresh create confirms an empty thread.
  let empty = kept.fresh === true;
  const flask = brew();
  const turnWords = el("span");
  let answers: Answers = "known";
  /** The turn for which its row was read again. */
  let relisted: string | undefined;
  /** Where its person goes to have their Aqua answer again. */
  const turnWay = el("span");
  const turn = el("p", { class: "turn", role: "status", hidden: "" }, flask, turnWords, turnWay);
  const trouble = el("p", { class: "trouble", role: "alert" });
  /** Why nothing can be sent just now, though it can be written. */
  const waits = el("p", { class: "waits quiet", role: "status", hidden: "" });
  const body = el("textarea", { rows: "2", placeholder: "Say something to your Aqua", "aria-label": "Message" });
  const files = icon("Attach files", "attach", chooseFiles);
  const chosen = el("div", { class: "chosen", hidden: "" });
  const aside = el("input", { type: "checkbox" });
  const send = button("Send", say, { class: "send" });
  const stop = button("Stop", () => void thread.stop(), { hidden: "" });
  const pictures = new Pictures();
  /** The bytes of what was attached here, by the message that carried them: they are shown as they were, and not read back. */
  const sentHere = new Map<string, Attachment[]>();
  let attached: Attachment[] = [];
  /** Each thing in the thread as it is drawn: what did not change is not drawn anew. */
  let shown = new Map<number, Shown>();
  /** The thread's cards, once it is known which thread this is: the thread and its canvas draw the same ones. */
  let cards: Cards | undefined;
  let known = named;
  /** Nobody looks at it any more: a picture that comes now would be let go by nobody. */
  let over = false;
  /** The thread's canvas, once it is known which thread this is. */
  let canvas: CanvasView | undefined;
  /** What is picked out on the canvas, and whether its person left it out of what they say next. */
  let pointed: Pointing | undefined;
  let left = false;
  /**
   * Counts each time the person says whom their next words are for, and
   * each time what goes with them becomes another. What a sending took with
   * it is put back to rest only where neither was said anew since: an
   * answer to earlier words changes nothing of the words to come.
   */
  let toWhom = 0;
  let withWhat = 0;
  let composing = 0;
  const points = el("p", { class: "pointing quiet", role: "status", hidden: "" });
  const talk = el("section", { class: "talk", id: "thread-messages", "aria-label": "Messages" });
  const board = el("section", { class: "board", "aria-label": "Thread canvas", hidden: "" });
  /** In a hand one of the two is shown at a time, and these choose which. On a desk both stand side by side. */
  const messagesTab = button("Messages", () => shows("talk"));
  messagesTab.replaceChildren(aquaFace(), "Messages");
  const tabs = el("div", { class: "tabs", role: "group", "aria-label": "What is shown", hidden: "" }, messagesTab, button("On the canvas", () => shows("board")));
  const panes = el("div", { class: "panes", "data-shows": "talk" }, talk, board);
  /** The panel's own controls. They have no use until there is a canvas beside it. */
  const panel = el("div", { class: "pane-tools", hidden: "" });
  const pin = icon("Keep beside the canvas", "pin", () => {
    pinned = !pinned;
    keepBeside();
    canvas?.resize();
  });
  const toggle = button("Hide messages", () => {
    keepMessages(panes.hasAttribute("data-canvas-wide"));
    canvas?.resize();
    toggle.focus();
  }, { class: "pane-toggle", "aria-controls": "thread-messages" });
  const outlined = button("Outline", () => {
    if (outline(!board.hasAttribute("data-outlined"))) canvas?.element.querySelector<HTMLElement>(".cv-outline ul")?.focus();
  }, { class: "outline-toggle", title: "Everything on this canvas, by name", "aria-expanded": "false" });
  outlined.replaceChildren(symbol("list"), el("span", {}, "Outline"));
  board.addEventListener("keydown", (event) => {
    if (event.key !== "Escape" || !board.hasAttribute("data-outlined") || !(event.target as Element).closest(".cv-outline, .cv-bar")) return;
    outline(false);
    outlined.focus();
  });

  /** The bar of the canvas's own controls, where the way to the outline stands, and the way back to messages that are hidden. */
  const bar = () => canvas?.element.children[0];

  function outline(open: boolean): boolean {
    board.toggleAttribute("data-outlined", open);
    outlined.setAttribute("aria-expanded", String(open));
    return open;
  }

  function keepBeside(): void {
    panes.toggleAttribute("data-pinned", pinned);
    pin.setAttribute("aria-pressed", String(pinned));
    pin.setAttribute("title", pinned ? "Beside the canvas: press to lay it over the canvas" : "Over the canvas: press to keep it beside the canvas");
  }

  function keepMessages(open: boolean): void {
    const label = open ? "Hide messages" : "Show messages";
    panes.toggleAttribute("data-canvas-wide", !open);
    toggle.setAttribute("aria-expanded", String(open));
    toggle.replaceChildren(symbol(open ? "close" : "threads"), el("span", {}, label));
    if (open) panel.append(toggle);
    else bar()?.prepend(toggle);
    looked();
  }

  /** Whether the messages are out of sight, with the canvas in their place. */
  const isAway = () => (ground.posture() === "hand" ? panes.getAttribute("data-shows") === "board" : panes.hasAttribute("data-canvas-wide"));
  /** That the thread's cards are followed no more is said over the messages, and over the canvas while those are out of sight. */
  function tellStopped(): void {
    if (!cards) return;
    const pane = isAway() ? canvas?.element.querySelector(".cv-banner") : talk;
    // Where it stands already it is left: put there anew it would be read out again, and lose the keyboard.
    if (cards.stopped.parentElement === pane) return;
    if (pane === talk) talk.prepend(cards.stopped);
    else pane?.append(cards.stopped);
  }

  /** The newest that was drawn while the messages were in sight. */
  let read = 0;
  /** Says at the way back to the messages what goes on there while they are out of sight. */
  function tellNews(): void {
    const { items, turn } = thread.state;
    const last = items.at(-1)?.place ?? 0;
    const away = isAway();
    if (!away) read = Math.max(read, last);
    const news = !away ? undefined : turn?.state === "waiting" ? "waiting" : thread.working ? "working" : last > read ? "new" : undefined;
    for (const way of [toggle, messagesTab]) {
      if (news) way.setAttribute("data-news", news);
      else way.removeAttribute("data-news");
      if (news) way.setAttribute("aria-description", NEWS[news]);
      else way.removeAttribute("aria-description");
    }
    toggle.setAttribute("title", news ? NEWS[news] : (toggle.textContent ?? ""));
  }

  /** The messages may have come into sight or gone out of it: by a press, or because the window is a hand's now, or a desk's. */
  function looked(): void {
    tellNews();
    tellStopped();
  }

  function shows(pane: "talk" | "board"): void {
    panes.setAttribute("data-shows", pane);
    for (const [nth, tab] of [...tabs.children].entries()) tab.setAttribute("aria-pressed", String((nth === 0) === (pane === "talk")));
    looked();
    canvas?.resize();
  }

  const thread = new Thread(kernel, draw, named, people.me?.person, live, drafts);
  function updateSend(sending = thread.state.sending): void {
    send.disabled = sending || answers !== "known" || !hasMessage(body.value, attached);
  }

  function audience(): void {
    if (!isShared(named)) return;
    body.setAttribute("placeholder", aside.checked ? "Ask your Aqua privately" : "Say something to everyone here");
  }

  function showHistory(state: State): void {
    const hasItems = state.items.length > 0;
    if (hasItems || state.turn !== undefined) empty = false;
    blank.hidden = !live || !empty;
    history.hidden = hasItems || !blank.hidden || state.trouble !== undefined;
    history.textContent = history.hidden ? "" : live
      ? "Messages appear here as your CYFR sends them."
      : "Earlier messages are out of reach.";
  }

  audience();

  /** What goes with the next words is said above them, with the way to leave it out. */
  function pointing(to: Pointing | undefined, by: "hand" | "home" = "hand"): void {
    // What left the canvas is taken out of what goes with the next words. Where nothing goes with them, because it was sent or left out, nothing is put there by it.
    if (by === "home" && (pointed === undefined || left)) return;
    // Only its person's own doing is a new choice of what goes with their words: what the home took away is still what they chose, less what is gone, and goes to rest with the words it was sent with.
    if (by === "hand") withWhat++;
    [pointed, left] = [to, false];
    const many = to?.nodes.length ?? 0;
    points.hidden = many === 0;
    points.replaceChildren(...(many === 0 ? [] : [
      symbol("canvas"), el("span", {}, el("strong", {}, "Pointing"), ` · ${many === 1 ? "1 Canvas item" : `${many} Canvas items`}`),
      button("Leave it out", leaveOut, { "aria-label": "Leave it out of the next message" }),
    ]));
    canvas?.attached(many > 0);
  }

  /** What is picked out stays picked out, and does not go with the next words. */
  function leaveOut(): void {
    withWhat++;
    left = points.hidden = true;
    canvas?.attached(false);
  }

  /** Whether words are an Aqua's or the home's, and so Markdown. What a person wrote is shown as they wrote it. */
  const isMarkdown = ({ mine, author }: Said): boolean => !mine && author !== undefined && !("person" in author);
  const spokenText = ({ body, attachments }: Said): string =>
    messageSendHasWords(body) ? body : (attachments?.length ? `Attached ${attachments.map(({ name }) => name).join(", ")}.` : "");

  /** The newest of what stands in the thread, as a world tells it. */
  const spoken = (): Spoken[] =>
    thread.state.items.slice(-LIGHTS).map((item) => ("said" in item ? { id: String(item.place), who: item.said.mine ? "You" : people.by(item.said.author), says: spokenText(item.said), ...(isMarkdown(item.said) ? { isMarkdown: true } : {}), ...(item.said.at === undefined ? {} : { at: item.said.at }) } : { id: String(item.place), who: people.by(item.card.author), says: item.card.title, at: item.card.at }));

  /** Shows a message where it stands among the others, wherever they were. */
  function showMessage(id: string): void {
    keepMessages(true);
    shows("talk");
    const element = shown.get(Number(id))?.element;
    if (!element) return;
    element.setAttribute("tabindex", "-1");
    element.scrollIntoView({ block: "center" });
    element.focus({ preventScroll: true });
  }

  /** Draws the canvas of the thread this is, over the application's one way out: read, followed and written as the home has it. */
  function draws(of: string): void {
    cards = new Cards(kernel, of, live);
    canvas = canvasView({
      port: canvasPort(kernel),
      cards,
      thread: of,
      live,
      shared: isShared(of),
      name: (person) => people.name(person),
      asks: ground.asks,
      posture: ground.posture,
      appearance: ground.appearance,
      messages: spoken,
      showMessage,
      pointed: pointing,
      // Nothing is sent by it: the words are the person's to write, to their own Aqua alone, with what they asked about.
      askAqua(about) {
        pointing(about);
        toWhom++;
        aside.checked = true;
        audience();
        keepMessages(true);
        shows("talk");
        body.focus();
      },
    });
    board.replaceChildren(canvas.element);
    bar()?.append(outlined);
    board.hidden = tabs.hidden = panel.hidden = false;
    element.classList.add("drawn");
    tellStopped();
  }

  function draw(state: State): void {
    if (state.thread && !known) {
      kept.known((known = state.thread));
      draws(known);
    }
    // Read while it is at its end, a thread stays there. One that was scrolled back stays where it is.
    const follows = said.scrollHeight - said.scrollTop - said.clientHeight < 48;
    const now = new Map(state.items.map((item) => [item.place, shown.get(item.place)?.item === item ? (shown.get(item.place) as Shown) : drawItem(item)]));
    const isNew = now.size !== shown.size || [...now].some(([place, held]) => shown.get(place) !== held);
    for (const [place, held] of shown) if (now.get(place) !== held) held.end?.();
    shown = now;
    if (isNew) {
      said.replaceChildren(...[...now.values()].map(({ element }) => element));
      canvas?.spoke();
    }
    showHistory(state);
    const failed = state.turn?.why && UNANSWERED[state.turn.why];
    // Who answers this one. Who answers next is as the one it is with stands now.
    const who = state.turn?.member ?? "Your Aqua";
    const does = thread.working ? `${who} is working…` : state.turn?.state === "failed" ? [`${who} could not answer.`, failed?.says].filter(Boolean).join(" ") : "";
    const waiting = state.turn?.state === "waiting";
    // The list was read before the one it is with was retired, or brought back.
    const { turn: last } = state;
    if (kept.listed?.member !== undefined && last?.state === "working" && last.id !== relisted && (last.member === undefined) !== (kept.listed.retired === true)) {
      relisted = last.id;
      kept.stale?.();
    }
    const instead = answers === "known" && kept.listed?.retired === true && `${kept.listed.member} is retired: your Aqua answers what you say here.`;
    const notice = [state.elsewhere, instead, does].filter(Boolean).join(" ");
    const noticeChanged = turnWords.textContent !== notice;
    if (noticeChanged) {
      turnWords.textContent = notice;
      turnWay.replaceChildren(...(failed?.way ? [leads(failed.way)] : []));
    }
    turn.hidden = notice === "";
    turn.setAttribute("data-standing", waiting ? "waiting" : "");
    flask.toggleAttribute("hidden", !thread.working || waiting);
    trouble.textContent = state.trouble ?? "";
    updateSend(state.sending);
    stop.hidden = !thread.working;
    tellNews();
    // The newest line stays visible when the turn notice takes up room.
    if (follows && (isNew || noticeChanged)) said.scrollTop = said.scrollHeight;
  }

  /** A button to where something is put right. */
  function leads([label, to]: NonNullable<(typeof UNANSWERED)[Unanswered]["way"]>): HTMLElement {
    return button(label, () => (to === "credential" ? asked(() => kernel.form("secret_form"), "That form could not be opened.") : ground.go(to)));
  }

  const drawItem = (item: Item): Shown => ("said" in item ? { item, element: drawSaid(item.said) } : { item, ...drawCard(item.card) });

  function drawSaid(message: Said): HTMLElement {
    const { id, mine, author, at, attachments = [] } = message;
    const cls = mine ? "mine" : author && "home" in author ? "home" : author && "person" in author ? "peer" : "theirs";
    const by = isShared(known) && !mine ? el("span", { class: "by" }) : undefined;
    const here = sentHere.get(id) ?? [];
    const with_ = attachments.map((file, nth) => drawFile(file, id, nth, here[nth]?.base64));
    const hasWords = messageSendHasWords(message.body);
    const what = hasWords ? (isMarkdown(message) ? drawn(message.body, ground.asks) : [message.body]) : [];
    const line = el("li", { class: cls }, by, ...what, ...with_, hasWords && copyButton("Copy", () => ground.asks.copy(message.body)));
    people.says(line, () => {
      const who = mine ? "You" : people.by(author);
      if (by) by.textContent = who;
      else line.setAttribute("data-by", who);
      line.setAttribute("title", [who, when(at)].filter(Boolean).join(", "));
    });
    return line;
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

  /** A card where it was put, as the home has it now. A card is heard of in a thread that is known. */
  function drawCard(card: PlacedCard): View {
    const view = cardView(cards as Cards, card.id, { aqua: (person) => people.by({ aqua: person }), placed: { title: card.title, card_kind: card.card_kind, by: () => people.by(card.author) } });
    const attributes = { class: "card", "aria-label": `Card: ${card.title}`, title: when(card.at) };
    const element = el("li", attributes, view.element);
    people.says(element, view.named);
    return { element, end: () => view.end?.() };
  }

  async function say(): Promise<void> {
    const text = body.value;
    const carried = attached;
    // What is written stays, and is sent when its person sends it again, knowing to whom.
    if (answers !== "known" || thread.state.sending || !hasMessage(text, carried)) return;
    const draft = composing;
    body.value = "";
    attach([]);
    const [to, with_] = [toWhom, withWhat];
    const id = await thread.send(text, carried, aside.checked, left ? undefined : pointed);
    if (id !== undefined) {
      // What is said next is said to everyone again, with nothing of the canvas, unless its person says otherwise.
      // Where they have said so while these words were on their way, that is of the words to come, and stands.
      if (toWhom === to) {
        aside.checked = false;
        audience();
      }
      if (withWhat === with_) pointing(undefined);
      return void (carried.length > 0 && sentHere.set(id, carried));
    }
    // What was not said is not lost: it is there to be said again.
    if (!over && composing === draft) body.value = text;
    if (attached.length === 0) attach(carried);
    else updateSend();
  }
  aside.addEventListener("change", () => {
    toWhom++;
    audience();
  });
  body.addEventListener("input", () => {
    composing++;
    thread.editDraft(body.value);
    updateSend();
  });
  body.addEventListener("keydown", (event) => {
    if (event.key === "Enter" && !event.shiftKey && !event.isComposing) {
      event.preventDefault();
      // A key that is held says nothing more: it was pressed before what is shown by now.
      if (!event.repeat) void say();
    }
  });

  function attach(files: Attachment[]): void {
    attached = files;
    chosen.hidden = files.length === 0;
    chosen.replaceChildren(...files.map((file) => button(`${file.name} ×`, () => attach(attached.filter((held) => held !== file)), { "aria-label": `Take ${file.name} off` })));
    updateSend();
  }
  async function chooseFiles(): Promise<void> {
    files.disabled = true;
    const picked = await asked(() => kernel.pick({ accept: [], many: true }), "Files could not be picked.");
    files.disabled = false;
    if (over || !picked?.length) return;
    const empty = picked.find(({ size, bytes }) => size === 0 || bytes.byteLength === 0);
    const withBytes = empty ? picked.filter(({ size, bytes }) => size > 0 && bytes.byteLength > 0) : picked;
    const tooBig = withBytes.find(({ size }) => size > FILE_BYTES);
    if (tooBig) return void (trouble.textContent = `${tooBig.name} is over ${bytes(FILE_BYTES)}, the most a message carries. Put it among your files instead.`);
    if (attached.length + withBytes.length > FILES) return void (trouble.textContent = `A message carries ${FILES} files at most.`);
    const read = withBytes.map(({ name, media, bytes }) => ({ name, media_type: media || "application/octet-stream", base64: toBase64(new Uint8Array(bytes)) }));
    attach([...attached, ...read]);
    if (empty) trouble.textContent = `${empty.name} is empty. Choose a file with content.`;
  }

  const shared = isShared(named);
  // What someone titled it, which is never what the other of a pair is called.
  let titled = kept.listed?.title ?? kept.title;
  const heading = el("h1", {});
  const kind = el("p", {});
  const crew = el("p", { class: "quiet" });
  /** Holds a shared one's title, and under it which it is. */
  const both = el("div", { class: "thread-called" });
  const isToday = () => named === undefined || kept.listed?.kind === "daily";
  /** Says what it is called and which it is, by what is known of it by now: one that was opened by its address says it once it is read. */
  function head(): void {
    const other = kept.with === undefined ? undefined : people.name(kept.with);
    const called = isToday() ? "Today" : (titled ?? other ?? (shared ? "Shared thread" : "Thread"));
    heading.textContent = called;
    if (isToday()) heading.removeAttribute("title");
    else heading.setAttribute("title", called);
    // With whom of the crew it is, whether or not that one is there still.
    crew.textContent = kept.listed?.member ?? "";
    crew.hidden = crew.textContent === "";
    // A shared one says under its title which it is, whatever it is titled: two people's with whom, and a group that it is one. Each has its line, and what is cut of either is in its hint.
    const isPair = kept.with !== undefined || kept.kind === "pair";
    if (!isPair && kept.kind !== "group") return;
    kind.setAttribute("class", isPair ? "quiet with pair" : "quiet with");
    kind.textContent = isPair ? (other === undefined ? "Two people" : `With ${other}`) : "Group";
    kind.setAttribute("title", kind.textContent);
    if (heading.parentElement === both) return;
    heading.replaceWith(both);
    both.append(heading, kind);
  }
  people.says(heading, head);
  const presence = el("div", { class: "seated", hidden: "" });
  const tools = isToday() || named === undefined ? undefined : manage(ground, kept, named, titled ?? "", presence, live);
  const element = el(
    "section",
    { class: "thread" },
    el("header", { class: "thread-head" },
      heading.parentElement ?? heading, crew, presence,
      tools?.element, panel,
    ),
    tabs,
    panes,
  );
  function rename(title: string): void {
    titled = asTitled(title);
    head();
  }

  /** Says that nothing is sent until it is known who answers, and lets its person have that asked again where it could not be found out. */
  function wait(now: Answers): void {
    answers = now;
    waits.hidden = now === "known";
    if (now === "known") waits.replaceChildren();
    else if (now === "asked") waits.replaceChildren("Finding out who answers here…");
    else waits.replaceChildren(el("span", {}, `It could not be found out who answers here, so nothing can be sent. ${now.unknown}`), button("Try again", () => {
      body.focus();
      kept.stale?.();
    }));
  }

  talk.append(
    el("div", { class: "message-log" }, said, blank, history),
    turn,
    trouble,
    el("div", { class: "composer" },
      points, chosen, body, waits,
      el("div", { class: "compose-actions" },
        files,
        shared && el("label", { class: "aside" }, aside, " Ask my Aqua alone"),
        el("div", { class: "compose-send" }, stop, send),
      ),
    ),
  );
  flask.setAttribute("hidden", "");
  panel.append(pin);
  keepBeside();
  keepMessages(true);
  shows("talk");
  showHistory(thread.state);
  if (kept.listed?.retired) draw(thread.state);
  updateSend();
  if (known) draws(known);
  addEventListener("resize", looked);
  // What the canvas says of who drew, used or spoke is said anew with their names.
  people.says(element, () => canvas?.named());
  return {
    element,
    adopt: (of) => thread.adopt(of),
    relist({ listed, title, with: other, kind: which }, now) {
      // One that was opened by its address is called by its title once it is read.
      if (listed && !kept.listed) titled = asTitled(listed.title);
      if (listed) kept.listed = listed;
      if (which !== undefined) {
        titled = asTitled(title);
        Object.assign(kept, { with: other, kind: which });
      }
      head();
      tools?.found(isToday() ? undefined : (titled ?? ""));
      wait(now);
      draw(thread.state);
    },
    rename,
    reach(reached, restarted) {
      if (restarted) empty = false;
      live = reached;
      tools?.reach(reached, restarted);
      canvas?.reach(live, restarted);
      cards?.reach(live, restarted);
      thread.reach(live, restarted);
      showHistory(thread.state);
    },
    restoreDraft(draft) {
      if (composing !== 0) return;
      body.value = draft;
      thread.restoreDraft(draft);
      updateSend();
    },
    end() {
      over = true;
      removeEventListener("resize", looked);
      tools?.reach(false, false);
      thread.end();
      cards?.end();
      pictures.end();
      canvas?.end?.();
    },
  };
}

const AWAY = new Refused({ class: "unavailable", reason: "out_of_reach", message: "Your CYFR is out of reach.", stage: "surface" });

/** How a thread is kept: its name, whether it is put away, and who sits in it. */
function manage(ground: Ground, kept: Kept, thread: string, title: string, presence: HTMLElement, live: boolean) {
  const { kernel, people } = ground;
  const shared = isShared(thread);
  const trouble = el("p", { class: "trouble", role: "alert" });
  const feedback = el("p", { class: "feedback", role: "status" });
  const does = async (run: () => Promise<unknown>, then: () => void) => {
    trouble.textContent = feedback.textContent = "";
    try {
      await run();
      then();
    } catch (error) {
      trouble.textContent = why(error, "That could not be done.");
    }
  };
  // One that nobody titled has none to change: what it is called by meanwhile is no title.
  const name = el("input", { "aria-label": "Title", maxlength: "120", value: title, placeholder: "No title" });
  const update = (change: { title?: string; archived?: boolean; aqua_listens?: boolean }) => (shared ? kernel.call("shared_thread.update", { thread, ...change }) : kernel.call("thread.update", { thread, ...change }));
  const rename = button("Rename", () => name.value.trim() !== "" && does(() => update({ title: name.value.trim() }), () => kept.changed({ title: name.value.trim() })));
  let archived = kept.listed?.archived === true;
  const putAway = button(archived ? "Bring back" : "Put away", () => does(() => update({ archived: !archived }), () => kept.changed({ gone: true })));
  const seats = el("div", { class: "rows" });
  let seated: string[] = [];
  /** Says who sits here, by what each is called now. */
  function whoSits(): void {
    presence.replaceChildren(symbol(kept.with !== undefined || kept.kind === "pair" ? "person" : "shared"), el("span", {}, `${seated.length} here`));
    presence.setAttribute("title", seated.map((person) => people.name(person)).join(", "));
  }
  people.says(presence, whoSits);
  let reading = 0;
  const seatStatus = el("p", { class: "quiet", role: "status" });
  const again = button("Try again", () => read(), { hidden: "" });
  /** Whether it is two people's, by what is known now: one that was opened by its address says so only once the list of threads was read. */
  const isPair = () => kept.with !== undefined || kept.kind === "pair";
  /** Each who sits here, and the way to end their seat, which two people's thread has not: it stays theirs. */
  function drawSeats(): void {
    seats.replaceChildren(
      ...seated.map((person) => {
        const isMe = person === people.me?.person;
        const leaves = () => does(() => kernel.call("shared_thread.remove", { thread, person }), () => (isMe ? kept.changed({ gone: true }) : (read(), kept.changed({}))));
        const who = el("span", {});
        people.says(who, () => void (who.textContent = people.name(person)));
        return row(who, "", !isPair() && sure(isMe ? "Leave" : "Remove", leaves));
      }),
    );
  }
  /** Reads who sits here. It fails where that is not read whole, or where another reading or the loss of the home overtook it. */
  async function reads(): Promise<void> {
    if (!live) throw AWAY;
    const mine = ++reading;
    again.hidden = true;
    const here: string[] = [];
    seatStatus.textContent = "Reading seats…";
    try {
      for (let more = true; more; ) {
        const after = here.at(-1);
        const { people: page } = await kernel.call("shared_thread.people", { thread, ...(after ? { after } : {}) });
        if (mine !== reading) throw AWAY;
        here.push(...page.people);
        more = page.more && page.people.length > 0;
      }
      seated = here;
      presence.hidden = false;
      drawSeats();
      whoSits();
      seatStatus.textContent = "";
    } catch (error) {
      if (mine === reading) {
        seatStatus.textContent = why(error, "Seats could not be read.");
        again.hidden = false;
      }
      throw error;
    }
  }
  /** Reads who sits here, and, where someone may be added, who else is here with it: nobody is chosen before both are whole. */
  function read(): void {
    if (isPair() || !folded.open) return void reads().catch(() => {});
    void others.again(async () => {
      const [left] = await Promise.all([people.others(() => seated), reads()]);
      return left;
    });
  }
  const others = new Choices("Nobody is left to add.", { ofPeople: true });
  const seat = picker("Who to add", others);
  const add = button("Add someone", () => {
    // Nobody is seated beside two people. The list may have said that it is theirs since this was drawn.
    if (isPair()) return shows();
    const person = seat.read();
    if (person === undefined) return void (trouble.textContent = seat.wants() ?? "Choose who to add first.");
    return does(() => kernel.call("shared_thread.add", { thread, person }), () => (read(), kept.changed({}), seat.clear()));
  });
  others.watch(() => void (add.disabled = others.state !== "whole"));
  add.disabled = true;
  const stands = el("p", { class: "quiet" });
  const [retry, adding] = [el("div", { class: "filling" }), el("div", { class: "filling" })];
  /** What it was last shown as: two people's, or a group's. */
  let shownAs: boolean | undefined;
  /** Shows what can be done with who sits here, by what is known of it now. What does not change is left as it is, with a press that waits for its second. */
  function shows(): void {
    if (shownAs === isPair()) return;
    shownAs = isPair();
    stands.textContent = shownAs ? "This thread is between the two of you, and stays so. Either of you can rename it." : "Anyone seated here can rename the thread, add someone, or remove a seat.";
    // In a group the list of who can be added has the seats read again with it.
    retry.replaceChildren(...(shownAs ? [again] : []));
    adding.replaceChildren(...(shownAs ? [] : [el("label", {}, el("span", {}, "Who to add"), seat.element), el("div", { class: "acts" }, add)]));
    drawSeats();
  }
  const listens = (on: boolean) => button(on ? "Have your Aqua listen" : "Stop your Aqua listening", () => does(() => update({ aqua_listens: on }), () => void (feedback.textContent = on ? "Your Aqua listens here." : "Your Aqua listens here no more.")));
  const called = shared ? "People and settings" : "Thread settings";
  const folded = floating(el(
    "details",
    { class: "manage" },
    el("summary", { class: "icon", title: called }, symbol("dots"), el("span", { class: "unseen" }, called)),
    el("div", { class: "form-panel", tabindex: "-1" },
      el("label", {}, el("span", {}, "Thread title"), name),
      el("div", { class: "acts" }, rename, putAway),
      ...(shared ? [
        stands,
        seatStatus, retry,
        seats,
        adding,
        el("div", { class: "acts" }, listens(true), listens(false)),
      ] : []),
      trouble, feedback,
    ),
  ));
  if (shared) {
    shows();
    read();
    people.says(folded, () => void ((folded.open || others.state === "whole") && others.anew()));
    folded.addEventListener("toggle", () => folded.open && read());
  }
  return {
    element: folded,
    /** The list was read: it is titled so, or is a day's, of which nothing is kept. What was typed stays. */
    found(titled: string | undefined): void {
      folded.hidden = titled === undefined;
      if (name.value === title) name.value = titled ?? "";
      title = titled ?? "";
      archived = kept.listed?.archived === true;
      putAway.textContent = archived ? "Bring back" : "Put away";
      whoSits();
      if (shared) shows();
    },
    reach(reached: boolean, restarted: boolean): void {
      if (!shared || (live === reached && !restarted)) return;
      live = reached;
      reading++;
      if (live) return read();
      seatStatus.textContent = "Seats are out of reach.";
      others.lost(AWAY.message);
    },
  };
}
