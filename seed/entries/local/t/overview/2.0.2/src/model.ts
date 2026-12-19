// Everything the overview does apart from drawing: the SDK calls, the two
// streams it keeps open, how their events fold into the state Overview.tsx
// draws, and what it draws of them: the thread's day. One sentence of how
// it stands, what waits on the person, today on a time line (the cards made
// and finished and each crew member's jobs), the open cards with how long
// each has been open and who is on it, the crew, and the cards finished.
// Its TypeScript is types only, so the overview's tests run this file as it
// is.

// window.cyfr on a canvas, as the SDK declares it (apps/cyfr/assets/js/sdk/client.js):
// the parts the overview uses.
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
  // Aqua's panel, by the key `aqua`.
  settings(page: string): void;
  ready(): void;
}

// The thread a canvas is bound to: the daily thread (`id` `daily`), a
// workspace thread, or a shared thread, a chat of several people.
export interface Thread {
  kind: "daily" | "workspace" | "shared";
  id: string;
  title: string;
}

// One act on one card the overview sends: an answer (`answer.words`) or a
// dismissal.
export type Act =
  | { card: string; act: "answer"; question: string; picked?: number[]; words?: string }
  | { card: string; act: "dismiss" }
  | { card: string; act: "change"; set: { title?: string; text?: string }; base: number };

// A send's answer: `at` is the index of the act refused, and `revision`
// the card's revision that stands now when the reason is `stale`.
export interface Sent {
  outcome: "accepted" | "refused" | "cancelled";
  reason?: string;
  at?: number;
  revision?: number;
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
  // Whether the cards' picture has been whole once (a `snapshot` heard),
  // so an empty overview is one the stream told, never one not yet heard.
  told: boolean;
  // The cards stream's state besides live.
  delivery: Delivery | null;
  // The sentence the cards stream's open was refused with.
  refusal: string | null;
  // What waits for the person in front of every page (`asks`): a
  // confirmation, a reagent's question or a frame's request, each as the
  // stream names it; null before they are told, and where they are not, as
  // in a shared thread.
  asked: Item[] | null;
}

// The cards stream's state besides live (the delivery contract,
// `canvas.catalog`): its picture past its bound (`stale`, as of `at`),
// unreadable for now (`unavailable`, opened again at `at`), or no longer
// granted (`denied`).
export interface Delivery {
  state: "stale" | "unavailable" | "denied";
  at: string | null;
}

export const CARDS = "cards.changes";
export const ATTENTION = "attention.changes";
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
  asked: null,
};

// Opens the two streams and hands `onChange` each new state. Calls
// `ready()` once, when every first open has its answer: opened, refused,
// or unanswered and to be tried again. Answers the function that stops it
// all.
export function start(sdk: Sdk, onChange: (state: State) => void): () => void {
  let state = bound(EMPTY, sdk.thread);
  let stopped = false;
  const change = (next: State) => {
    if (stopped) return;
    state = next;
    onChange(state);
  };

  const off = sdk.on("canvas", (value) => change(bound(canvas(state, value), sdk.thread)));
  const cards = follow(sdk, CARDS, {
    change: (item, revision) => change(fold(state, item, revision)),
    resync: () => change(resynced(state)),
    snapshot: () => change(snapshotted(state)),
    delivery: (kind, at) => change(delivered(state, kind, at)),
    refused: (error) => change(refused(state, error)),
  });
  // What waits for the person elsewhere. A fresh picture stands once it is
  // whole, so a line never goes and comes back while one is read.
  let picture: Item[] | null = null;
  const attention = follow(sdk, ATTENTION, {
    change: (item) => {
      if (picture) picture = asks(picture, item);
      else change({ ...state, asked: asks(state.asked ?? [], item) });
    },
    resync: () => {
      picture = [];
    },
    snapshot: () => {
      change({ ...state, asked: picture ?? state.asked });
      picture = null;
    },
    delivery: (kind) => {
      if (kind === "denied") change({ ...state, asked: null });
    },
    refused: () => {},
  });

  Promise.allSettled([cards.first, attention.first]).then(() => {
    if (!stopped) sdk.ready();
  });

  return () => {
    stopped = true;
    if (off) off();
    cards.stop();
    attention.stop();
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

// What a thread with nothing made says once the cards are told. In a
// shared thread no Aqua writes a card unasked and nobody adds one by hand,
// so there it says to ask Aqua, which puts one on the board for its person.
export const NOTHING = "Nothing here yet. Ask Aqua for something and its cards show here.";

export function emptyWords(thread: Thread | null): string {
  return thread?.kind === "shared" ? "No cards yet. Ask your Aqua to add one." : NOTHING;
}

// Opens Aqua's panel, for the person's press on "Ask Aqua".
export function askAqua(sdk: Sdk): void {
  sdk.settings("aqua");
}

// `asked` with one change of what waits for the person: a question, a
// confirmation or a request, which CYFR presents in front of every page
// (their destination a `ref`). What leads to a page (a failed run, a
// schedule, an offer) is none of them, and is not the thread's day.
export function asks(asked: Item[], item: Item): Item[] {
  const id = text(item.id);
  const rest = asked.filter((held) => text(held.id) !== id);
  return isItem(item.destination) && item.destination.kind === "ref" ? [...rest, item] : rest;
}

// One change of the cards stream, whole, at `revision`: kept only above the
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

// The cards stream turned stale, unavailable or denied. Denied ends it:
// what it held goes, and the overview is no longer told.
export function delivered(state: State, kind: Delivery["state"], at: string | null): State {
  const next = { ...state, delivery: { state: kind, at } };
  if (kind !== "denied") return next;
  return { ...next, revisions: {}, picture: null, told: false, cards: new Map() };
}

export function refused(state: State, error: unknown): State {
  const message = error instanceof Error ? error.message : "";
  return { ...state, refusal: message || "The cards could not be read." };
}

// What the overview says of the cards stream when it is not live, or null
// while it is.
export function deliveryNote(state: State): string | null {
  const held = state.delivery;
  if (!held) return null;
  const time = clock(held.at, state.zone);
  if (held.state === "denied") return "No longer granted to this canvas.";
  if (held.state === "unavailable") return time ? `Can't be read now · trying again at ${time}` : "Can't be read now";
  return time ? `As of ${time}` : "Not fresh";
}

// What the overview draws.

// A card as the overview draws it, from its item and the jobs that name it.
export interface CardView {
  id: string;
  // The card's revision as it is drawn, which a change names as its base.
  revision: number;
  title: string;
  text: string;
  // One of KINDS, or "" for a kind drawn plain.
  kind: string;
  // The title of the card it stands inside, or "" when it stands in the
  // thread itself.
  within: string;
  waits: boolean;
  closed: boolean;
  dropped: boolean;
  // How it stands, where that says something: "Needs you" while it waits,
  // "Answered" once the person answered and Aqua has not yet closed it,
  // "Dropped" for a finished card that was dropped; "" otherwise.
  mark: string;
  // What it asks: "one" or "many" of its choices, "words", or "".
  asks: string;
  // The identity of the question it asks as it reads now, which an answer
  // names; "" while it waits for nothing.
  question: string;
  // What its answer form is keyed by: the card and its question.
  form: string;
  // Its choices, each with whether the answer picked it, and the answer's
  // words.
  choices: { label: string; picked: boolean }[];
  words: string;
  // When it was made, as a clock time, and how long ago: how long it has
  // been open, or waited.
  made: string;
  age: string;
  // The members at work on it now, and since when, as a clock time; "" with
  // none.
  workers: string[];
  since: string;
  // Who a finished card was finished by: the member whose job on it ended
  // done, "You" when you answered it, and Aqua otherwise, who marks a card
  // done; and when, as a clock time.
  by: string;
  closedAt: string;
  // What its Dismiss says, on an open card: that the cards inside go with
  // it, on a group and on a card holding any; "" on a finished one, which
  // takes no act.
  dismiss: string;
  // The finished cards inside a finished one, drawn under it.
  inside: CardView[];
}

// What waits for the person elsewhere than on a card of this thread: what
// it is, in a word, its name as CYFR gives it, and for how long.
export interface Ask {
  id: string;
  word: string;
  label: string;
  age: string;
}

// A crew member seen in the thread's jobs: whether they are at work, asked
// and not yet started, or free, and what they are on or did today.
export interface Member {
  name: string;
  // Which of the member colours draws them, the same in every section.
  hue: number;
  state: "at_work" | "asked" | "free";
  // What they are on: the card's title, or the job's own.
  on: string;
  // "4 min" at work, "Asked" or "Free".
  word: string;
  // The line beside: "Free since 21:07 · 1 job today".
  line: string;
}

// Today on one time line, between `from` and now: the cards made and
// finished, and one lane per member with their jobs.
export interface Day {
  from: string;
  ticks: string[];
  marks: Mark[];
  // What the cards' lane says to a reader who cannot see it.
  said: string;
  lanes: { name: string; hue: number; said: string; bars: Bar[] }[];
}

// The cards made, finished or dropped at one place of the time line, in
// hundredths of the line: one card, or `count` of them of one kind whose
// marks would lie on each other (`CROWD`), drawn as one mark with their
// number. Each kind has a row of its own, so no mark hides another.
export interface Mark {
  left: number;
  kind: "made" | "done" | "dropped";
  count: number;
  said: string;
}

// How near, in hundredths of the line, two marks of one kind are one mark:
// a mark's own width on a phone's line.
export const CROWD = 5;

export interface Bar {
  // Where it starts and how wide it is, in hundredths of the lane.
  left: number;
  width: number;
  // At work still: it runs to now.
  live: boolean;
  said: string;
}

export interface Overview {
  title: string;
  // How the thread stands, in the words Aqua's panel says it in; "" for the
  // daily thread and for a thread with no card.
  status: string;
  // The sentence under the title, in parts, none of which counts nothing:
  // "3 open", "1 of 2 tasks done", "Ada at work", "2 finished today",
  // "14 min of crew time".
  said: string[];
  // The cards that wait on the person, oldest first, drawn first, each
  // answered in place; and what waits for them elsewhere.
  waiting: CardView[];
  asks: Ask[];
  // The other open cards, in the stream's order, and how many open ones it
  // did not send.
  open: CardView[];
  openMore: number;
  // The finished cards today and on earlier days that no finished card
  // holds, newest first, those inside each drawn under it; and what each
  // folded line counts, the cards the stream did not send among them.
  today: CardView[];
  todayCount: number;
  earlier: CardView[];
  earlierCount: number;
  // The crew members seen in the thread's jobs, at work first, and each by
  // name with their colour.
  crew: Member[];
  hues: Record<string, number>;
  // Today's time line, or null on a day with no card made or finished and
  // no job.
  day: Day | null;
  // Nothing made: no card, sent or not.
  bare: boolean;
}

// The kinds of card said by a word of their own.
export const KINDS = ["question", "task", "note", "group"];

// How a thread stands, in the words Aqua's panel says it in; one Aqua has
// not closed is open, whether or not a turn is running in it.
const THREAD_STATUS: Record<string, string> = {
  open: "Open",
  needs_you: "Needs you",
  done: "Finished",
  stopped: "Stopped",
  error: "Error",
};

// What waits elsewhere, in a word, by the stream's kind.
const ASK_WORDS: Record<string, string> = {
  confirmation: "to confirm",
  question: "a question",
  grant_request: "a request",
};

// The member colours, as many as index.css's `.hue-n` classes.
export const HUES = 8;

// Each member seen in the jobs and their colour, one of HUES: by their
// name's place among those members', so up to HUES members are each drawn
// in a colour of their own, and one member in one colour in every section.
function huesOf(jobs: Job[]): Record<string, number> {
  const names = unique(jobs.map((job) => job.member).filter(Boolean)).sort();
  return Object.fromEntries(names.map((name, index) => [name, index % HUES]));
}

const MINUTE = 60_000;

// A job as the overview reads it: when it started (delivered into its
// member's thread), when it ended, and whether it is at work now.
interface Job {
  id: string;
  card: string;
  member: string;
  title: string;
  status: string;
  asked: number | null;
  start: number | null;
  end: number | null;
}

// What heads the page: the daily thread's day as a person writes it,
// "Friday, December 18", the thread's own day when its title names one
// (`YYYY-MM-DD`, read as that calendar day) and otherwise the day of `now`
// in the person's zone; a workspace or shared thread's title.
export function heading(thread: Thread | null, title: string, now: number, zone: string | null): string {
  const named = title || thread?.title || "";
  if (thread?.kind !== "daily") return named;
  const date = /^(\d{4})-(\d{2})-(\d{2})$/.exec(named);
  const day = date ? Date.UTC(Number(date[1]), Number(date[2]) - 1, Number(date[3])) : calendarDay(new Date(now), zone);
  return new Date(day).toLocaleDateString(undefined, { weekday: "long", month: "long", day: "numeric", timeZone: "UTC" });
}

// What the overview draws of the picture it holds, at `now`.
export function overview(state: State, now: number = Date.now()): Overview {
  const zone = state.zone;
  const items = [...state.cards.values()];
  const own: Item = (state.thread && state.cards.get(state.thread.id)) || {};
  const cards = items.filter((item) => item.kind === "card").sort(byOrder);
  const byId = new Map(cards.map((card) => [text(card.id), card]));
  const jobs = items.filter((item) => item.kind === "job").map(readJob);
  const isClosed = (card: Item) => card.stands === "done" || card.stands === "dropped";
  const holder = (card: Item) => (typeof card.inside === "string" ? byId.get(card.inside) : undefined);
  const today = calendarDay(new Date(now), zone);
  const isToday = (at: number | null) => at !== null && calendarDay(new Date(at), zone) === today;
  const closedToday = (card: Item) => isToday(time(card.closed_at));
  const at = (ms: number) => clock(new Date(ms).toISOString(), zone, now);
  // A finished card is listed under the finished card holding it only when
  // both finished today or both before, so each is listed, and counted, by
  // its own day.
  const underHolder = (card: Item) => {
    const parent = holder(card);
    return parent !== undefined && isClosed(parent) && closedToday(parent) === closedToday(card);
  };

  const view = (card: Item): CardView => {
    const id = text(card.id);
    const waits = card.waits === true;
    const closed = isClosed(card);
    const dropped = card.stands === "dropped";
    const answer = isItem(card.answer) ? card.answer : null;
    const picked = answer && Array.isArray(answer.picked) ? answer.picked.map(text) : [];
    const words = answer ? text(answer.words) : "";
    const labels = Array.isArray(card.choices) ? card.choices.map(text) : [];
    const question = waits ? text(card.question) : "";
    const mine = jobs.filter((job) => job.card === id);
    const working = mine.filter((job) => job.status === "at work");
    const starts = working.map((job) => job.start ?? job.asked).filter((start): start is number => start !== null);
    const finisher = mine
      .filter((job) => job.status === "done" && job.end !== null)
      .sort((a, b) => (b.end ?? 0) - (a.end ?? 0))[0];
    const made = time(card.made_at);
    const holds = card.card_kind === "group" || cards.some((inner) => inner.inside === id);
    return {
      id,
      title: text(card.title),
      revision: Number.isInteger(card.revision) && (card.revision as number) > 0 ? (card.revision as number) : 0,
      text: text(card.text),
      kind: KINDS.includes(text(card.card_kind)) ? text(card.card_kind) : "",
      within: text(holder(card)?.title),
      waits,
      closed,
      dropped,
      mark: waits ? "Needs you" : dropped ? "Dropped" : !closed && (picked.length > 0 || words !== "") ? "Answered" : "",
      asks: ["one", "many", "words"].includes(text(card.asks)) ? text(card.asks) : "",
      question,
      form: `${id}:${question}`,
      choices: labels.map((label) => ({ label, picked: picked.includes(label) })),
      words,
      made: made === null ? "" : at(made),
      age: made === null ? "" : span(now - made),
      workers: unique(working.map((job) => job.member)),
      since: starts.length > 0 ? at(Math.min(...starts)) : "",
      by: finisher ? finisher.member : answer ? "You" : "Aqua",
      closedAt: closed ? clock(text(card.closed_at) || null, zone, now) : "",
      dismiss: closed ? "" : holds ? "Dismiss with all inside" : "Dismiss",
      inside: closed ? cards.filter((inner) => inner.inside === id && isClosed(inner) && underHolder(inner)).sort(newest).map(view) : [],
    };
  };

  const open = cards.filter((card) => !isClosed(card)).map(view);
  const waiting = open.filter((card) => card.waits);
  const rest = open.filter((card) => !card.waits);
  const openMore = number(own.open_more);

  // The finished cards not listed under another, the newest first. The
  // daily binding sends only those finished today, so what it did not send
  // are today's too; a workspace thread's binding sends the most recently
  // finished, so what it did not send finished before those it sent.
  const finished = cards.filter((card) => isClosed(card) && !underHolder(card)).sort(newest);
  const todays = finished.filter(closedToday).map(view);
  const earlier = finished.filter((card) => !closedToday(card)).map(view);
  const daily = state.thread?.kind === "daily";
  const closedMore = number(own.closed_more);
  const todayCount = finishedCount(todays) + (daily ? closedMore : 0);
  const earlierCount = finishedCount(earlier) + (daily ? 0 : closedMore);

  const hues = huesOf(jobs);
  const crew = members(jobs, byId, hues, now, today, zone);
  const atWork = Array.isArray(own.at_work) ? unique(own.at_work.map(text).filter(Boolean)) : crew.filter((m) => m.state === "at_work").map((m) => m.name);
  const dayStart = startOfDay(now, zone);
  const worked = jobs
    .map((job) => ({ job, ran: overlap(job, dayStart, now) }))
    .filter(({ ran }) => ran !== null) as { job: Job; ran: [number, number] }[];
  const minutes = Math.round(worked.reduce((sum, { ran }) => sum + (ran[1] - ran[0]), 0) / MINUTE);
  const openCount = open.length + openMore;
  const bare = cards.length === 0 && openMore === 0 && closedMore === 0;

  // The cards of today, each at the moment it was made and, once finished,
  // at the moment it closed.
  const moments = cards.flatMap((card): { at: number; kind: Mark["kind"]; title: string }[] => {
    const made = time(card.made_at);
    const closed = isClosed(card) ? time(card.closed_at) : null;
    return [
      ...(isToday(made) && made! <= now ? [{ at: made!, kind: "made" as const, title: text(card.title) }] : []),
      ...(isToday(closed) && closed! <= now ? [{ at: closed!, kind: card.stands === "dropped" ? ("dropped" as const) : ("done" as const), title: text(card.title) }] : []),
    ];
  });

  return {
    title: heading(state.thread, text(own.title), now, zone),
    status: bare ? "" : (THREAD_STATUS[text(own.status)] ?? ""),
    said: [
      openCount > 0 ? `${openCount} open` : "",
      number(own.of) > 0 ? `${number(own.done)} of ${number(own.of)} tasks done` : "",
      atWork.length > 0 ? `${listed(atWork)} at work` : "",
      todayCount > 0 ? `${todayCount} finished today` : "",
      minutes > 0 ? `${duration(minutes)} of crew time` : "",
    ].filter(Boolean),
    waiting: [...waiting].sort((a, b) => (time(byId.get(a.id)?.made_at) ?? 0) - (time(byId.get(b.id)?.made_at) ?? 0)),
    asks: (state.asked ?? []).map((item) => {
      const since = time(item.since);
      return {
        id: text(item.id),
        word: ASK_WORDS[text(item.kind)] ?? "",
        label: text(item.label),
        age: since === null ? "" : span(now - since),
      };
    }),
    open: rest,
    openMore,
    today: todays,
    todayCount,
    earlier,
    earlierCount,
    crew,
    hues,
    day: dayLine(moments, worked, hues, now, dayStart, at),
    bare,
  };
}

// The finished cards of a list and those inside each, as the stream counts
// cards.
export function finishedCount(cards: CardView[]): number {
  return cards.reduce((sum, card) => sum + (card.closed ? 1 + finishedCount(card.inside) : 0), 0);
}

// The crew members seen in the jobs: at work first, then asked, then free,
// each group by their latest job, the newest first.
function members(jobs: Job[], cards: Map<string, Item>, hues: Record<string, number>, now: number, today: number, zone: string | null): Member[] {
  const names = unique(jobs.map((job) => job.member).filter(Boolean));
  const rank = { at_work: 0, asked: 1, free: 2 };
  const latest = (job: Job) => Math.max(job.asked ?? 0, job.start ?? 0, job.end ?? 0);
  const onWhat = (job: Job) => text(cards.get(job.card)?.title) || job.title;
  const last = new Map<string, number>();
  return names
    .map((name): Member => {
      const own = jobs.filter((job) => job.member === name).sort((a, b) => latest(b) - latest(a));
      last.set(name, latest(own[0]));
      const working = own.find((job) => job.status === "at work");
      const asked = own.find((job) => job.status === "asked");
      const todays = own.filter((job) => [job.asked, job.start, job.end].some((at) => at !== null && calendarDay(new Date(at), zone) === today));
      const ended = Math.max(-1, ...own.map((job) => job.end ?? -1));
      const said = `${counted(todays.length, "job")} today`;
      const hue = hues[name];
      if (working) return { name, hue, state: "at_work", on: onWhat(working), word: span(now - (working.start ?? working.asked ?? now)), line: said };
      if (asked) return { name, hue, state: "asked", on: onWhat(asked), word: "Asked", line: said };
      const line = ended >= 0 ? `Free since ${clock(new Date(ended).toISOString(), zone, now)} · ${said}` : said;
      return { name, hue, state: "free", on: "", word: "Free", line };
    })
    .sort((a, b) => rank[a.state] - rank[b.state] || (last.get(b.name) ?? 0) - (last.get(a.name) ?? 0));
}

// Today's time line: the cards' moments and each member's jobs that ran
// today, from the earliest of them (on a ten-minute mark, half an hour
// before now at the latest, never before the day began) to now; null on a
// day with neither.
function dayLine(
  moments: { at: number; kind: Mark["kind"]; title: string }[],
  worked: { job: Job; ran: [number, number] }[],
  hues: Record<string, number>,
  now: number,
  dayStart: number,
  at: (ms: number) => string,
): Day | null {
  if (moments.length === 0 && worked.length === 0) return null;
  const earliest = Math.min(...moments.map((moment) => moment.at), ...worked.map(({ ran }) => ran[0]));
  const from = Math.max(dayStart, Math.min(Math.floor(earliest / (10 * MINUTE)) * 10 * MINUTE, now - 30 * MINUTE));
  const width = Math.max(now - from, MINUTE);
  const place = (ms: number) => round(Math.min(100, Math.max(0, ((ms - from) / width) * 100)));
  const words = { made: "made", done: "finished", dropped: "dropped" };
  // The moments of one kind within CROWD of the first of them are one mark.
  const crowds: { kind: Mark["kind"]; left: number; held: typeof moments }[] = [];
  for (const moment of [...moments].sort((a, b) => a.at - b.at)) {
    const left = place(moment.at);
    const crowd = [...crowds].reverse().find((held) => held.kind === moment.kind);
    if (crowd && left - crowd.left < CROWD) crowd.held.push(moment);
    else crowds.push({ kind: moment.kind, left, held: [moment] });
  }
  const marks = crowds.map(({ kind, left, held }): Mark => {
    const [first, last] = [at(held[0].at), at(held[held.length - 1].at)];
    const said =
      held.length === 1
        ? `${held[0].title}: ${words[kind]} ${first}`
        : `${held.length} cards ${words[kind]} ${first === last ? first : `${first} to ${last}`}: ${held.map((moment) => moment.title).join(", ")}`;
    return { left, kind, count: held.length, said };
  });
  const count = (kind: Mark["kind"]) => moments.filter((moment) => moment.kind === kind).length;
  // A lane per member, in the order they first worked today.
  const names = unique([...worked].sort((a, b) => a.ran[0] - b.ran[0]).map(({ job }) => job.member));
  return {
    from: at(from),
    ticks: [0, 1, 2, 3, 4].map((i) => at(from + (width * i) / 4)),
    marks,
    said: [
      count("made") > 0 ? `${counted(count("made"), "card")} made` : "",
      count("done") > 0 ? `${count("done")} finished` : "",
      count("dropped") > 0 ? `${count("dropped")} dropped` : "",
    ]
      .filter(Boolean)
      .join(", "),
    lanes: names.map((name) => {
      const own = worked.filter(({ job }) => job.member === name).sort((a, b) => a.ran[0] - b.ran[0]);
      const bars = own.map(({ job, ran }) => {
        const live = job.status === "at work";
        const left = ((ran[0] - from) / width) * 100;
        return {
          left: round(left),
          width: round(Math.min(100 - left, Math.max(0.8, ((ran[1] - ran[0]) / width) * 100))),
          live,
          said: `${at(ran[0])} to ${live ? "now" : at(ran[1])}`,
        };
      });
      return { name, hue: hues[name], said: `${name}: ${bars.map((bar) => bar.said).join(", ")}`, bars };
    }),
  };
}

// When a job ran between `from` and `to`: from its start (or when it was
// asked, if it has no start) to its end, or to `to` while it is at work;
// null when it did not run then, or never started.
function overlap(job: Job, from: number, to: number): [number, number] | null {
  const start = job.start;
  if (start === null) return null;
  const end = job.end ?? (job.status === "at work" ? to : null);
  if (end === null) return null;
  const a = Math.max(start, from);
  const b = Math.min(end, to);
  return b > a ? [a, b] : null;
}

function readJob(item: Item): Job {
  return {
    id: text(item.id),
    card: text(item.card),
    member: text(item.member),
    title: text(item.title),
    status: text(item.status),
    asked: time(item.asked_at),
    start: time(item.delivered_at),
    end: time(item.ended_at),
  };
}

// "1 job", "3 jobs".
function counted(n: number, word: string): string {
  return `${n} ${word}${n === 1 ? "" : "s"}`;
}

// "Sol", "Sol and Astra", "Sol, Astra and Lin".
function listed(names: string[]): string {
  return names.length <= 1 ? names.join("") : `${names.slice(0, -1).join(", ")} and ${names[names.length - 1]}`;
}

// The crew's time: minutes under an hour, hours with one place under ten,
// whole hours after.
function duration(minutes: number): string {
  if (minutes < 60) return `${minutes} min`;
  const hours = minutes / 60;
  return `${hours < 10 ? hours.toFixed(1) : String(Math.round(hours))} h`;
}

// How long, as a row says it: "under a minute", "31 min", "5 h", "3 d".
export function span(ms: number): string {
  const minutes = Math.floor(Math.max(0, ms) / MINUTE);
  if (minutes < 1) return "under a minute";
  if (minutes < 60) return `${minutes} min`;
  const hours = Math.floor(minutes / 60);
  if (hours < 24) return `${hours} h`;
  return `${Math.floor(hours / 24)} d`;
}

function unique(values: string[]): string[] {
  return [...new Set(values)];
}

function round(n: number): number {
  return Math.round(n * 100) / 100;
}

function number(value: unknown): number {
  return typeof value === "number" && Number.isFinite(value) && value > 0 ? value : 0;
}

// A time of the stream as milliseconds, or null.
function time(value: unknown): number | null {
  if (typeof value !== "string") return null;
  const at = Date.parse(value);
  return Number.isNaN(at) ? null : at;
}

// The card finished last first.
function newest(a: Item, b: Item): number {
  return (time(b.closed_at) ?? 0) - (time(a.closed_at) ?? 0);
}

// By the stream's `order`, a card's rank by when it was made.
function byOrder(a: Item, b: Item): number {
  const rank = (card: Item) => (typeof card.order === "number" ? card.order : Number.MAX_SAFE_INTEGER);
  return rank(a) - rank(b) || text(a.id).localeCompare(text(b.id));
}

// A time as the person reads it in `zone`: "16:14" on the day of `now`,
// "3 Dec 16:14" on another day.
export function clock(iso: string | null, zone: string | null, now: number = Date.now()): string {
  if (!iso) return "";
  const date = new Date(iso);
  if (Number.isNaN(date.getTime())) return "";
  const said = date.toLocaleTimeString(undefined, { hour: "2-digit", minute: "2-digit", timeZone: zone ?? undefined });
  const day = calendarDay(date, zone);
  if (day === calendarDay(new Date(now), zone)) return said;
  const on = new Date(day).toLocaleDateString(undefined, { day: "numeric", month: "short", timeZone: "UTC" });
  return `${on} ${said}`;
}

// The calendar day `at` falls on in the person's zone, as that day's
// midnight in UTC, so days compare alike whatever zone the frame is in.
function calendarDay(at: Date, zone: string | null): number {
  const parts = zoned(at, zone);
  return Date.UTC(parts.year, parts.month - 1, parts.day);
}

// The moment the day of `now` began in the person's zone: `now` less the
// time its clock reads, and once more by what the clock then reads, so a
// day whose clocks moved in the night begins at its own midnight.
function startOfDay(now: number, zone: string | null): number {
  const into = (at: number) => {
    const parts = zoned(new Date(at), zone);
    return ((parts.hour % 24) * 60 + parts.minute) * MINUTE + parts.second * 1000 + (at % 1000);
  };
  const first = now - into(now);
  const off = into(first);
  return off === 0 ? first : off > 12 * 60 * MINUTE ? first + (24 * 60 * MINUTE - off) : first - off;
}

function zoned(at: Date, zone: string | null): { year: number; month: number; day: number; hour: number; minute: number; second: number } {
  const parts = new Intl.DateTimeFormat("en-US", {
    timeZone: zone ?? undefined,
    year: "numeric",
    month: "numeric",
    day: "numeric",
    hour: "numeric",
    minute: "numeric",
    second: "numeric",
    hourCycle: "h23",
  }).formatToParts(at);
  const part = (type: string) => Number(parts.find((p) => p.type === type)?.value);
  return { year: part("year"), month: part("month"), day: part("day"), hour: part("hour"), minute: part("minute"), second: part("second") };
}

// The acts on a card.

// What a change refused `stale` says: another change landed after the one
// it began on, and the card is drawn as it stands now.
export const STALE = "This card changed meanwhile: it shows what stands now";

// What a press says where the person pressed, by the send's answer:
// nothing once the act stands, since the stream's next picture shows it.
const CARD_REFUSED = new Map([
  ["stale", STALE],
  ["invalid_argument", "This card has changed"],
  ["conflict", "This card has changed"],
  ["not_found", "This card is gone"],
  ["rate_limited", "Too many at once: try again in a minute"],
  ["uncertain", "No answer came, so it is not known whether this took: check the card before trying again"],
]);

// `heard` hears the send's answer itself.
async function sendCard(sdk: Sdk, act: Act, heard: (answer: Sent) => void = () => {}): Promise<string | null> {
  const answer = await sdk.card([act]);
  heard(answer);
  if (answer.outcome === "accepted") return null;
  if (answer.outcome === "cancelled") return "Nothing was sent";
  return CARD_REFUSED.get(text(answer.reason)) ?? "Not sent";
}

// A card's title and text as Edit opened them, the revision they were read
// at, which Save names as its base, and what Save sends of them. One Edit
// sends at most once.
export interface Edit {
  card: string;
  read: { title: string; text: string };
  base: number;
  // The revision Edit opened on, which a stale Save's new base leaves alone.
  opened: number;
  sent: boolean;
}

// An Edit of `card`, for the person's press on Edit.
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

// The change Save makes of `edit`: the fields the person changed from what
// they read when Edit opened, so a change of Aqua's to the other field
// stands; null when they changed nothing.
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
    // A refused or dropped Save may be pressed again.
    if (said !== null) edit.sent = false;
    sending(false);
    return said === STALE ? undefined : said;
  });
}

// How long a press's answer is said where the person pressed.
export const SAID_MS = 4_000;

// A waiting card's answer form: the places of the choices picked and the
// words written, kept per card and question (`form`), so a card drawn
// again finds it and a changed question starts afresh.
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

// `draft` with the choice at `index` picked, or let go if it was: on a
// card that asks one, a pick takes the place of the one before it.
export function pick(draft: Draft, card: CardView, index: number): Draft {
  if (draft.picked.includes(index)) return { ...draft, picked: draft.picked.filter((place) => place !== index) };
  const kept = card.asks === "one" ? [] : draft.picked;
  return { ...draft, picked: [...kept, index].sort((a, b) => a - b) };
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

// Answers a card that asks one with the choice at `index`, for the
// person's press on it: one press, one act, with the words the form holds.
export function chooseCard(sdk: Sdk, card: CardView, draft: Draft, index: number): Promise<string | null> {
  return answerCard(sdk, card, { ...draft, picked: [index] });
}

// Dismisses an open card, for the person's press on Dismiss.
export function dismissCard(sdk: Sdk, card: CardView): Promise<string | null> {
  return sendCard(sdk, { card: card.id, act: "dismiss" });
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

// Keeps a stream open by the delivery contract. The SDK opens an opened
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
