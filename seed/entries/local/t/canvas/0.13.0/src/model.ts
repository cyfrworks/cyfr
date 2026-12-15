// Everything the canvas does apart from drawing: the SDK calls, the streams
// it keeps open, and how each stream's events fold into the state
// Canvas.tsx draws. Its TypeScript is types only, so the canvas's tests run this file
// as it is.

// window.cyfr on a canvas, as the SDK declares it (apps/cyfr/assets/js/sdk/client.js).
export interface Sdk {
  // Answers the function that stops the handler hearing more.
  on(
    event: "installed" | "covered" | "posture" | "state" | "canvas",
    handler: (value: unknown) => void
  ): (() => void) | void;
  // Besides each change, the handler hears the delivery contract's
  // `snapshot`, `resync`, `stale`, `unavailable` and `denied`.
  stream(name: string, subject: string | null, onEvent: (event: StreamEvent) => void): Promise<StreamHandle>;
  // Answers the shell's answer to the open.
  open(ref: string, on?: { kind: string; id: string } | null): Promise<Opened>;
  // One of CYFR's own pages by its key, or `aqua` or `chat`, at the
  // record `ref` names where the page has one.
  settings(page: string, ref?: string | null): void;
  // Each widget the document names replaces that widget's whole entry, and
  // a `canvas` it names replaces the stored one whole.
  prefs(document: { widgets?: Record<string, { on: boolean }>; canvas?: Record<string, unknown> }): Promise<Written>;
  // `prefs` is the person's preferences document for this canvas, null
  // until the canvas's open arrives.
  readonly canvas: { prefs: { document: unknown; revision: number } } | null;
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
  ready(): void;
}

// The thread a canvas is bound to: the daily thread (`id` `daily`), a
// workspace thread, or a shared thread, a chat of several people.
export interface Thread {
  kind: "daily" | "workspace" | "shared";
  id: string;
  title: string;
}

// One act on one card the canvas sends: this canvas declares the answer
// (`answer.words`), the dismissal and the change of a card's title and
// text (`change.words`). A change names its `base`, the card's revision
// the edit began on, and is refused `stale` once another change has
// landed after it.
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

// `suspended` while the canvas is hidden, opened again once it is shown.
export type StreamState = "live" | "unavailable" | "suspended" | "stale" | "denied" | "ended";

export interface StreamHandle {
  close(): void;
  closed: Promise<void>;
  readonly state: StreamState;
}

// An open's answer: `cancelled` with `too_soon` when the tap came within a
// few seconds of the last spend of the person's activation.
export interface Opened {
  outcome: "opened" | "refused" | "cancelled";
  reason?: string;
}

// A write's answer: on `stale`, `document` is the one another write left.
export interface Written {
  outcome: "saved" | "stale" | "refused" | "cancelled";
  document?: unknown;
  revision?: number;
  reason?: string;
}

export interface InstalledTincture {
  ref: string;
  name: string;
  // The manifest's emoji, or null for a tincture that names none.
  icon: string | null;
  // Whether the tincture is open on this canvas, minimised included.
  open: boolean;
}

// A rectangle of the canvas's own page, in CSS pixels.
export interface Rect {
  x: number;
  y: number;
  width: number;
  height: number;
}

export type Posture = "desk" | "hand";

// One event's data: the stream's fields, as JSON.
export type Item = Record<string, unknown>;

export interface State {
  // The shell's list once it has told it; null until then, so an empty
  // list is one the shell told, never one not yet heard.
  tinctures: InstalledTincture[] | null;
  // One entry per run, the latest change first.
  runs: Item[];
  // By schedule id.
  schedules: Map<string, { schedule: Item }>;
  // The last schedule runs, newest first.
  scheduleRuns: Item[];
  // A stream refused at open, and the sentence it was refused with.
  refusals: Record<string, string>;
  // Per stream, the highest revision heard of each item by its key, a
  // removed item's kept, so an older change cannot bring it back.
  revisions: Record<string, Record<string, number>>;
  // Per stream, the keys its picture has named since it began, while one
  // is being read (from an open or a `resync` until its `snapshot`).
  pictures: Record<string, string[] | null>;
  // Per stream, its delivery state when it is not live.
  delivery: Record<string, Delivery>;
  // The streams whose picture has been whole once (a `snapshot` heard), so
  // an empty list of one is one the stream told, never one not yet heard.
  told: string[];
  // What the windows over the canvas cover of it, as the shell tells it.
  covered: Rect[];
  // The posture the shell tells it, or null before it has.
  posture: Posture | null;
  // The person's preferences document, as the shell last told it.
  prefs: Item;
  // How the person's CYFR stands (`system.changes`, one whole status), or
  // null before it is read and once it is denied.
  system: Item | null;
  // The thread this canvas draws, as the SDK tells it.
  thread: Thread | null;
  // The person's time zone, which every date and time is said in, as the
  // canvas's open tells it; null before it has, the frame's own then.
  zone: string | null;
  // The picture of `cards.changes`: its cards, jobs, files and threads,
  // by their ids.
  cards: Map<string, Item>;
}

// A stream's state besides live (the delivery contract, `canvas.catalog`):
// its picture past its bound (`stale`, as of `at`), unreadable for now
// (`unavailable`, opened again at `at`), or refused for good (`denied`).
export interface Delivery {
  state: "stale" | "unavailable" | "denied";
  at: string | null;
}

export const CARDS = "cards.changes";
export const STREAMS = ["runs.changes", "schedules.changes", "schedule_runs.changes", "system.changes", CARDS];
// The field that names an item of each stream; the status names none.
const KEYS: Record<string, string> = {
  "runs.changes": "execution_id",
  "schedules.changes": "schedule_id",
  "schedule_runs.changes": "occurrence_id",
  [CARDS]: "id",
};
// The kinds of item a picture of the cards holds. When the thread's cards
// move, the page hears a `resync` and a fresh picture, never an item of the
// move.
export const CARD_ITEMS = ["card", "job", "file", "thread"];
// The sections, each a widget of the preferences document.
export const WIDGETS = ["attention", "runs", "tinctures", "schedules"];
export const MAX_RUNS = 20;
export const MAX_SCHEDULE_RUNS = 10;

// Pauses before opening again a stream whose first open got no answer, or
// one the endpoint ended with no refusal, growing while opens fail.
export const RETRY_MS = [2_000, 5_000, 15_000, 60_000];

// The class cyfr.stream() rejects an open with when the endpoint gave no
// answer on it: it could not be reached, the connection broke or timed
// out, or it answered a server error. Opening it again later may succeed;
// any other rejection is a refusal, which opening it again meets again.
const UNANSWERED = "unavailable";

export const EMPTY: State = {
  tinctures: null,
  runs: [],
  schedules: new Map(),
  scheduleRuns: [],
  refusals: {},
  revisions: {},
  pictures: {},
  delivery: {},
  told: [],
  covered: [],
  posture: null,
  prefs: {},
  system: null,
  thread: null,
  zone: null,
  cards: new Map(),
};

// Opens the canvas's streams and hands `onChange` each new state. Calls
// `ready()` once, when every stream's first open has its answer: opened,
// refused, or unanswered and to be tried again. Answers the function that
// stops it all.
export function start(sdk: Sdk, onChange: (state: State) => void): () => void {
  let state = bound(canvas(EMPTY, sdk.canvas), sdk.thread);
  let stopped = false;
  const change = (next: State) => {
    if (stopped) return;
    state = next;
    onChange(state);
  };

  const offs = [
    sdk.on("installed", (list) => change(installed(state, list))),
    sdk.on("covered", (rects) => change(covered(state, rects))),
    sdk.on("posture", (posture) => change(postured(state, posture))),
    sdk.on("canvas", (value) => change(bound(canvas(state, value), sdk.thread))),
  ];

  const followers = STREAMS.map((name) =>
    follow(sdk, name, {
      change: (item, revision) => change(fold(state, name, item, revision)),
      resync: () => change(resynced(state, name)),
      snapshot: () => change(snapshotted(state, name)),
      delivery: (kind, at) => change(delivered(state, name, kind, at)),
      refused: (error) => change(refused(state, name, error)),
    })
  );

  Promise.allSettled(followers.map((follower) => follower.first)).then(() => {
    if (!stopped) sdk.ready();
  });

  return () => {
    stopped = true;
    offs.forEach((off) => off && off());
    followers.forEach((follower) => follower.stop());
  };
}

// What a tap on a tincture's tile says when the shell opened nothing for
// another reason: it did not take that tap, or could not open the tincture.
export const NOT_OPENED = "Not opened: tap again";

// What a tap on the tile of a tincture the shell no longer lists says.
export const NOT_INSTALLED = "It is no longer installed";

// What a tap on a tincture's tile says when the shell's answer never came
// (the SDK's `uncertain`): the shell may have opened the tincture before its
// answer was lost, so it claims nothing about whether it opened.
export const NO_ANSWER = "No answer yet";

// Opens a tincture, for the person's tap on its tile. Answers what the
// tile says, or null: a tincture the shell opened shows as its window, and
// a tap the shell dropped for coming too soon the shell itself says. Every
// other answer says something, so a tap that opens nothing is never
// silent.
export async function openTincture(sdk: Sdk, tincture: InstalledTincture): Promise<string | null> {
  const answer = await sdk.open(tincture.ref);
  if (answer.outcome === "opened") return null;
  if (answer.outcome === "cancelled" && answer.reason === "too_soon") return null;
  if (answer.outcome === "refused" && answer.reason === "not_found") return NOT_INSTALLED;
  if (answer.outcome === "refused" && answer.reason === "uncertain") return NO_ANSWER;
  return NOT_OPENED;
}

// How long a tap's answer is said where the person tapped.
export const SAID_MS = 4_000;

// What a tap's answer says where the person tapped, shown through `show`
// for SAID_MS after the last answer: each answer restarts that moment, the
// same words again included, so a tap answered as the one before it is
// said for as long; null clears it at once.
export function sayer<T = string>(show: (said: T | null) => void): {
  say: (said: T | null) => void;
  stop: () => void;
} {
  let timer: ReturnType<typeof setTimeout> | null = null;
  const stop = () => {
    if (timer !== null) clearTimeout(timer);
    timer = null;
  };
  const say = (said: T | null) => {
    stop();
    show(said);
    if (said !== null) {
      timer = setTimeout(() => {
        timer = null;
        show(null);
      }, SAID_MS);
    }
  };
  return { say, stop };
}

// Opens a run's page, the Dashboard's Executions page at that run, where
// its sentence is.
export function showRun(sdk: Sdk, row: RunRow): void {
  sdk.settings("executions", row.id);
}

// Shows or hides a section, for the person's tap: one tap, one write. A
// write that came second to another is not written again, since only the
// person's input carries a write: its answer holds the current document,
// which the page shows (through the `canvas` event) for the next tap.
export async function showWidget(sdk: Sdk, widget: string, on: boolean): Promise<Written> {
  return sdk.prefs({ widgets: { [widget]: { on } } });
}

// Whether the document shows the widget: every widget is shown until its
// entry says `on: false`.
export function isShown(document: unknown, widget: string): boolean {
  const widgets = isItem(document) && isItem(document.widgets) ? document.widgets : {};
  const entry = widgets[widget];
  return !(isItem(entry) && entry.on === false);
}

export function hidden(state: State): string[] {
  return WIDGETS.filter((widget) => !isShown(state.prefs, widget));
}

// A first step the canvas offers: one of CYFR's own pages, the field of
// the preferences' `canvas` that hides it, and, for a step CYFR can see
// taken, whether it is.
export interface Step {
  page: string;
  field: string;
  title: string;
  text: string;
  done?: (state: State) => boolean;
}

// The first steps, in the order they are offered.
export const STEPS: Step[] = [
  {
    page: "aqua_setup",
    field: "hide_aqua_setup",
    title: "Set up Aqua",
    text: "Aqua makes tinctures and reagents for you and runs them.",
    // Done, so neither offered nor hidden, until the status is told.
    done: (state) => !told(state, "system.changes") || state.system?.model_connected === true,
  },
  {
    page: "canvases",
    field: "hide_canvases",
    title: "Choose a canvas",
    text: "Pick the canvas your threads are drawn on, on Aqua's page, or ask Aqua to change it.",
    // The daily thread's step, offered once the open names the daily thread:
    // a workspace thread's canvas is the one its Aqua set or the default.
    done: (state) => state.thread?.kind !== "daily",
  },
];

// The first steps: each offered, in order, until the person hides it or
// it is done, and the hidden ones not done, which "Getting started" offers
// again. Opening a step's page hides nothing: one tap carries one verb to
// the shell, so the tap that opens the page cannot also write the
// preferences.
export function firstSteps(state: State): { offered: Step[]; hidden: Step[] } {
  const kept = canvasFields(state.prefs);
  const open = STEPS.filter((step) => !step.done?.(state));
  return {
    offered: open.filter((step) => kept[step.field] !== true),
    hidden: open.filter((step) => kept[step.field] === true),
  };
}

// Opens a step's page, for the person's tap.
export function takeStep(sdk: Sdk, step: Step): void {
  sdk.settings(step.page);
}

// Hides a step, for the person's tap: one tap, one write, of the whole
// `canvas` the canvas holds with the step's field set, since a written
// `canvas` replaces the stored one whole.
export async function hideStep(sdk: Sdk, state: State, step: Step): Promise<Written> {
  return sdk.prefs({ canvas: { ...canvasFields(state.prefs), [step.field]: true } });
}

// Offers every hidden step again, for the person's tap on "Getting
// started": the held `canvas` without the steps' fields.
export async function showSteps(sdk: Sdk, state: State): Promise<Written> {
  const kept = { ...canvasFields(state.prefs) };
  for (const step of STEPS) delete kept[step.field];
  return sdk.prefs({ canvas: kept });
}

function canvasFields(document: unknown): Item {
  return isItem(document) && isItem(document.canvas) ? document.canvas : {};
}

export function installed(state: State, list: unknown): State {
  const tinctures = Array.isArray(list) ? list.filter(isTincture) : [];
  return {
    ...state,
    tinctures: tinctures.map((tincture) => ({
      ref: tincture.ref,
      name: tincture.name,
      icon: typeof tincture.icon === "string" && tincture.icon !== "" ? tincture.icon : null,
      open: tincture.open === true,
    })),
  };
}

export function covered(state: State, rects: unknown): State {
  return { ...state, covered: Array.isArray(rects) ? rects.filter(isRect) : [] };
}

export function postured(state: State, posture: unknown): State {
  return posture === "desk" || posture === "hand" ? { ...state, posture } : state;
}

// The person's preferences and time zone, as the canvas's open tells them.
export function canvas(state: State, value: unknown): State {
  if (!isItem(value)) return state;
  const prefs = isItem(value.prefs) && isItem(value.prefs.document) ? value.prefs.document : state.prefs;
  const appearance = isItem(value.appearance) ? value.appearance : {};
  const zone = typeof appearance.time_zone === "string" ? appearance.time_zone : state.zone;
  return { ...state, prefs, zone };
}

// The thread the canvas draws, as the SDK holds it from the canvas's open.
export function bound(state: State, thread: unknown): State {
  if (!isItem(thread) || typeof thread.id !== "string") return state;
  if (thread.kind !== "daily" && thread.kind !== "workspace" && thread.kind !== "shared") return state;
  return { ...state, thread: { kind: thread.kind, id: thread.id, title: text(thread.title) } };
}

// What an empty board says once the cards are told. In a shared thread no
// Aqua writes a card unasked and nobody adds one by hand, so there it says
// to ask Aqua, which puts one on the board for its person.
export function emptyWords(thread: Thread | null): string {
  return thread?.kind === "shared"
    ? "No cards yet. Ask your Aqua to add one."
    : "No cards yet. Aqua writes them here as you talk.";
}

// One change of `stream`, whole, at `revision`: kept only above the
// revision its item last had, an equal one being the same change heard
// again; a removal takes the item away and keeps its revision. A change
// that names no item is a notice, shown and never compared.
export function fold(state: State, stream: string, item: Item, revision: number | null = null): State {
  if (stream === CARDS && !CARD_ITEMS.includes(text(item.kind))) return state;
  // An agent's run is Aqua's turn, whose outcome its chat shows: the runs
  // the canvas lists and counts are the reagents'.
  if (stream === "runs.changes" && text(item.reference).startsWith("agent:")) return state;
  const key = keyOf(stream, item);
  let next = state;
  if (key !== null) {
    const held = state.revisions[stream]?.[key];
    if (revision !== null && held !== undefined && revision <= held) return state;
    const picture = state.pictures[stream];
    next = {
      ...state,
      revisions:
        revision === null ? state.revisions : { ...state.revisions, [stream]: { ...state.revisions[stream], [key]: revision } },
      pictures: picture ? { ...state.pictures, [stream]: [...picture, key] } : state.pictures,
    };
  }
  switch (stream) {
    case "runs.changes":
      return { ...next, runs: keepRun(next.runs, item) };
    case "schedules.changes":
      return { ...next, schedules: keepSchedule(next.schedules, item) };
    case "schedule_runs.changes":
      return { ...next, scheduleRuns: keepScheduleRun(next.scheduleRuns, item) };
    case "system.changes":
      return { ...next, system: item };
    case CARDS:
      return key === null ? next : { ...next, cards: new Map(next.cards).set(key, item) };
    default:
      return next;
  }
}

// A fresh picture of `stream` begins (an open, or a `resync`): what it names
// until its `snapshot` is all that stream holds then, and its revisions,
// another subscription's, are compared with nothing held before.
export function resynced(state: State, stream: string): State {
  return {
    ...state,
    pictures: { ...state.pictures, [stream]: [] },
    revisions: { ...state.revisions, [stream]: {} },
  };
}

// The picture of `stream` is whole: every item it did not name is gone, and
// the stream is live again.
export function snapshotted(state: State, stream: string): State {
  const named = state.pictures[stream];
  const delivery = { ...state.delivery };
  delete delivery[stream];
  const told = state.told.includes(stream) ? state.told : [...state.told, stream];
  const next = { ...state, delivery, told, pictures: { ...state.pictures, [stream]: null } };
  if (!named) return next;
  const keep = new Set(named);
  const kept = (item: Item) => keep.has(text(item[KEYS[stream]]));
  switch (stream) {
    case "runs.changes":
      return { ...next, runs: next.runs.filter(kept) };
    case "schedules.changes":
      return { ...next, schedules: new Map([...next.schedules].filter(([id]) => keep.has(id))) };
    case "schedule_runs.changes":
      return { ...next, scheduleRuns: next.scheduleRuns.filter(kept) };
    case CARDS:
      return { ...next, cards: new Map([...next.cards].filter(([id]) => keep.has(id))) };
    default:
      return next;
  }
}

// Whether `stream`'s picture has been whole once: until it has, the canvas
// says nothing of its list being empty.
export function told(state: State, stream: string): boolean {
  return state.told.includes(stream);
}

// `stream` turned stale, unavailable or denied. Denied ends it: what it
// held goes, the list is no longer told, and the section says it is no
// longer open to this canvas.
export function delivered(state: State, stream: string, kind: Delivery["state"], at: string | null): State {
  const next = { ...state, delivery: { ...state.delivery, [stream]: { state: kind, at } } };
  if (kind !== "denied") return next;
  const cleared = {
    ...next,
    revisions: { ...next.revisions, [stream]: {} },
    pictures: { ...next.pictures, [stream]: null },
    told: next.told.filter((name) => name !== stream),
  };
  if (stream === "runs.changes") return { ...cleared, runs: [] };
  if (stream === "schedules.changes") return { ...cleared, schedules: new Map() };
  if (stream === "schedule_runs.changes") return { ...cleared, scheduleRuns: [] };
  if (stream === "system.changes") return { ...cleared, system: null };
  if (stream === CARDS) return { ...cleared, cards: new Map() };
  return cleared;
}

// What a section reading `streams` says of their delivery, the worst of
// them, or null while every one is live.
export function deliveryNote(state: State, streams: string[]): { state: Delivery["state"]; text: string } | null {
  const rank = { stale: 1, unavailable: 2, denied: 3 };
  let worst: Delivery | null = null;
  for (const stream of streams) {
    const held = state.delivery[stream];
    if (held && (!worst || rank[held.state] > rank[worst.state])) worst = held;
  }
  if (!worst) return null;
  const time = clock(worst.at, state.zone);
  if (worst.state === "denied") return { state: "denied", text: "No longer open to this canvas." };
  if (worst.state === "unavailable") {
    return { state: "unavailable", text: time ? `Can't be read now · trying again at ${time}` : "Can't be read now" };
  }
  return { state: "stale", text: time ? `As of ${time}` : "Not fresh" };
}

// A time as the person reads it in `zone`: "16:14" today, "3 Dec 16:14"
// on an earlier or later day.
function clock(iso: string | null, zone: string | null): string {
  if (!iso) return "";
  const date = new Date(iso);
  if (Number.isNaN(date.getTime())) return "";
  const time = date.toLocaleTimeString(undefined, { hour: "2-digit", minute: "2-digit", timeZone: zone ?? undefined });
  const day = calendarDay(date, zone);
  return day === calendarDay(new Date(), zone) ? time : `${said(day, { day: "numeric", month: "short" })} ${time}`;
}

// The calendar day `at` falls on in the person's zone (the frame's own
// while the canvas has none), as that day's midnight in UTC, so days
// compare, count and are said alike whatever zone the frame is in. Every
// day the canvas names is read here.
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

// A calendar day `calendarDay` answered, in the person's locale.
function said(day: number, options: Intl.DateTimeFormatOptions): string {
  return new Date(day).toLocaleDateString(undefined, { ...options, timeZone: "UTC" });
}

function keyOf(stream: string, item: Item): string | null {
  const key = KEYS[stream] ? item[KEYS[stream]] : undefined;
  return typeof key === "string" && key !== "" ? key : null;
}

export function refused(state: State, stream: string, error: unknown): State {
  const message = error instanceof Error ? error.message : "";
  const sentence = message || "This stream could not be opened.";
  return { ...state, refusals: { ...state.refusals, [stream]: sentence } };
}

// The thread's cards, as Canvas.tsx draws them.

// The kinds of card drawn by a look of their own; any other is drawn plain.
export const KINDS = ["task", "question", "note", "group"];

// A card as the canvas draws it, from its item and the jobs and files
// that name it. Its `params` are not read: this canvas declares no layout
// for them, so it draws every card by its standard fields.
export interface CardView {
  id: string;
  // The card's revision as it is drawn, which a change names as its base
  // and a link's open as the text it was read from.
  revision: number;
  title: string;
  text: string;
  // One of KINDS, or "" for a kind drawn plain.
  kind: string;
  // How it stands, in the canvas's words: "Needs you" while it waits.
  mark: string;
  waits: boolean;
  closed: boolean;
  // What it asks: "one" or "many" of its choices, "words", or "" for
  // nothing.
  asks: string;
  // The identity of the question it asks as it reads now, which an answer
  // names; "" while it waits for nothing.
  question: string;
  // What its answer form is keyed by: the card and its question, so a
  // draft lives as long as the question it was written under.
  form: string;
  // Its choices, each with whether the answer picked it.
  choices: { label: string; picked: boolean }[];
  // The words of its answer, when the answer has any.
  words: string;
  // "1 of 3 tasks done", for a card with tasks inside it.
  count: string | null;
  jobs: JobView[];
  jobsMore: number;
  files: { id: string; name: string }[];
  filesMore: number;
  // The cards inside it the picture holds, in its order.
  inside: CardView[];
  // What its Dismiss says: that the cards inside go with it, on a group
  // and on a card shown holding any, with no count, since the picture is
  // a window and may hold only some of them. Only an open card offers
  // Dismiss: CYFR takes no act on a card marked done or dropped.
  dismiss: string;
}

export interface JobView {
  id: string;
  member: string;
  title: string;
  status: string;
  // When it was handed over and when it ended, as clock times, with the
  // day when it is not today; "" for one the job does not carry, as a job
  // still running has no end.
  asked: string;
  ended: string;
}

// A workspace thread as the daily thread's canvas sums it up.
export interface Summary {
  id: string;
  title: string;
  status: string;
  waits: boolean;
  // "1 of 2 tasks done", for a thread with tasks.
  count: string | null;
  atWork: string[];
}

export interface Board {
  // The bound thread's own title and how it stands, from its own item.
  title: string;
  status: string;
  count: string | null;
  atWork: string[];
  // The cards no other card holds: open ones, those that wait first, then
  // closed ones; each in the stream's order.
  open: CardView[];
  closed: CardView[];
  // What the line the closed ones fold into counts (`finishedCount`), with
  // the closed cards the stream did not send.
  finished: number;
  // The jobs that name no card the picture holds.
  jobs: JobView[];
  // On the daily thread, each workspace thread, those that need the
  // person first, as the stream sends them.
  threads: Summary[];
  // The thread's open cards, as the stream counts them: each card once,
  // a group and each card inside it alike, those sent and `open_more`.
  openCount: number;
  // How many the stream did not send: open cards, closed ones, jobs that
  // name no card and workspace threads.
  openMore: number;
  closedMore: number;
  jobsMore: number;
  threadsMore: number;
}

// How a card stands, in the canvas's words, and a thread, in the words
// Aqua's panel says it in.
const STANDS: Record<string, string> = { open: "Open", done: "Done", dropped: "Dropped" };
const THREAD_STATUS: Record<string, string> = {
  open: "Working",
  needs_you: "Needs you",
  done: "Finished",
  stopped: "Stopped",
  error: "Error",
};

// What the canvas draws of the picture it holds of its thread's cards.
export function board(state: State): Board {
  const items = [...state.cards.values()];
  // The bound thread's own item, which carries the picture's counts.
  const own: Item = (state.thread && state.cards.get(state.thread.id)) || {};
  const cards = items.filter((item) => item.kind === "card").sort(byOrder);
  const ids = new Set(cards.map((card) => text(card.id)));
  const jobs = items.filter((item) => item.kind === "job");
  const files = items.filter((item) => item.kind === "file");

  const view = (card: Item): CardView => {
    const id = text(card.id);
    const waits = card.waits === true;
    const answer = isItem(card.answer) ? card.answer : {};
    const picked = Array.isArray(answer.picked) ? answer.picked.map(text) : [];
    const labels = Array.isArray(card.choices) ? card.choices.map(text) : [];
    const question = waits ? text(card.question) : "";
    const inside = cards.filter((inner) => inner.inside === id).map(view);
    return {
      id,
      revision: whole(card.revision),
      title: text(card.title),
      text: text(card.text),
      kind: KINDS.includes(text(card.card_kind)) ? text(card.card_kind) : "",
      mark: waits ? "Needs you" : STANDS[text(card.stands)] ?? "",
      waits,
      closed: card.stands === "done" || card.stands === "dropped",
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
      inside,
      dismiss: card.card_kind === "group" || inside.length > 0 ? "Dismiss with all inside" : "Dismiss",
    };
  };

  const top = cards.filter((card) => !(typeof card.inside === "string" && ids.has(card.inside))).map(view);
  const closed = top.filter((card) => card.closed);
  return {
    title: text(own.title) || state.thread?.title || "",
    status: THREAD_STATUS[text(own.status)] ?? "",
    count: tally(own.done, own.of),
    atWork: Array.isArray(own.at_work) ? own.at_work.map(text).filter(Boolean) : [],
    open: [...top.filter((card) => !card.closed && card.waits), ...top.filter((card) => !card.closed && !card.waits)],
    closed,
    finished: finishedCount(closed) + number(own.closed_more),
    jobs: jobs
      .filter((job) => !(typeof job.card === "string" && ids.has(job.card)))
      .sort(byAsked)
      .map((job) => jobView(job, state.zone)),
    threads: items
      .filter((item) => item.kind === "thread" && item.id !== state.thread?.id)
      .map((item) => ({
        id: text(item.id),
        title: text(item.title),
        status: THREAD_STATUS[text(item.status)] ?? "",
        waits: item.status === "needs_you",
        count: tally(item.done, item.of),
        atWork: Array.isArray(item.at_work) ? item.at_work.map(text).filter(Boolean) : [],
      }))
      .sort((a, b) => Number(b.waits) - Number(a.waits)),
    openCount: cards.filter((card) => card.stands === "open").length + number(own.open_more),
    openMore: number(own.open_more),
    closedMore: number(own.closed_more),
    jobsMore: number(own.jobs_more),
    threadsMore: number(own.threads_more),
  };
}

// The finished cards of a list, those marked done or dropped, fold into
// one line, "Finished · n", which Show opens: n counts each finished card
// and each finished card inside one, as the stream counts cards. A card
// inside a finished one is drawn inside it once the line is open.
export function finishedCount(cards: CardView[]): number {
  return cards.reduce((sum, card) => sum + (card.closed ? 1 + finishedCount(card.inside) : 0), 0);
}

function jobView(job: Item, zone: string | null): JobView {
  return {
    id: text(job.id),
    member: text(job.member),
    title: text(job.title),
    status: text(job.status),
    asked: clock(typeof job.asked_at === "string" ? job.asked_at : null, zone),
    ended: clock(typeof job.ended_at === "string" ? job.ended_at : null, zone),
  };
}

// Who is at work in a thread, by name: "Ada, Lin at work"; "" for no one.
export function atWork(names: string[]): string {
  return names.length > 0 ? `${names.join(", ")} at work` : "";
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

// A waiting card's answer form: the places of the choices picked and the
// words written. One is kept per card and question (`form`), here and not
// in the form drawn, so a new picture of the same question keeps it, a
// form drawn again under a group Aqua moved the card into finds it, and a
// changed question starts a fresh one.
export interface Draft {
  picked: number[];
  words: string;
}

export const BLANK: Draft = Object.freeze({ picked: [], words: "" }) as Draft;

const drafts = new Map<string, Draft>();

// The draft of `card`'s form, blank until the person starts one.
export function draftOf(card: CardView): Draft {
  return drafts.get(card.form) ?? BLANK;
}

// Keeps `draft` as `card`'s form's, and answers it.
export function keepDraft(card: CardView, draft: Draft): Draft {
  drafts.set(card.form, draft);
  return draft;
}

// The most an answer's words hold, in code points, as CYFR counts them
// (Prima.Card.words_max/0): an emoji is one, a letter with a combining
// mark two. A textarea's maxLength counts UTF-16 units, so the box cuts
// its words itself (`boundWords`).
export const WORDS_MAX = 4_096;

// What Send says of words past WORDS_MAX.
export const TOO_LONG = "This answer is too long: at most 4,096 characters";

// `words` as the box keeps them: cut at WORDS_MAX code points.
export function boundWords(words: string): string {
  const points = Array.from(words);
  return points.length > WORDS_MAX ? points.slice(0, WORDS_MAX).join("") : words;
}

// What Send says when the form holds nothing.
export const EMPTY_ANSWER = "Pick a choice or write an answer first";

// `draft` with the choice at `index` picked, or let go if it was: on a
// card that asks one, a pick takes the place of the one before it.
export function pick(draft: Draft, card: CardView, index: number): Draft {
  if (draft.picked.includes(index)) return { ...draft, picked: draft.picked.filter((place) => place !== index) };
  const kept = card.asks === "one" ? [] : draft.picked;
  return { ...draft, picked: [...kept, index].sort((a, b) => a - b) };
}

// The answer `draft` makes of `card`: its question, the places picked and
// the words written, each left out when empty; null when it holds
// neither.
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

// Answers a card with what its form holds, for the person's Send: one
// Send, one act. A form that holds nothing, or words past WORDS_MAX,
// sends nothing and says so. An answer that stands lets its draft go.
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

// Shows a workspace thread, for the person's press on its summary.
export function showThread(sdk: Sdk, thread: Summary): void {
  sdk.settings("aqua", thread.id);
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

// What Canvas.tsx draws.

// An entry the held runs hit: by its reference without its version, so
// its versions are one entry, or, for a reference the canvas cannot read,
// by that reference's text, with no ref.
export interface Entry {
  ref: string | null;
  name: string;
  count: number;
}

export interface Cause {
  cause: string;
  // What the page shows for the cause: the canvas's few words for it.
  short: string;
  // How many of the held runs failed for it.
  count: number;
  entries: Entry[];
}

// The held runs that failed, grouped by the cause they read as, each with
// the entries it hit, most often first; the causes most often first. A
// failure with no error, or with a cause the canvas has no words for,
// reads as `failed`. Every class reads as exactly one cause
// (Cyfr.Bus.Payload).
export function causes(state: State): Cause[] {
  const groups = new Map<string, Cause>();
  for (const run of state.runs) {
    if (run.kind !== "failed") continue;
    const error = isItem(run.error) ? run.error : {};
    const why = SHORT_REASONS.has(text(error.cause)) ? text(error.cause) : "failed";
    const cause = groups.get(why) ?? {
      cause: why,
      short: shortReason(why),
      count: 0,
      entries: [],
    };
    cause.count += 1;
    const reference = text(run.reference);
    const ref = entryRef(reference);
    const name = ref === null ? reference : entryName(reference);
    const entry = cause.entries.find((e) => e.ref === ref && e.name === name);
    if (entry) entry.count += 1;
    else cause.entries.push({ ref, name, count: 1 });
    groups.set(why, cause);
  }
  const ordered = [...groups.values()];
  for (const cause of ordered) cause.entries.sort(byCount);
  return ordered.sort((a, b) => b.count - a.count || a.cause.localeCompare(b.cause));
}

// A few words for a failure, by its cause: the canvas's own, since the
// readable sentence each cause has in the stream's shape reaches the
// catalog and not the page. A class is never shown.
const SHORT_REASONS = new Map([
  ["failed", "Failed"],
  ["needs_setup", "Needs setup"],
  ["unavailable", "Unavailable"],
  ["timed_out", "Timed out"],
  ["cancelled", "Cancelled"],
  ["rate_limited", "Rate limited"],
  ["refused", "Refused"],
  ["bad_input", "Bad input"],
  ["not_found", "Not found"],
  ["stopped_at_question", "Stopped at a question"],
  ["uncertain", "Outcome uncertain"],
]);

export function shortReason(cause: string): string {
  return SHORT_REASONS.get(cause) ?? "Failed";
}

// Whose the runs listed are, said on a workspace thread's canvas, whose
// heading names the workspace: the stream carries the whole CYFR's runs.
// Null on the daily thread's, which stands for it all.
export function scope(thread: Thread | null): string | null {
  return thread?.kind === "workspace" ? "From all of your CYFR, not this workspace alone." : null;
}

// What the day says: the date, and one sentence about the held runs.
export function today(state: State, now: Date): { date: string; sentence: string } {
  const date = said(calendarDay(now, state.zone), { weekday: "long", day: "numeric", month: "long" });
  const settled = state.runs.filter((run) => run.kind !== "started");
  const failed = settled.filter((run) => run.kind === "failed").length;
  if (settled.length === 0) return { date, sentence: told(state, "runs.changes") ? "No runs yet." : "" };
  const last = settled.length === 1 ? "your last run" : `your last ${settled.length} runs`;
  if (failed === 0) {
    return { date, sentence: settled.length === 1 ? "Your last run finished." : `None of ${last} failed.` };
  }
  const sentence =
    settled.length === 1
      ? "Your last run failed."
      : failed === settled.length
        ? `All of ${last} failed.`
        : `${failed} of ${last} failed.`;
  return { date, sentence };
}

export type Status = "ok" | "bad" | "warn" | "run";

export function status(run: Item): Status {
  if (run.kind === "completed") return "ok";
  if (run.kind === "failed") return "bad";
  if (run.kind === "cancelled") return "warn";
  return "run";
}

// The held runs, newest first, as the strip shows them.
export function strip(state: State): Status[] {
  return state.runs.map(status);
}

export interface RunRow {
  id: string;
  status: Status;
  name: string;
  detail: string;
  reason: string;
  duration: string;
  // Who started a failed run, in the canvas's words, or null.
  starter: string | null;
}

// Who started a run, by its change's `origin`. Any other origin, or none
// (a run another run started), names no one.
const STARTERS = new Map([
  ["interactive", "by you"],
  ["programmatic", "by an agent or script"],
  ["schedule", "by a schedule"],
  ["webhook", "by a webhook"],
]);

export function starter(origin: unknown): string | null {
  return STARTERS.get(text(origin)) ?? null;
}

// The first `limit` runs as rows, newest first, and how many more there are.
export function recentRows(state: State, limit: number): { rows: RunRow[]; more: number } {
  const rows = state.runs.slice(0, limit).map((run) => {
    const reference = text(run.reference);
    const error = isItem(run.error) ? run.error : null;
    return {
      id: text(run.execution_id),
      status: status(run),
      name: entryName(reference) || reference,
      detail: referenceDetail(reference),
      reason:
        run.kind === "failed"
          ? shortReason(text(error?.cause))
          : run.kind === "started"
            ? "Running"
            : run.kind === "cancelled"
              ? "Cancelled"
              : "Finished",
      duration: duration(run.duration_ms),
      starter: run.kind === "failed" ? starter(run.origin) : null,
    };
  });
  return { rows, more: Math.max(0, state.runs.length - limit) };
}

export interface ScheduleRow {
  id: string;
  name: string;
  paused: boolean;
  next: string;
  last: string;
  // Its runs and errors, counted in words: "1 run, 0 errors".
  tally: string;
  // The outcome of its last run the canvas heard of, or null.
  lastOutcome: Status | null;
  // "Last run failed" when its last run the canvas heard of failed, or
  // null. No cause follows: an occurrence read back when the canvas opens
  // carries none, so a cause only a live event names would make one
  // failure read two ways.
  lastFailure: string | null;
}

export function scheduleRows(state: State, now: Date): ScheduleRow[] {
  return byNextFire(state).map((schedule) => {
    const id = text(schedule.schedule_id);
    const lastRun = state.scheduleRuns.find((run) => run.schedule_id === id);
    return {
      id,
      name: text(schedule.name) || text(schedule.reference),
      paused: schedule.status === "paused",
      next: schedule.status === "paused" ? "paused" : relative(schedule.next_run_at, now, "not planned", state.zone),
      last: relative(schedule.last_run_at, now, "never", state.zone),
      tally: `${counted(schedule.run_count, "run")}, ${counted(schedule.error_count, "error")}`,
      lastOutcome: lastRun ? (lastRun.kind === "failed" ? "bad" : "ok") : null,
      lastFailure: lastRun?.kind === "failed" ? "Last run failed" : null,
    };
  });
}

// A count and its noun, the noun plural but for one: "1 run", "0 errors".
function counted(value: unknown, noun: string): string {
  const count = text(value) || "0";
  return `${count} ${count === "1" ? noun : `${noun}s`}`;
}

export interface Day {
  label: string;
  day: number;
  today: boolean;
  // The schedules whose next run falls on this day, by name.
  next: string[];
}

// The next seven days from `now`'s, in the person's zone, each with the
// live schedules whose next run (the stream's `next_run_at`, as the server
// plans it) falls on it. The canvas reads no cron expression: what fires
// after the next run is the server's to say.
export function week(state: State, now: Date): Day[] {
  const start = calendarDay(now, state.zone);
  const days: Day[] = Array.from({ length: 7 }, (_, i) => {
    const day = start + i * DAY_MS;
    return {
      label: said(day, { weekday: "short" }),
      day: new Date(day).getUTCDate(),
      today: i === 0,
      next: [],
    };
  });
  for (const schedule of byNextFire(state)) {
    if (schedule.status === "paused" || typeof schedule.next_run_at !== "string") continue;
    const t = Date.parse(schedule.next_run_at);
    if (Number.isNaN(t)) continue;
    const index = Math.round((calendarDay(new Date(t), state.zone) - start) / DAY_MS);
    if (index >= 0 && index < 7) days[index].next.push(text(schedule.name) || text(schedule.reference));
  }
  return days;
}

// When `value` (a time) is from `now`, in words: "in 5 minutes", "3 hours
// ago", "yesterday", or past a few weeks its date in `zone`; `absent` for
// no time.
export function relative(value: unknown, now: Date, absent: string, zone: string | null): string {
  const t = typeof value === "string" ? Date.parse(value) : NaN;
  if (Number.isNaN(t)) return absent;
  const seconds = Math.round((t - now.getTime()) / 1000);
  const words = new Intl.RelativeTimeFormat(undefined, { numeric: "auto" });
  const size = Math.abs(seconds);
  if (size < 45) return seconds < 0 ? "just now" : "in a moment";
  if (size < 45 * 60) return words.format(Math.round(seconds / 60), "minute");
  if (size < 22 * 3600) return words.format(Math.round(seconds / 3600), "hour");
  if (size < 26 * 86400) return words.format(Math.round(seconds / 86400), "day");
  return said(calendarDay(new Date(t), zone), { day: "numeric", month: "short" });
}

// Where "Needs attention" goes in the desk's columns (`{x, width}` in the
// page's pixels, in their order) when it stands from `top` for `height`
// pixels: its own column, the first, while no window covers it there;
// otherwise the first column it would stand uncovered in; otherwise the
// one where the least of it is covered.
export function attentionColumn(
  columns: { x: number; width: number }[],
  rects: Rect[],
  top: number,
  height: number
): number {
  if (columns.length === 0) return 0;
  const hidden = columns.map(({ x, width }) =>
    rects.reduce((sum, r) => sum + overlap({ x, y: top, width, height }, r), 0)
  );
  const free = hidden.findIndex((area) => area === 0);
  if (free !== -1) return free;
  return hidden.indexOf(Math.min(...hidden));
}

function overlap(a: Rect, b: Rect): number {
  const w = Math.min(a.x + a.width, b.x + b.width) - Math.max(a.x, b.x);
  const h = Math.min(a.y + a.height, b.y + b.height) - Math.max(a.y, b.y);
  return w > 0 && h > 0 ? w * h : 0;
}

// A monogram's colour for a tincture with no emoji, the same for the same
// name.
export const MONOGRAM_HUES = [239, 199, 160, 32, 330, 270];

export function monogram(name: string): { letter: string; hue: number } {
  let hash = 0;
  for (const ch of name) hash = (hash * 31 + (ch.codePointAt(0) ?? 0)) >>> 0;
  return {
    letter: (Array.from(name)[0] ?? "?").toUpperCase(),
    hue: MONOGRAM_HUES[hash % MONOGRAM_HUES.length],
  };
}

// An entry's reference, kind:publisher.name[:version] (Prima.ComponentRef):
// the kind is one letter, r a reagent or t a tincture, and its only
// spelling; the publisher is split from the name at the last dot.
export interface EntryRef {
  kind: "r" | "t";
  publisher: string;
  name: string;
  version: string | null;
}

const REFERENCE =
  /^([rt]):([a-z0-9](?:[a-z0-9.-]*[a-z0-9])?)\.([a-z0-9](?:[a-z0-9-]*[a-z0-9])?)(?::([0-9A-Za-z.+-]+))?$/;

// "r:local.openai:2.0.0" read, or null for anything else: a kind spelt
// out, a letter that is no entry's kind (s: is kept for scrolls), an
// upper-case kind, or a reference with no kind.
export function parseRef(reference: string): EntryRef | null {
  const match = REFERENCE.exec(reference);
  if (!match) return null;
  return { kind: match[1] as EntryRef["kind"], publisher: match[2], name: match[3], version: match[4] ?? null };
}

// "r:local.openai:2.0.0" without its version, "r:local.openai"; null for a
// reference the canvas cannot read.
export function entryRef(reference: string): string | null {
  const ref = parseRef(reference);
  return ref ? `${ref.kind}:${ref.publisher}.${ref.name}` : null;
}

// "r:local.openai:2.0.0" as a person reads it: "openai"; "" for a
// reference the canvas cannot read.
export function entryName(reference: string): string {
  return parseRef(reference)?.name ?? "";
}

// The word for each kind, as a run's row says it.
export const KIND_WORDS = { r: "reagent", t: "tincture" } as const;

// "r:local.openai:2.0.0" as its row's detail: "reagent · 2.0.0"; "" for a
// reference the canvas cannot read.
function referenceDetail(reference: string): string {
  const ref = parseRef(reference);
  return ref ? [KIND_WORDS[ref.kind], ref.version].filter(Boolean).join(" · ") : "";
}

// What each of CYFR's words the canvas shows means, in its plain sentence
// (Prima.Glossary's, word for word).
export const SENTENCES = {
  tincture: "A tincture is a page that runs in its own sealed frame on your screen; it reaches only what its manifest declares, and CYFR asks you at each guarded call.",
  reagent: "A reagent is a small program CYFR runs for you in a sealed sandbox; it reaches only what its manifest declares, and CYFR asks you at each guarded call.",
} as const;


function byCount(a: Entry, b: Entry): number {
  return b.count - a.count || a.name.localeCompare(b.name);
}

const DAY_MS = 86_400_000;

// A schedule with no next fire sorts last.
export function byNextFire(state: State): Item[] {
  const at = (schedule: Item) => {
    const t = typeof schedule.next_run_at === "string" ? Date.parse(schedule.next_run_at) : NaN;
    return Number.isNaN(t) ? Number.MAX_SAFE_INTEGER : t;
  };
  return [...state.schedules.values()].map((held) => held.schedule).sort((a, b) => at(a) - at(b));
}


// Every value is drawn as text: a string as itself, a finite number as its
// digits, and anything else as nothing.
export function text(value: unknown): string {
  if (typeof value === "string") return value;
  if (typeof value === "number" && Number.isFinite(value)) return String(value);
  return "";
}


export function duration(ms: unknown): string {
  if (typeof ms !== "number" || !Number.isFinite(ms)) return "";
  return ms < 1000 ? `${Math.round(ms)} ms` : `${(ms / 1000).toFixed(1)} s`;
}


// One entry per run, the latest change first. A start published while the
// stream opened can arrive after the refresh already showed that run
// finished, so a finished run keeps its outcome.
function keepRun(runs: Item[], run: Item): Item[] {
  const id = run.execution_id;
  if (typeof id !== "string") return runs;
  const before = runs.find((r) => r.execution_id === id);
  if (before && before.kind !== "started" && run.kind === "started") return runs;
  return [run, ...runs.filter((r) => r.execution_id !== id)].slice(0, MAX_RUNS);
}

function keepSchedule(schedules: State["schedules"], schedule: Item): State["schedules"] {
  const id = schedule.schedule_id;
  if (typeof id !== "string") return schedules;
  const next = new Map(schedules);
  if (schedule.kind === "removed") next.delete(id);
  else next.set(id, { schedule });
  return next;
}

function keepScheduleRun(runs: Item[], run: Item): Item[] {
  const id = run.occurrence_id;
  const rest = typeof id === "string" ? runs.filter((r) => r.occurrence_id !== id) : runs;
  return [run, ...rest].slice(0, MAX_SCHEDULE_RUNS);
}

function isTincture(tincture: unknown): tincture is Item & { ref: string; name: string } {
  const { ref, name } = (tincture ?? {}) as Partial<InstalledTincture>;
  return typeof ref === "string" && typeof name === "string";
}

function isRect(rect: unknown): rect is Rect {
  if (typeof rect !== "object" || rect === null) return false;
  const r = rect as Record<string, unknown>;
  return ["x", "y", "width", "height"].every((k) => typeof r[k] === "number" && Number.isFinite(r[k]));
}

// Whether a rejected open got no answer, and so may open later.
function unanswered(error: unknown): boolean {
  return typeof error === "object" && error !== null && (error as Item).code === UNANSWERED;
}

// What a stream's follower tells: each change with its revision, a fresh
// picture beginning and being whole, its delivery state, and a refusal.
interface Follower {
  change(item: Item, revision: number | null): void;
  resync(): void;
  snapshot(): void;
  delivery(kind: Delivery["state"], at: string | null): void;
  refused(error: unknown): void;
}

// Keeps one declared stream open by the delivery contract. The SDK opens
// an opened stream again by itself, after a lost connection or while the
// canvas was hidden, announcing its fresh picture with `resync`; the page
// opens one again only when its first open got no answer, or when the
// endpoint ended it with no refusal (its handle `ended`, as at its open's
// deadline). A denied stream ends and is never opened again by the page, and
// an open the endpoint refused is final: `refused` hears the refusal.
// Every open begins a fresh picture. `first` resolves when the first open
// has its answer.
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
      // A change of the stream itself; a delivery event's data (`unavailable`'s
      // retry time, `denied`'s refusal) is no item of it.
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

  // An open that failed at `attempt`: one with no answer is tried again
  // after the pause; a refusal is final.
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
