// Everything the kanban does apart from drawing: the SDK calls, the one
// stream it keeps open, how its events fold into the state Kanban.tsx
// draws, and which column each card stands in. Its TypeScript is types
// only, so the kanban's tests run this file as it is.

// window.cyfr on a canvas, as the SDK declares it (apps/cyfr/assets/js/sdk/client.js):
// the parts the kanban uses.
export interface Sdk {
  // Answers the function that stops the handler hearing more.
  on(event: "canvas", handler: (value: unknown) => void): (() => void) | void;
  // Besides each change, the handler hears the delivery contract's
  // `snapshot`, `resync`, `stale`, `unavailable` and `denied`.
  stream(name: string, subject: string | null, onEvent: (event: StreamEvent) => void): Promise<StreamHandle>;
  // The thread this canvas draws, null until the canvas's open arrives.
  readonly thread: Thread | null;
  // Acts on cards of that thread, written together or not at all.
  card(acts: Act[]): Promise<Sent>;
  // A file of a card, by its item's id: CYFR's large view or a download.
  show(file: string): void;
  // The links of a text, a card's, for the page to draw, each with its
  // place in it, in order and never overlapping.
  links(text: string): Link[];
  // Asks CYFR to open a link drawn from a card's text, read at the card's
  // `revision`: CYFR opens it only when that card's stored text at that
  // revision holds it.
  openLink(card: string, revision: number, url: string): Promise<Opened>;
  // One of CYFR's own pages by its key: `aqua` opens Aqua's panel.
  settings(page: string, ref?: string | null): void;
  ready(): void;
}

// The thread a canvas is bound to: the daily thread (`id` `daily`), a
// workspace thread, or a shared thread, a chat of several people.
export interface Thread {
  kind: "daily" | "workspace" | "shared";
  id: string;
  title: string;
}

// One act on one card the kanban sends: an answer (`answer.words`), a
// dismissal, a change of a card's title and text (`change.words`) and a
// change of its params (`change.params`), which a move is. A change names
// its `base`, the card's revision the edit or the move began on, and is
// refused `stale` once another change has landed after it.
export type Act =
  | { card: string; act: "answer"; question: string; picked?: number[]; words?: string }
  | { card: string; act: "dismiss" }
  | { card: string; act: "change"; set: { title?: string; text?: string; params?: Item }; base: number };

// A send's answer: `at` is the index of the act refused, and `revision`
// the card's revision that stands now when the reason is `stale`.
export interface Sent {
  outcome: "accepted" | "refused" | "cancelled";
  reason?: string;
  at?: number;
  revision?: number;
}

// The answer to a link's open.
export interface Opened {
  outcome: "opened" | "refused" | "cancelled";
  reason?: string;
}

// An event of a stream: a change carries its `revision` and `at`; a
// delivery event names itself in `event`, with `revision` null.
export interface StreamEvent {
  id: number | null;
  event: string;
  data: unknown;
  revision?: number | null;
  at?: string | null;
}

export type StreamState = "live" | "unavailable" | "suspended" | "stale" | "denied" | "ended";

export interface StreamHandle {
  close(): void;
  closed: Promise<void>;
  readonly state: StreamState;
}

// One event's data: the stream's fields, as JSON.
export type Item = Record<string, unknown>;

export interface State {
  // The thread this canvas draws, as the SDK tells it.
  thread: Thread | null;
  // The person's time zone, which every time is said in, as the canvas's
  // open tells it; null before it has, the frame's own then.
  zone: string | null;
  // The picture of `cards.changes`: its cards, jobs, files and threads,
  // by their ids.
  cards: Map<string, Item>;
  // The highest revision heard of each item by its id, a removed item's
  // kept, so an older change cannot bring it back.
  revisions: Record<string, number>;
  // The ids a picture has named since it began, while one is being read
  // (from an open or a `resync` until its `snapshot`).
  picture: string[] | null;
  // Whether the picture has been whole once (a `snapshot` heard), so an
  // empty board is one the stream told, never one not yet heard.
  told: boolean;
  // The stream's state besides live.
  delivery: Delivery | null;
  // The sentence the stream's open was refused with.
  refusal: string | null;
}

// The stream's state besides live (the delivery contract, `canvas.catalog`):
// its picture past its bound (`stale`, as of `at`), unreadable for now
// (`unavailable`, opened again at `at`), or no longer granted (`denied`).
export interface Delivery {
  state: "stale" | "unavailable" | "denied";
  at: string | null;
}

export const CARDS = "cards.changes";
// The kinds of item a picture of the cards holds. When the thread's cards
// move, the page hears a `resync` and a fresh picture, never an item of the
// move.
export const CARD_ITEMS = ["card", "job", "file", "thread"];

// Pauses before opening again a stream whose first open got no answer, or
// one the endpoint ended with no refusal, growing while opens fail.
export const RETRY_MS = [2_000, 5_000, 15_000, 60_000];

// The class cyfr.stream() rejects an open with when the endpoint gave no
// answer on it; any other rejection is a refusal, which opening it again
// meets again.
const UNANSWERED = "unavailable";

export const EMPTY: State = {
  thread: null,
  zone: null,
  cards: new Map(),
  revisions: {},
  picture: null,
  told: false,
  delivery: null,
  refusal: null,
};

// Opens the cards stream and hands `onChange` each new state. Calls
// `ready()` once, when the stream's first open has its answer: opened,
// refused, or unanswered and to be tried again. Answers the function that
// stops it all.
export function start(sdk: Sdk, onChange: (state: State) => void): () => void {
  let state = bound(EMPTY, sdk.thread);
  let stopped = false;
  const change = (next: State) => {
    if (stopped) return;
    state = next;
    onChange(state);
  };

  const off = sdk.on("canvas", (value) => change(bound(canvas(state, value), sdk.thread)));
  const follower = follow(sdk, CARDS, {
    change: (item, revision) => change(fold(state, item, revision)),
    resync: () => change(resynced(state)),
    snapshot: () => change(snapshotted(state)),
    delivery: (kind, at) => change(delivered(state, kind, at)),
    refused: (error) => change(refused(state, error)),
  });

  follower.first.then(() => {
    if (!stopped) sdk.ready();
  });

  return () => {
    stopped = true;
    if (off) off();
    follower.stop();
  };
}

// The canvas's open, and each `canvas` event after it: the person's time
// zone.
export function canvas(state: State, value: unknown): State {
  if (!isItem(value)) return state;
  const appearance = isItem(value.appearance) ? value.appearance : {};
  const zone = typeof appearance.time_zone === "string" ? appearance.time_zone : state.zone;
  return { ...state, zone };
}

// The thread the canvas draws, as the SDK holds it from the canvas's open.
export function bound(state: State, thread: unknown): State {
  if (!isItem(thread) || typeof thread.id !== "string") return state;
  if (thread.kind !== "daily" && thread.kind !== "workspace" && thread.kind !== "shared") return state;
  return { ...state, thread: { kind: thread.kind, id: thread.id, title: text(thread.title) } };
}

// What a board with no card says once the cards are told, in place of its
// columns. In a shared thread no Aqua writes a card unasked and nobody adds
// one by hand, so there it says to ask Aqua, which puts one on the board
// for its person.
export function emptyWords(thread: Thread | null): string {
  return thread?.kind === "shared"
    ? "No cards yet. Ask your Aqua to add one."
    : "Nothing here yet. Ask Aqua for something and its cards show here.";
}

// Whether the empty board offers "Ask Aqua": on a thread of the person's
// own, where the panel it opens is their Aqua's on this thread.
export function asksAqua(thread: Thread | null): boolean {
  return thread?.kind !== "shared";
}

// Opens Aqua's panel, for the person's press on "Ask Aqua".
export function askAqua(sdk: Sdk): void {
  sdk.settings("aqua");
}

// What heads the board: a workspace or a shared thread's title, and the
// daily thread's day as a person writes it, "Friday, December 18". The day
// is the thread's own when its title names one (`YYYY-MM-DD`, read as that
// calendar day), otherwise `now`'s in the person's zone.
export function heading(state: State, now: Date): string {
  const own: Item = (state.thread && state.cards.get(state.thread.id)) || {};
  const title = text(own.title) || state.thread?.title || "";
  if (state.thread?.kind !== "daily") return title;
  const named = /^(\d{4})-(\d{2})-(\d{2})$/.exec(title);
  const day = named ? Date.UTC(Number(named[1]), Number(named[2]) - 1, Number(named[3])) : calendarDay(now, state.zone);
  return new Date(day).toLocaleDateString(undefined, { weekday: "long", month: "long", day: "numeric", timeZone: "UTC" });
}

// One change of the stream, whole, at `revision`: kept only above the
// revision its item last had, an equal one being the same change heard
// again.
export function fold(state: State, item: Item, revision: number | null = null): State {
  if (!CARD_ITEMS.includes(text(item.kind))) return state;
  const id = text(item.id);
  if (id === "") return state;
  const held = state.revisions[id];
  if (revision !== null && held !== undefined && revision <= held) return state;
  return {
    ...state,
    revisions: revision === null ? state.revisions : { ...state.revisions, [id]: revision },
    picture: state.picture ? [...state.picture, id] : state.picture,
    cards: new Map(state.cards).set(id, item),
  };
}

// A fresh picture begins (an open, or a `resync`): what it names until its
// `snapshot` is all the stream holds then, and its revisions, another
// subscription's, are compared with nothing held before.
export function resynced(state: State): State {
  return { ...state, picture: [], revisions: {} };
}

// The picture is whole: every item it did not name is gone, and the stream
// is live again.
export function snapshotted(state: State): State {
  const named = state.picture;
  const next = { ...state, delivery: null, told: true, picture: null };
  if (!named) return next;
  const keep = new Set(named);
  return { ...next, cards: new Map([...next.cards].filter(([id]) => keep.has(id))) };
}

// The stream turned stale, unavailable or denied. Denied ends it: what it
// held goes, and the board is no longer told.
export function delivered(state: State, kind: Delivery["state"], at: string | null): State {
  const next = { ...state, delivery: { state: kind, at } };
  if (kind !== "denied") return next;
  return { ...next, revisions: {}, picture: null, told: false, cards: new Map() };
}

export function refused(state: State, error: unknown): State {
  const message = error instanceof Error ? error.message : "";
  return { ...state, refusal: message || "The cards could not be read." };
}

// What the board says of the stream when it is not live, or null while it
// is.
export function deliveryNote(state: State): string | null {
  const held = state.delivery;
  if (!held) return null;
  const time = clock(held.at, state.zone);
  if (held.state === "denied") return "No longer granted to this canvas.";
  if (held.state === "unavailable") return time ? `Can't be read now · trying again at ${time}` : "Can't be read now";
  return time ? `As of ${time}` : "Not fresh";
}

// The columns.

// The person's columns, each kept as a card's `params.column`, in their
// order. Done is not among them: it is drawn from Aqua's mark.
export const COLUMNS = [
  { id: "new", label: "New" },
  { id: "next", label: "Next" },
  { id: "doing", label: "Doing" },
  { id: "to_check", label: "To check" },
] as const;

export type Column = (typeof COLUMNS)[number]["id"];

// The column every card stands in until it is moved: one with no column,
// or one the kanban does not know.
export const FIRST: Column = "new";

// What a drop on Done says: only Aqua's mark puts a card there.
export const DONE_REFUSED = "Only Aqua moves a card to Done";

// What a card that cannot be moved says in Move's place: its params are
// another canvas's values, which a move would replace.
export const STAYS = "Can't be moved here: it was made for another canvas";

// The column a card's `params` keep it in.
export function columnOf(params: unknown): Column {
  const column = isItem(params) ? params.column : undefined;
  return COLUMNS.find((c) => c.id === column)?.id ?? FIRST;
}

// Whether a card can be moved: its `params` hold nothing yet or are an
// object, so a move keeps all of them and sets the column beside them. A
// card whose `params` are another value, written for another reader, is
// not moved, since a move would replace them.
export function movable(params: unknown): boolean {
  return params === null || params === undefined || isItem(params);
}

// A card as the kanban draws it, from its item and the jobs and files
// that name it.
export interface CardView {
  id: string;
  // The card's revision as it is drawn, which a change names as its base
  // and a link's open as the text it was read from.
  revision: number;
  title: string;
  text: string;
  // One of KINDS, or "" for a kind drawn plain.
  kind: string;
  // The title of the card it stands inside, or "".
  within: string;
  // How it stands, in the kanban's words: "Needs you" while it waits,
  // "Answered" once its question is and it is still open, "Done" or
  // "Dropped" once finished, and nothing on any other open card.
  mark: string;
  waits: boolean;
  closed: boolean;
  // The column it stands in, and whether it can be moved.
  column: Column;
  movable: boolean;
  // Its `params` as read, which a move sends again with the column changed.
  params: unknown;
  // What it asks: "one" or "many" of its choices, "words", or "".
  asks: string;
  // The identity of the question it asks as it reads now, which an answer
  // names; "" while it waits for nothing.
  question: string;
  // What its answer form is keyed by: the card and its question.
  form: string;
  choices: { label: string; picked: boolean }[];
  words: string;
  // "1 of 3 tasks done", for a card with tasks inside it.
  count: string | null;
  jobs: JobView[];
  jobsMore: number;
  files: { id: string; name: string }[];
  filesMore: number;
  // When it was marked done or dropped, as a clock time; "" while open.
  closedAt: string;
  // The finished cards inside a finished one, drawn inside it in Done.
  inside: CardView[];
  // What its Dismiss says: that the cards inside go with it, on a group
  // and on a card holding any. Only an open card offers Dismiss.
  dismiss: string;
}

export interface JobView {
  id: string;
  member: string;
  status: string;
  asked: string;
  ended: string;
}

export interface Board {
  // What heads it (`heading`).
  title: string;
  // The thread's open cards, as the stream counts them, those not sent
  // among them.
  openCount: number;
  // Each column with its open cards: those that wait first, then the rest,
  // each in the stream's order.
  columns: { id: Column; label: string; cards: CardView[] }[];
  // The finished cards no finished card holds, in the stream's order.
  done: CardView[];
  // What Done's folded line counts: each finished card, those inside one
  // and those the stream did not send.
  finished: number;
  openMore: number;
  closedMore: number;
}

// The kinds of card drawn by a look of their own; any other is drawn plain.
export const KINDS = ["task", "question", "note", "group"];

const STANDS: Record<string, string> = { open: "", done: "Done", dropped: "Dropped" };

// A move the person made and its send has not yet shown: the card stands
// in `column` while its params read as `from`, the params it was moved
// from, as JSON.
export interface Moving {
  column: Column;
  from: string;
}

// The params a card holds as one JSON text, to tell whether they changed.
export function paramsKey(params: unknown): string {
  return JSON.stringify(params ?? null);
}

// What the kanban draws of the picture it holds of its thread's cards.
// Every open card stands in its column, a card inside another naming it;
// finished cards stand in Done, a finished card's finished cards inside
// it. A move sent and not yet shown places its card where it was moved.
export function board(state: State, moving: Map<string, Moving> = new Map(), now: Date = new Date()): Board {
  const items = [...state.cards.values()];
  const own: Item = (state.thread && state.cards.get(state.thread.id)) || {};
  const cards = items.filter((item) => item.kind === "card").sort(byOrder);
  const byId = new Map(cards.map((card) => [text(card.id), card]));
  const jobs = items.filter((item) => item.kind === "job");
  const files = items.filter((item) => item.kind === "file");
  const isClosed = (card: Item) => card.stands === "done" || card.stands === "dropped";
  const holder = (card: Item) => (typeof card.inside === "string" ? byId.get(card.inside) : undefined);

  const view = (card: Item): CardView => {
    const id = text(card.id);
    const waits = card.waits === true;
    const closed = isClosed(card);
    const answer = isItem(card.answer) ? card.answer : {};
    const picked = Array.isArray(answer.picked) ? answer.picked.map(text) : [];
    const labels = Array.isArray(card.choices) ? card.choices.map(text) : [];
    const question = waits ? text(card.question) : "";
    const held = cards.filter((inner) => inner.inside === id);
    const pending = moving.get(id);
    const column = pending && pending.from === paramsKey(card.params) ? pending.column : columnOf(card.params);
    return {
      id,
      revision: whole(card.revision),
      title: text(card.title),
      text: text(card.text),
      kind: KINDS.includes(text(card.card_kind)) ? text(card.card_kind) : "",
      within: text(holder(card)?.title),
      mark: waits ? "Needs you" : !closed && (picked.length > 0 || text(answer.words) !== "") ? "Answered" : STANDS[text(card.stands)] ?? "",
      waits,
      closed,
      column,
      movable: !closed && movable(card.params),
      params: card.params,
      asks: ["one", "many", "words"].includes(text(card.asks)) ? text(card.asks) : "",
      question,
      form: `${id}:${question}`,
      choices: labels.map((label) => ({ label, picked: picked.includes(label) })),
      words: text(answer.words),
      count: tally(card.done, card.of),
      jobs: jobs.filter((job) => job.card === id).sort(byAsked).map((job) => jobView(job, state.zone)),
      jobsMore: number(card.jobs_more),
      files: files.filter((file) => file.card === id).map((file) => ({ id: text(file.id), name: text(file.name) })),
      filesMore: number(card.files_more),
      closedAt: closed ? clock(typeof card.closed_at === "string" ? card.closed_at : null, state.zone) : "",
      inside: closed ? held.filter(isClosed).map(view) : [],
      dismiss: card.card_kind === "group" || held.length > 0 ? "Dismiss with all inside" : "Dismiss",
    };
  };

  const open = cards.filter((card) => !isClosed(card)).map(view);
  const done = cards
    .filter((card) => {
      const parent = holder(card);
      return isClosed(card) && !(parent && isClosed(parent));
    })
    .map(view);
  return {
    title: heading(state, now),
    openCount: open.length + number(own.open_more),
    columns: COLUMNS.map(({ id, label }) => {
      const here = open.filter((card) => card.column === id);
      return { id, label, cards: [...here.filter((card) => card.waits), ...here.filter((card) => !card.waits)] };
    }),
    done,
    finished: finishedCount(done) + number(own.closed_more),
    openMore: number(own.open_more),
    closedMore: number(own.closed_more),
  };
}

// The finished cards of a list and those inside each, as the stream counts
// cards.
export function finishedCount(cards: CardView[]): number {
  return cards.reduce((sum, card) => sum + (card.closed ? 1 + finishedCount(card.inside) : 0), 0);
}

// The move of `card` to `column`: a change of its params alone, the params
// it was read with and the column beside them, since a change replaces
// params whole, on the revision they were read at; null when it cannot be
// moved or stands there already.
export function moveAct(card: CardView, column: Column): Act | null {
  if (!card.movable || card.column === column) return null;
  const kept = isItem(card.params) ? card.params : {};
  return { card: card.id, act: "change", set: { params: { ...kept, column } }, base: card.revision };
}

// Where a dragged card was let go, and what that does: over a column it
// moves there, over Done it moves nothing and says why, and anywhere else,
// or over the column it stands in, nothing happens.
export function dropped(card: CardView, target: Column | "done" | null): { column: Column } | { said: string } | null {
  if (target === "done") return { said: DONE_REFUSED };
  if (target === null || moveAct(card, target) === null) return null;
  return { column: target };
}

// Moves a card to `column`, for the person's drop or press: one act, a
// change of its params alone. Answers null once it stands, or the words
// its refusal is said in.
export function moveCard(sdk: Sdk, card: CardView, column: Column): Promise<string | null> {
  const act = moveAct(card, column);
  return act === null ? Promise.resolve(null) : sendCard(sdk, act);
}

function jobView(job: Item, zone: string | null): JobView {
  return {
    id: text(job.id),
    member: text(job.member),
    status: text(job.status),
    asked: clock(typeof job.asked_at === "string" ? job.asked_at : null, zone),
    ended: clock(typeof job.ended_at === "string" ? job.ended_at : null, zone),
  };
}

// "1 of 3 tasks done", the chat's words, or null with no task to count.
function tally(done: unknown, of: unknown): string | null {
  const total = number(of);
  return total > 0 ? `${number(done)} of ${total} tasks done` : null;
}

function number(value: unknown): number {
  return typeof value === "number" && Number.isFinite(value) && value > 0 ? value : 0;
}

// A revision: a whole number, 0 for none.
function whole(value: unknown): number {
  return Number.isInteger(value) && (value as number) > 0 ? (value as number) : 0;
}

// By the stream's `order`, a card's rank by when it was made.
function byOrder(a: Item, b: Item): number {
  const rank = (card: Item) => (typeof card.order === "number" ? card.order : Number.MAX_SAFE_INTEGER);
  return rank(a) - rank(b) || text(a.id).localeCompare(text(b.id));
}

// The newest job first.
function byAsked(a: Item, b: Item): number {
  return text(b.asked_at).localeCompare(text(a.asked_at));
}

// A time as the person reads it in `zone`: "16:14" today, "3 Dec 16:14"
// on another day.
function clock(iso: string | null, zone: string | null): string {
  if (!iso) return "";
  const date = new Date(iso);
  if (Number.isNaN(date.getTime())) return "";
  const time = date.toLocaleTimeString(undefined, { hour: "2-digit", minute: "2-digit", timeZone: zone ?? undefined });
  const day = calendarDay(date, zone);
  if (day === calendarDay(new Date(), zone)) return time;
  const said = new Date(day).toLocaleDateString(undefined, { day: "numeric", month: "short", timeZone: "UTC" });
  return `${said} ${time}`;
}

// The calendar day `at` falls on in the person's zone, as that day's
// midnight in UTC, so days compare alike whatever zone the frame is in.
function calendarDay(at: Date, zone: string | null): number {
  const parts = new Intl.DateTimeFormat("en-US", {
    timeZone: zone ?? undefined,
    year: "numeric",
    month: "numeric",
    day: "numeric",
  }).formatToParts(at);
  const part = (type: string) => Number(parts.find((p) => p.type === type)?.value);
  return Date.UTC(part("year"), part("month") - 1, part("day"));
}

// The acts on a card.

// What a change refused `stale` says: another change landed after the one
// it began on, and the card is drawn as it stands now.
export const STALE = "This card changed meanwhile: it shows what stands now";

// What a card's press says where the person pressed, by the send's answer:
// nothing once the act stands, since the stream's next picture shows it.
const CARD_REFUSED = new Map([
  ["stale", STALE],
  ["invalid_argument", "This card has changed"],
  ["conflict", "This card has changed"],
  ["not_found", "This card is gone"],
  ["rate_limited", "Too many at once: try again in a minute"],
  ["uncertain", "No answer came, so it is not known whether your change was saved: check the card before trying again"],
]);

// `heard` hears the send's answer itself.
async function sendCard(sdk: Sdk, act: Act, heard: (answer: Sent) => void = () => {}): Promise<string | null> {
  const answer = await sdk.card([act]);
  heard(answer);
  if (answer.outcome === "accepted") return null;
  if (answer.outcome === "cancelled") return "Nothing was sent";
  return CARD_REFUSED.get(text(answer.reason)) ?? "Not sent";
}

// How long a press's answer is said where the person pressed.
export const SAID_MS = 4_000;

// A waiting card's answer form: the places of the choices picked and the
// words written, kept per card and question (`form`), so a card drawn
// again in another column finds it and a changed question starts afresh.
export interface Draft {
  picked: number[];
  words: string;
}

export const BLANK: Draft = Object.freeze({ picked: [], words: "" }) as Draft;

const drafts = new Map<string, Draft>();

export function draftOf(card: CardView): Draft {
  return drafts.get(card.form) ?? BLANK;
}

export function keepDraft(card: CardView, draft: Draft): Draft {
  drafts.set(card.form, draft);
  return draft;
}

// The draft a form shows after the person's press or keystroke asks for
// `next`: from the press that sends an answer until that answer comes back
// (`sending`) the form shows what was sent and takes no other choice and no
// other word, so the draft held stays; an answer refused ends the sending
// with the draft as the person made it.
export function redraft(held: Draft, next: Draft, sending: boolean): Draft {
  return sending ? held : next;
}

// The most an answer's words hold, in code points, as CYFR counts them
// (Prima.Card.words_max/0).
export const WORDS_MAX = 4_096;

export const TOO_LONG = "This answer is too long: at most 4,096 characters";

export function boundWords(words: string): string {
  const points = Array.from(words);
  return points.length > WORDS_MAX ? points.slice(0, WORDS_MAX).join("") : words;
}

export const EMPTY_ANSWER = "Pick a choice or write an answer first";

// `draft` with the choice at `index` picked, or let go if it was, on a card
// that asks many; one that asks one is answered by the press itself
// (`chooseCard`).
export function pick(draft: Draft, index: number): Draft {
  if (draft.picked.includes(index)) return { ...draft, picked: draft.picked.filter((place) => place !== index) };
  return { ...draft, picked: [...draft.picked, index].sort((a, b) => a - b) };
}

// The answer `draft` makes of `card`; null when it holds nothing.
export function answerAct(card: CardView, draft: Draft): Act | null {
  const words = draft.words.trim();
  if (draft.picked.length === 0 && words === "") return null;
  return {
    card: card.id,
    act: "answer",
    question: card.question,
    ...(draft.picked.length > 0 ? { picked: draft.picked } : {}),
    ...(words !== "" ? { words } : {}),
  };
}

// Answers a card that asks one with the choice at `index`, for the
// person's press on it: one press, one act, the words the form holds
// beside it.
export function chooseCard(sdk: Sdk, card: CardView, draft: Draft, index: number): Promise<string | null> {
  return answerCard(sdk, card, { picked: [index], words: draft.words });
}

// Answers a card with what its form holds, for the person's Send. An
// answer that stands lets its draft go.
export function answerCard(sdk: Sdk, card: CardView, draft: Draft): Promise<string | null> {
  const act = answerAct(card, draft);
  if (act === null) return Promise.resolve(EMPTY_ANSWER);
  if (act.act === "answer" && Array.from(act.words ?? "").length > WORDS_MAX) return Promise.resolve(TOO_LONG);
  return sendCard(sdk, act).then((said) => {
    if (said === null) drafts.delete(card.form);
    return said;
  });
}

// Dismisses a card, for the person's press on Dismiss.
export function dismissCard(sdk: Sdk, card: CardView): Promise<string | null> {
  return sendCard(sdk, { card: card.id, act: "dismiss" });
}

// A card's title and text as Edit opened them, and the revision they were
// read at, which Save names as its base. One Edit sends at most once.
export interface Edit {
  card: string;
  read: { title: string; text: string };
  base: number;
  // The revision Edit opened on, which a stale Save's new base leaves alone.
  opened: number;
  sent: boolean;
}

export function openEdit(card: CardView): Edit {
  return { card: card.id, read: { title: card.title, text: card.text }, base: card.revision, opened: card.revision, sent: false };
}

// An open Edit and the words in it. The page holds its open Edits by their
// card's id, above the cards it draws and never in a card's own state: a
// change made on another screen can draw a card again elsewhere, where its
// Edit finds the person's words, and a Save's answer reaches its Edit
// wherever the card is drawn by then.
export interface Editing {
  edit: Edit;
  values: { title: string; text: string };
}

export type Edits = ReadonlyMap<string, Editing>;

// `edits` with an Edit of `card` opened, for the person's press on Edit.
export function beginEdit(edits: Edits, card: CardView): Edits {
  const edit = openEdit(card);
  return new Map(edits).set(card.id, { edit, values: edit.read });
}

// `edits` with the words the person wrote in `edit`, while it is open.
export function keepWords(edits: Edits, edit: Edit, values: { title: string; text: string }): Edits {
  if (edits.get(edit.card)?.edit !== edit) return edits;
  return new Map(edits).set(edit.card, { edit, values });
}

// `edits` without `edit`, its words let go: Cancel, Close, or a Save that
// stands, wherever its card is drawn by then. A later Edit of the same card
// stays.
export function endEdit(edits: Edits, edit: Edit): Edits {
  if (edits.get(edit.card)?.edit !== edit) return edits;
  const next = new Map(edits);
  next.delete(edit.card);
  return next;
}

// The Edits whose card the page no longer draws open, `open` being the ids
// of those it does: finished, dismissed or deleted meanwhile. Each stays
// with the person's words to copy and GONE, and offers no Save.
export function leftEdits(edits: Edits, open: Iterable<string>): Editing[] {
  const drawn = new Set(open);
  return [...edits.values()].filter(({ edit }) => !drawn.has(edit.card));
}

export const GONE = "This card was finished or removed, so your change can't be saved to it. Your words stay here to copy.";

// What an open Edit says: that a Save was refused `stale` and the card as
// it now stands is on its way (COMING); that the card changed while the
// person was typing (CHANGED); that the refused Save's card now stands
// above the words, a second Save replacing it (UNSAVED); or nothing.
export const CHANGED = "This card changed while you were typing; it now reads as shown above. Your words stay here until you save or cancel.";
export const COMING = "Not saved: this card changed while you were typing. The card as it now stands is on its way, and Save comes back once it is shown above.";
export const UNSAVED = "Not saved: this card changed while you were typing; it now reads as shown above. Save again to replace it with your words.";

export function editNote(edit: Edit, card: CardView): string | null {
  if (edit.base > card.revision) return COMING;
  if (card.revision > edit.base) return CHANGED;
  return edit.base > edit.opened ? UNSAVED : null;
}

// Whether Save is offered: not while one is on its way, nor until the card
// as a stale Save's refusal says it stands is drawn above the words.
export function saveable(edit: Edit, card: CardView): boolean {
  return !edit.sent && card.revision >= edit.base;
}

// The card's title and text as they stand now, drawn above an open Edit's
// words once the card changed after Edit opened, so the person sees what a
// Save replaces; null while it has not.
export function standing(edit: Edit, card: CardView): { title: string; text: string } | null {
  return card.revision > edit.opened ? { title: card.title, text: card.text } : null;
}

// The change Save makes: the fields the person changed from what they read
// when Edit opened; null when they changed nothing.
export function editAct(edit: Edit, values: { title: string; text: string }): Act | null {
  const set: { title?: string; text?: string } = {};
  if (values.title !== edit.read.title) set.title = values.title;
  if (values.text !== edit.read.text) set.text = values.text;
  return Object.keys(set).length === 0 ? null : { card: edit.card, act: "change", set, base: edit.base };
}

// Saves an Edit, for the person's Save. Its answer is null once the change
// stands or nothing changed, the words said when it was not taken, and
// undefined when nothing is to be said: a Save pressed while one is on its
// way or stands, or one refused `stale`, the Edit then based on the
// revision that stands and its note saying so (`editNote`). `sending`
// hears when a send leaves and when its answer comes (`edit.sent`).
export function saveEdit(
  sdk: Sdk,
  edit: Edit,
  values: { title: string; text: string },
  sending: (on: boolean) => void = () => {},
): Promise<string | null | undefined> {
  if (edit.sent) return Promise.resolve(undefined);
  const act = editAct(edit, values);
  if (act === null) return Promise.resolve(null);
  edit.sent = true;
  sending(true);
  // A stale Save's Edit takes the revision that stands as its base.
  const heard = (answer: Sent) => {
    if (text(answer.reason) === "stale" && typeof answer.revision === "number") edit.base = answer.revision;
  };
  return sendCard(sdk, act, heard).then((said) => {
    if (said !== null) edit.sent = false;
    sending(false);
    return said === STALE ? undefined : said;
  });
}

// Opens a card's file, for the person's press on its name.
export function showFile(sdk: Sdk, file: { id: string }): void {
  sdk.show(file.id);
}

// A link `links` found in a text: its address, and where it stands there,
// `text.slice(start, end)` being the address.
export interface Link {
  url: string;
  start: number;
  end: number;
}

// A card's text as it is drawn: its words, and each link `links` found in
// it, drawn at the place the SDK answered, the text searched for nothing.
export type Piece = { text: string } | { link: string };

export function prose(words: string, links: Link[]): Piece[] {
  const pieces: Piece[] = [];
  let from = 0;
  for (const { url, start, end } of links) {
    if (start > from) pieces.push({ text: words.slice(from, start) });
    pieces.push({ link: url });
    from = end;
  }
  if (from < words.length) pieces.push({ text: words.slice(from) });
  return pieces;
}

// What a link's press says when CYFR opened nothing: the card changed
// after the revision drawn, so the link may be gone; the card holds it
// still, but it is no link a card opens (an address of this CYFR, a
// visit's among them); or another refusal.
export const LINK_GONE = "This card just changed: press the link again if it is still there";
export const LINK_REFUSED = "This link can't be opened from a card";
export const LINK_NOT_OPENED = "Not opened";

// A link's press that opened nothing: the card's revision it was pressed
// at, and whether CYFR found no such link on the card there (`not_found`).
export interface Missed {
  revision: number;
  refused: boolean;
}

// Asks CYFR to open a link of a card's text, at the revision drawn, for the
// person's press on it. Answers null once it opened, or what opened nothing,
// which `linkWords` says.
export async function openLink(sdk: Sdk, card: CardView, url: string): Promise<Missed | null> {
  const answer = await sdk.openLink(card.id, card.revision, url);
  if (answer.outcome === "opened") return null;
  return { revision: card.revision, refused: answer.outcome === "refused" && answer.reason === "not_found" };
}

// What a press that opened nothing says, read against `card` as the page
// draws it now, so the line turns to LINK_GONE once a picture newer than
// the press is drawn. CYFR refuses a link at a revision the card has left
// as it refuses one no card opens, so until that picture is drawn the line
// cannot tell them apart.
export function linkWords(missed: Missed, card: CardView): string {
  if (!missed.refused) return LINK_NOT_OPENED;
  return card.revision > missed.revision ? LINK_GONE : LINK_REFUSED;
}

// Every value is drawn as text: a string as itself, a finite number as its
// digits, and anything else as nothing.
export function text(value: unknown): string {
  if (typeof value === "string") return value;
  if (typeof value === "number" && Number.isFinite(value)) return String(value);
  return "";
}

// Whether a rejected open got no answer, and so may open later.
function unanswered(error: unknown): boolean {
  return typeof error === "object" && error !== null && (error as Item).code === UNANSWERED;
}

interface Follower {
  change(item: Item, revision: number | null): void;
  resync(): void;
  snapshot(): void;
  delivery(kind: Delivery["state"], at: string | null): void;
  refused(error: unknown): void;
}

// Keeps the stream open by the delivery contract. The SDK opens an opened
// stream again by itself, announcing its fresh picture with `resync`; the
// page opens it again only when its first open got no answer, or when the
// endpoint ended it with no refusal. A denied stream ends and is never
// opened again by the page, and an open the endpoint refused is final.
// `first` resolves when the first open has its answer.
function follow(sdk: Sdk, name: string, on: Follower): { first: Promise<void>; stop(): void } {
  let stopped = false;
  let opens = 0;
  let current: StreamHandle | null = null;
  let timer: ReturnType<typeof setTimeout> | undefined;

  async function open(): Promise<void> {
    const n = ++opens;
    on.resync();
    const stream = await sdk.stream(name, null, (event) => {
      if (stopped || n !== opens) return;
      const { event: kind, data } = event;
      if (kind === name) {
        if (isItem(data)) on.change(data, revisionOf(event));
      } else if (kind === "resync") on.resync();
      else if (kind === "snapshot") on.snapshot();
      else if (kind === "stale") on.delivery("stale", text(event.at) || null);
      else if (kind === "unavailable") on.delivery("unavailable", isItem(data) ? text(data.retry_at) || null : null);
      else if (kind === "denied") on.delivery("denied", null);
    });
    if (stopped) {
      stream.close();
      return;
    }
    current = stream;
    const ended = () => {
      if (current !== stream) return;
      current = null;
      if (stream.state === "ended") retry(0);
    };
    stream.closed.then(ended, ended);
  }

  function failed(error: unknown, attempt: number) {
    if (stopped) return;
    if (unanswered(error)) retry(attempt);
    else on.refused(error);
  }

  function retry(attempt: number) {
    if (stopped) return;
    timer = setTimeout(() => {
      open().catch((error: unknown) => failed(error, Math.min(attempt + 1, RETRY_MS.length - 1)));
    }, RETRY_MS[attempt]);
  }

  return {
    first: open().catch((error: unknown) => failed(error, 0)),
    stop() {
      stopped = true;
      clearTimeout(timer);
      current?.close();
    },
  };
}

// A change's revision, as the SDK hands it or as its data carries it.
function revisionOf(event: StreamEvent): number | null {
  if (Number.isInteger(event.revision)) return event.revision as number;
  const data = event.data;
  return isItem(data) && Number.isInteger(data.revision) ? (data.revision as number) : null;
}

function isItem(data: unknown): data is Item {
  return typeof data === "object" && data !== null && !Array.isArray(data);
}
