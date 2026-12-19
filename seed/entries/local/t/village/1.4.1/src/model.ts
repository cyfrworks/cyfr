// Everything the village does apart from painting and drawing: the SDK
// calls, the stream it keeps open, how its events fold into the state
// Village.tsx draws, what stands in the village and where, and the acts on
// a card. Its TypeScript is types only, so the village's tests run this
// file as it is.

// window.cyfr on a canvas, as the SDK declares it (apps/cyfr/assets/js/sdk/client.js):
// the parts the village uses.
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
  // The links of a text, a card's, for the page to draw, each with its
  // place in it, in order and never overlapping.
  links(text: string): Link[];
  // Asks CYFR to open a link drawn from a card's text, read at the card's
  // `revision`: CYFR opens it only when that card's stored text at that
  // revision holds it.
  openLink(card: string, revision: number, url: string): Promise<Opened>;
  // One of CYFR's own pages by its key; `aqua` opens Aqua's panel.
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

// One act on one card the village sends: an answer (`answer.words`), a
// dismissal, or a change of the card's title and text (`change.words`). A
// change names its `base`, the card's revision the edit began on, and is
// refused `stale` once another change has landed after it.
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
  // empty village is one the stream told, never one not yet heard.
  told: boolean;
  // The stream's state besides live.
  delivery: Delivery | null;
  // The sentence the stream's open was refused with.
  refusal: string | null;
}

// The stream's state besides live (the delivery contract,
// `canvas.catalog`): its picture past its bound (`stale`, as of `at`),
// unreadable for now (`unavailable`, opened again at `at`), or no longer
// granted (`denied`).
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

// Opens the stream and hands `onChange` each new state. Calls `ready()`
// once, when the first open has its answer: opened, refused, or unanswered
// and to be tried again. Answers the function that stops it all.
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

  cards.first.then(() => {
    if (!stopped) sdk.ready();
  });

  return () => {
    stopped = true;
    if (off) off();
    cards.stop();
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

// What an empty village says once the cards are told. In a shared thread no
// Aqua writes a card unasked and nobody adds one by hand, so there it says
// to ask Aqua, which puts one on the board for its person.
export function emptyWords(thread: Thread | null): string {
  return thread?.kind === "shared"
    ? "No cards yet. Ask your Aqua to add one."
    : "Nothing here yet. Ask Aqua for something and its cards show here.";
}

// Whether the empty village offers "Ask Aqua": everywhere but in a shared
// thread, where each person asks their own.
export function asksAqua(thread: Thread | null): boolean {
  return thread?.kind !== "shared";
}

// Opens Aqua's panel, for the person's press on "Ask Aqua".
export function askAqua(sdk: Sdk): void {
  sdk.settings("aqua");
}

// What heads the canvas: the daily thread by its day as a person writes
// it, "Friday, December 18", the day its title names (`YYYY-MM-DD`, read
// as that calendar day) or else today's in the person's zone; any other
// thread by its title.
export function heading(thread: Thread | null, title: string, now: number, zone: string | null): string {
  if (thread?.kind !== "daily") return title || thread?.title || "";
  const named = /^(\d{4})-(\d{2})-(\d{2})$/.exec(title || thread.title);
  const day = named ? Date.UTC(Number(named[1]), Number(named[2]) - 1, Number(named[3])) : calendarDay(new Date(now), zone);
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
// held goes, and the village is no longer told.
export function delivered(state: State, kind: Delivery["state"], at: string | null): State {
  const next = { ...state, delivery: { state: kind, at } };
  if (kind !== "denied") return next;
  return { ...next, revisions: {}, picture: null, told: false, cards: new Map() };
}

export function refused(state: State, error: unknown): State {
  const message = error instanceof Error ? error.message : "";
  return { ...state, refusal: message || "The cards could not be read." };
}

// What the village says of the stream when it is not live, or null while
// it is.
export function deliveryNote(state: State): string | null {
  const held = state.delivery;
  if (!held) return null;
  const time = clock(held.at, state.zone);
  if (held.state === "denied") return "No longer granted to this canvas.";
  if (held.state === "unavailable") return time ? `Can't be read now · trying again at ${time}` : "Can't be read now";
  return time ? `As of ${time}` : "Not fresh";
}

// What stands in the village.

// A card as the village reads it, from its item and the jobs that name it.
export interface CardView {
  id: string;
  // The card's revision as it is drawn, which a change names as its base
  // and a link's open as the text it was read from.
  revision: number;
  title: string;
  text: string;
  // One of KINDS, or "" for a kind drawn plain; and its word, "Task" or
  // "Card" for a kind drawn plain.
  kind: string;
  kindWord: string;
  // The title of the card it stands inside, or "" when it stands in the
  // thread itself.
  within: string;
  stands: "open" | "done" | "dropped";
  waits: boolean;
  // What it asks: "one" or "many" of its choices, "words", or "".
  asks: string;
  // The identity of the question it asks as it reads now, which an answer
  // names; "" while it waits for nothing.
  question: string;
  // What its answer form is keyed by: the card and its question.
  form: string;
  choices: { label: string; picked: boolean }[];
  // The answer it holds, as said: the choices picked and the words; and
  // its words alone.
  answer: string;
  words: string;
  // How it stands, in the family's words: "Needs you" while it waits,
  // "Answered" once answered and still open, "Done", "Dropped", and
  // nothing on any other open card.
  mark: string;
  // The members at work on it now, each since when; those asked and not
  // yet started.
  workers: { name: string; since: string; for: string }[];
  asked: string[];
  // Who finished it: the member whose job on it ended done, "You" when you
  // answered it, and Aqua otherwise, who marks a card done.
  by: string;
  // When it finished, as a clock time, and whether that was today in the
  // person's zone.
  closedAt: string;
  closedToday: boolean;
}

// How a thing is drawn: a building site, a house, a lamp, a board, the
// sign of a group's yard, a hall, rubble, or a hut for a kind drawn plain.
export type Look = "site" | "house" | "lamp" | "board" | "sign" | "hall" | "rubble" | "hut";

// What a label's words say of the thing: open work, a question that waits
// for the person, built work, or a yard's sign.
export type Tone = "open" | "waits" | "built" | "sign";

// One thing standing in the village: a card, or a closed group's hall
// holding the closed cards inside it.
export interface Thing {
  card: CardView;
  look: Look;
  // The words on its label, and how they read.
  label: string;
  tone: Tone;
  // A lamp lit: a question answered.
  lit: boolean;
  // The open groups whose yard it stands in, outermost first: their ids.
  yards: string[];
  // A hall's closed cards, one window each, at any depth through closed
  // groups; and how many cards a group holds as drawn: an open group every
  // card in its yard, at any depth, a hall its windows.
  inside: CardView[];
  holds: number;
  // Its state in words: "being built", "waits for you", "built".
  state: string;
  // Everything its label stands for, for a person who cannot see it.
  said: string;
}

// A crew member seen in the thread's jobs or named at work by the thread,
// where they stand, and what they are on.
export interface Member {
  name: string;
  // Which of the member colours draws them.
  hue: number;
  state: "at_work" | "asked" | "free";
  // The thing they stand at: the one drawing the card they are on; null
  // when they stand by the fire.
  at: string | null;
  // What they are on: the card's title, or the job's own title.
  on: string;
  // Since when, as a clock time, and for how long.
  since: string;
  for: string;
  // Their state in words, for a person who cannot see it.
  said: string;
}

export interface Village {
  title: string;
  // Each figure counts every card the stream sent by its own state and its
  // own `closed_at`, at any depth.
  built: number;
  builtToday: number;
  open: number;
  waits: number;
  atWork: number;
  // "7 built · 2 open · Ada at work": each part only while it counts
  // something, "" when none does.
  sub: string;
  // What the stream counted and did not send, as said; "" with none.
  unsent: string;
  // The things in the order they stand along the road.
  things: Thing[];
  crew: Member[];
  // The thing Aqua stands beside, the one built last; null when nothing
  // is, and Aqua waits by the fire.
  aqua: string | null;
}

// The kinds of card drawn by a look of their own; any other is a hut.
export const KINDS = ["task", "question", "note", "group"];

// The member colours, as many as paint.ts's HUES.
export const HUES = 8;

// A member's colour, from their name alone, so it holds as others come
// and go.
export function hueOf(name: string): number {
  return Array.from(name).reduce((sum, point) => (sum * 31 + (point.codePointAt(0) ?? 0)) >>> 0, 7) % HUES;
}

// A member's label: their name, and by the fire, which stands for no card,
// what they are on when they are not free.
export function memberLabel(member: Member, camp: boolean): string {
  const name = bounded(member.name, NAME_COLUMNS);
  if (!camp || member.state === "free") return name;
  return `${name} · ${member.state === "at_work" ? "at work" : "asked"}`;
}

const MINUTE = 60_000;

// A job as the village reads it.
interface Job {
  card: string;
  member: string;
  title: string;
  status: string;
  asked: number | null;
  start: number | null;
  end: number | null;
}

// What stands in the village, by the picture it holds, at `now`.
export function village(state: State, now: number = Date.now()): Village {
  const zone = state.zone;
  const items = [...state.cards.values()];
  const own: Item = (state.thread && state.cards.get(state.thread.id)) || {};
  const cards = items.filter((item) => item.kind === "card").sort(byOrder);
  const byId = new Map(cards.map((card) => [text(card.id), card]));
  const jobs = items.filter((item) => item.kind === "job").map(readJob);
  const today = calendarDay(new Date(now), zone);
  const stands = (card: Item): CardView["stands"] => (card.stands === "done" ? "done" : card.stands === "dropped" ? "dropped" : "open");
  const holder = (card: Item) => (typeof card.inside === "string" ? byId.get(card.inside) : undefined);
  const inside = new Map<string, Item[]>();
  for (const card of cards) {
    const parent = holder(card);
    if (parent) inside.set(text(parent.id), [...(inside.get(text(parent.id)) ?? []), card]);
  }

  const view = (card: Item): CardView => {
    const id = text(card.id);
    const waits = card.waits === true;
    const answer = isItem(card.answer) ? card.answer : null;
    const picked = answer && Array.isArray(answer.picked) ? answer.picked.map(text).filter(Boolean) : [];
    const labels = Array.isArray(card.choices) ? card.choices.map(text) : [];
    const question = waits ? text(card.question) : "";
    const kind = KINDS.includes(text(card.card_kind)) ? text(card.card_kind) : "";
    const kindWord = kind ? kind[0].toUpperCase() + kind.slice(1) : "Card";
    const mine = jobs.filter((job) => job.card === id);
    const finisher = mine
      .filter((job) => job.status === "done" && job.end !== null)
      .sort((a, b) => (b.end ?? 0) - (a.end ?? 0))[0];
    const closedAt = time(card.closed_at);
    const standing = stands(card);
    const words = answer ? text(answer.words).trim() : "";
    return {
      id,
      revision: whole(card.revision),
      title: text(card.title),
      text: text(card.text),
      kind,
      kindWord,
      within: text(holder(card)?.title),
      stands: standing,
      waits,
      asks: ["one", "many", "words"].includes(text(card.asks)) ? text(card.asks) : "",
      question,
      form: `${id}:${question}`,
      choices: labels.map((label) => ({ label, picked: picked.includes(label) })),
      answer: [...picked, ...(words ? [words] : [])].join(", "),
      words,
      mark: standing === "done" ? "Done" : standing === "dropped" ? "Dropped" : waits ? "Needs you" : picked.length > 0 || words ? "Answered" : "",
      workers: unique(mine.filter((job) => job.status === "at work").map((job) => job.member)).map((name) => {
        const from = Math.min(...mine.filter((job) => job.member === name && job.status === "at work").map((job) => job.start ?? job.asked ?? now));
        return { name, since: clock(new Date(from).toISOString(), zone, now), for: span(now - from) };
      }),
      asked: unique(mine.filter((job) => job.status === "asked").map((job) => job.member)),
      by: finisher ? finisher.member : answer ? "You" : "Aqua",
      closedAt: standing !== "open" && closedAt !== null ? clock(new Date(closedAt).toISOString(), zone, now) : "",
      closedToday: standing !== "open" && closedAt !== null && calendarDay(new Date(closedAt), zone) === today,
    };
  };

  // The things along the road: each card by its `order`, an open group as
  // its yard's sign with the cards inside it after it, in its yard; a
  // closed group as a hall holding its closed cards, at any depth through
  // closed groups, an open card among them standing after the hall.
  const things: Thing[] = [];
  const seen = new Set<string>();
  const drawnBy = new Map<string, string>();
  const titles = new Map<string, string>();
  // How many cards a group holds, at any depth.
  const holds = (of: string, met = new Set<string>()): number =>
    (inside.get(of) ?? []).reduce((sum, inner) => {
      const innerId = text(inner.id);
      if (met.has(innerId)) return sum;
      met.add(innerId);
      return sum + 1 + holds(innerId, met);
    }, 0);
  const place = (card: CardView, look: Look, yards: string[], held: CardView[] = []) => {
    const thing = describe(card, look, yards, held, look === "hall" ? held.length : look === "sign" ? holds(card.id) : 0);
    things.push(thing);
    drawnBy.set(card.id, card.id);
    for (const inner of held) drawnBy.set(inner.id, card.id);
  };
  const walk = (list: Item[], yards: string[]) => {
    for (const item of list) {
      const id = text(item.id);
      if (seen.has(id)) continue;
      seen.add(id);
      const card = view(item);
      if (card.kind === "group" && card.stands === "open") {
        const yard = [...yards, id];
        titles.set(id, card.title);
        place(card, "sign", yard);
        walk(inside.get(id) ?? [], yard);
      } else if (card.kind === "group") {
        const held: CardView[] = [];
        const after: Item[] = [];
        const gather = (of: string) => {
          for (const inner of inside.get(of) ?? []) {
            const innerId = text(inner.id);
            if (seen.has(innerId)) continue;
            if (stands(inner) === "open") {
              after.push(inner);
              continue;
            }
            seen.add(innerId);
            held.push(view(inner));
            if (inner.card_kind === "group") gather(innerId);
          }
        };
        gather(id);
        place(card, "hall", yards, held);
        walk(after, yards);
      } else {
        place(card, lookOf(card), yards);
      }
    }
  };
  walk(cards.filter((card) => !holder(card)), []);
  // A card whose `inside` loops back to itself stands in the thread.
  walk(cards.filter((card) => !seen.has(text(card.id))), []);

  // The crew: each member seen in the jobs or named at work by the thread,
  // at work first, then asked, then free, each group by their latest job.
  const latest = (job: Job) => Math.max(job.asked ?? 0, job.start ?? 0, job.end ?? 0);
  const named = Array.isArray(own.at_work) ? own.at_work.map(text).filter(Boolean) : [];
  const names = unique([...jobs.map((job) => job.member).filter(Boolean), ...named]);
  const onWhat = (job: Job) => {
    const card = byId.get(job.card);
    return (card && text(card.title)) || job.title;
  };
  const rank = { at_work: 0, asked: 1, free: 2 };
  const last = new Map<string, number>();
  const crew = names
    .map((name): Member => {
      const mine = jobs.filter((job) => job.member === name).sort((a, b) => latest(b) - latest(a));
      last.set(name, mine.length > 0 ? latest(mine[0]) : now);
      const working = mine.filter((job) => job.status === "at work");
      const asked = mine.find((job) => job.status === "asked");
      const hue = hueOf(name);
      if (working.length > 0 || named.includes(name)) {
        const job = working.find((one) => drawnBy.has(one.card)) ?? working[0];
        const from = job ? job.start ?? job.asked ?? now : null;
        const since = from === null ? "" : clock(new Date(from).toISOString(), zone, now);
        const on = job ? onWhat(job) : "";
        const at = job ? drawnBy.get(job.card) ?? null : null;
        const said = `${name}, at work${on ? ` on ${on}` : ""}${since ? ` since ${since}` : ""}.`;
        return { name, hue, state: "at_work", at, on, since, for: from === null ? "" : span(now - from), said };
      }
      if (asked) {
        const at = drawnBy.get(asked.card) ?? null;
        const on = onWhat(asked);
        return { name, hue, state: "asked", at, on, since: "", for: "", said: `${name}, asked${on ? ` for ${on}` : ""}, not started.` };
      }
      const ended = Math.max(-1, ...mine.map((job) => job.end ?? -1));
      const since = ended >= 0 ? clock(new Date(ended).toISOString(), zone, now) : "";
      return { name, hue, state: "free", at: null, on: "", since, for: "", said: `${name}, free${since ? ` since ${since}` : ""}.` };
    })
    .sort((a, b) => rank[a.state] - rank[b.state] || (last.get(b.name) ?? 0) - (last.get(a.name) ?? 0));

  // Each figure counts every card sent by its own state and closed_at.
  const views = cards.map(view);
  const built = views.filter((card) => card.stands === "done").length;
  const builtToday = views.filter((card) => card.stands === "done" && card.closedToday).length;
  const openMore = number(own.open_more);
  const open = views.filter((card) => card.stands === "open").length + openMore;
  const waits = views.filter((card) => card.stands === "open" && card.waits).length;
  const atWork = crew.filter((member) => member.state === "at_work").length;

  // Aqua stands beside what was built last.
  const newest = cards
    .filter((card) => card.stands === "done" && time(card.closed_at) !== null)
    .sort((a, b) => (time(b.closed_at) ?? 0) - (time(a.closed_at) ?? 0))[0];

  const closedMore = number(own.closed_more);
  const daily = state.thread?.kind === "daily";
  const unsent = [
    closedMore > 0 ? (daily ? `${closedMore} more finished today` : counted(closedMore, "older finished card")) : "",
    openMore > 0 ? `${openMore} more open` : "",
  ].filter(Boolean);

  return {
    title: heading(state.thread, text(own.title), now, zone),
    built,
    builtToday,
    open,
    waits,
    atWork,
    sub: [
      built > 0 ? `${built} built` : "",
      open > 0 ? `${open} open` : "",
      atWork > 0 ? `${crew.filter((member) => member.state === "at_work").map((member) => bounded(member.name, NAME_COLUMNS)).join(", ")} at work` : "",
    ].filter(Boolean).join(" · "),
    unsent: unsent.length === 0 ? "" : `${unsent.join(" and ")} ${closedMore + openMore === 1 ? "is" : "are"} not drawn`,
    things: things.map((thing) => ({ ...thing, said: saidOf(thing, titles) })),
    crew,
    aqua: newest ? drawnBy.get(text(newest.id)) ?? null : null,
  };
}

// How a card that is no group is drawn.
function lookOf(card: CardView): Look {
  if (card.stands === "dropped") return "rubble";
  if (card.kind === "task") return card.stands === "done" ? "house" : "site";
  if (card.kind === "question") return "lamp";
  if (card.kind === "note") return "board";
  return "hut";
}

// A thing's label, its card's title cut to the label's columns (its kind's
// word for a card with none), its tone and its state in words.
function describe(card: CardView, look: Look, yards: string[], inside: CardView[], holds: number): Thing {
  const label = bounded(card.title || card.kindWord, look === "sign" ? SIGN_COLUMNS : TITLE_COLUMNS);
  const base = { card, look, label, yards, inside, holds, lit: false, said: "" };
  if (look === "sign") return { ...base, tone: "sign", state: "open" };
  if (look === "hall") return { ...base, tone: "built", state: card.stands === "dropped" ? "dropped" : "built" };
  if (look === "rubble") return { ...base, tone: "built", state: "dropped" };
  if (card.stands === "done") {
    const state = look === "lamp" ? "answered" : look === "house" ? "built" : "done";
    return { ...base, tone: "built", lit: look === "lamp", state };
  }
  if (look === "site") {
    const state = card.workers.length > 0 ? "being built" : card.asked.length > 0 ? "asked" : "not started";
    return { ...base, tone: "open", state };
  }
  if (look === "lamp") {
    if (card.waits) return { ...base, tone: "waits", state: "waits for you" };
    if (card.answer) return { ...base, tone: "open", lit: true, state: "answered" };
  }
  return { ...base, tone: "open", state: "open" };
}

// Everything a thing's label stands for, in words.
function saidOf(thing: Thing, titles: Map<string, string>): string {
  const card = thing.card;
  const yard = thing.yards.filter((id) => id !== card.id).pop();
  const where = yard ? ` In ${titles.get(yard) || "a group"}.` : "";
  const head = `${card.kindWord}: ${card.title || "untitled"}.`;
  let state: string;
  if (thing.look === "sign") state = `Open, fenced with the ${counted(thing.holds, "card")} inside it.`;
  else if (thing.look === "hall") state = `${capital(thing.state)} ${card.closedAt}, ${thing.holds} inside${thing.inside.length > 0 ? `: ${thing.inside.map((inner) => `${inner.title}, ${inner.stands === "done" ? "built" : "dropped"}`).join("; ")}` : ""}.`;
  else if (card.stands !== "open") state = `${capital(thing.state)} ${card.closedAt}${card.answer ? `: ${card.answer}` : ""}.`;
  else if (thing.state === "being built") state = `Being built: ${card.workers.map((w) => `${w.name} since ${w.since}`).join(", ")}.`;
  else if (thing.state === "asked") state = `Asked of ${card.asked.join(", ")}, not started.`;
  else if (thing.state === "answered") state = `Answered: ${card.answer}.`;
  else state = `${capital(thing.state)}.`;
  return `${head} ${state}${where}`;
}

// Where everything stands, in the village's own pixels: a picture pixel is
// `scale` page pixels.

// The sky above the first street, and each street below it, in picture
// pixels; the side margin and the space between two things.
export const SKY = 64;
// How much of the height the streets leave goes to the sky; the rest is
// ground under the last street.
export const SKY_SHARE = 0.6;
export const STREET = 56;
export const MARGIN = 4;
export const GAP = 4;
// What a yard's fence takes at each of its ends.
export const PAD = 4;

// A label's font as index.css sets it (12px monospace, 0.02em apart, 6px
// each side), in page pixels: what one column takes, the sides, its height,
// and what a member's colour square before the name takes. A wide character
// (CJK) takes two columns.
export const LABEL = { column: 7.6, sides: 14, height: 20, square: 12 };
// The most columns a thing's label shows, on a wide page and on a narrow
// one (`scaleFor` 2), a sign's and a member's.
export const TITLE_COLUMNS = 20;
export const NARROW_COLUMNS = 16;
export const SIGN_COLUMNS = 22;
export const NAME_COLUMNS = 14;
// The most windows a hall draws.
export const HALL_WINDOWS = 10;

// Each look's drawing, from a street's ground line (its top): how wide it
// is, where its top and its base stand, and where its label's top stands.
export const LOOKS: Record<Look, { width: number; top: number; base: number; label: number }> = {
  site: { width: 44, top: -4, base: 26, label: 29 },
  house: { width: 28, top: 0, base: 26, label: 29 },
  lamp: { width: 10, top: 17, base: 32, label: 35 },
  board: { width: 16, top: 20, base: 32, label: 35 },
  sign: { width: 8, top: 38, base: 52, label: 44 },
  hall: { width: 36, top: -13, base: 24, label: 29 },
  rubble: { width: 16, top: 22, base: 30, label: 35 },
  hut: { width: 20, top: 14, base: 28, label: 31 },
};
// A member standing at a thing, and by the fire: their feet; a member is
// 8 wide and 12 tall. Aqua on the road: the top, 14 wide and 8 tall, and
// the label under. The fire's base, and the gate's.
export const CREW = { width: 10, feet: 33, camp: 39 };
export const CAPYBARA = { width: 16, top: 30, label: 40 };
export const FIRE = { width: 16, base: 40 };
export const GATE = { width: 28, base: 32 };

// A hall's wall for `n` windows, and the hall with its roof's eaves.
export function hallWall(n: number): number {
  return Math.max(30, 8 * Math.min(n, HALL_WINDOWS) + 14);
}

// How wide a label is in page pixels, a colour square before it or not.
export function labelWidth(words: string, square = false): number {
  return Math.ceil(columns(words) * LABEL.column + LABEL.sides + (square ? LABEL.square : 0));
}

// The scale a page `width` wide draws the village at.
export function scaleFor(width: number): number {
  return width >= 1000 ? 4 : width >= 640 ? 3 : 2;
}

// A spot on a street: its row, where it starts and how wide it is.
export interface Spot {
  row: number;
  x: number;
  width: number;
}

export interface PlacedThing {
  thing: Thing;
  // Its label as this page shows it: the thing's own, cut further on a
  // narrow page.
  label: string;
  // The whole slot, the thing's own part, the members standing at it and
  // Aqua beside it.
  slot: Spot;
  at: Spot;
  crew: { member: Member; at: Spot }[];
  aqua: Spot | null;
}

// A fire, and the members and Aqua beside it.
export interface Camp {
  slot: Spot;
  fire: Spot;
  crew: { member: Member; at: Spot }[];
  aqua: Spot | null;
}

// A piece of a yard's fence on one street: where it runs, how deep the
// yard is among yards, and whether the yard starts or ends there.
export interface Fence {
  yard: string;
  row: number;
  from: number;
  to: number;
  depth: number;
  start: boolean;
  end: boolean;
}

export interface Scene {
  // In picture pixels.
  width: number;
  height: number;
  sky: number;
  rows: number;
  // The ground under the last street, down to the page's end, and its
  // last part, the foot the strip lies over, where nothing is drawn.
  ground: number;
  foot: number;
  // The sky's corner the heading stands over, kept clear of stars.
  clear: { width: number; height: number };
  scale: number;
  gate: Spot;
  things: PlacedThing[];
  camps: Camp[];
  fences: Fence[];
}

// What of the page the scene answers to besides its width, in page pixels:
// the window's height, which the scene fills; the foot under the last
// street that holds the strip and what floats over the screen's end; and
// how wide the heading over the sky is.
export interface Room {
  height: number;
  foot: number;
  heading: number;
}

// Where everything stands on a page `pageWidth` page pixels wide, with
// `skyAbove` page pixels at the top that the sky must hold (the heading
// over it): street by street along the road, each thing with the members
// at it, wrapping onto the next street when the next does not fit, so
// nothing passes the page. The scene is as tall as `room` says the window
// is: what the streets leave is shared between the sky above them and the
// ground below, so no part of the page stands bare.
export function layout(view: Village, pageWidth: number, skyAbove = 0, room: Room = { height: 0, foot: 0, heading: 0 }): Scene {
  const scale = scaleFor(pageWidth);
  const width = Math.max(120, Math.floor(pageWidth / scale));
  const end = width - MARGIN;
  const reach = end - MARGIN;
  const least = Math.max(SKY, Math.ceil(skyAbove / scale) + 18);
  const label = (words: string, square = false) => Math.ceil(labelWidth(words, square) / scale);
  const memberWidth = (member: Member, camp = false) => Math.max(CREW.width, label(memberLabel(member, camp), true)) + 2;
  const aquaWidth = Math.max(CAPYBARA.width, label("Aqua", true)) + GAP;

  let row = 0;
  let x = MARGIN;
  const fences: Fence[] = [];
  // The yards open where the road has reached, outermost first: where each
  // one's fence began on this street, and whether the yard began there.
  const yards: { yard: string; from: number; start: boolean }[] = [];
  const close = () => {
    const held = yards.pop();
    if (held) fences.push({ yard: held.yard, row, from: held.from, to: x + 1, depth: yards.length, start: held.start, end: true });
    x += PAD;
  };
  // Onto the next street: each yard still open runs off this street's edge
  // and on from the next one's.
  const wrap = () => {
    yards.forEach((held, depth) => fences.push({ yard: held.yard, row, from: held.from, to: width, depth, start: held.start, end: false }));
    row += 1;
    x = MARGIN;
    for (const held of yards) {
      held.from = 0;
      held.start = false;
    }
  };

  const gate: Spot = { row: 0, x, width: GATE.width };
  x += GATE.width + GAP;

  // The members who stand at each thing, as many as its street holds; the
  // rest stand by the fire, and Aqua too when not beside a thing.
  const atThing = new Map<string, Member[]>();
  const byFire: Member[] = [];
  for (const member of view.crew) {
    if (member.state !== "free" && member.at !== null) atThing.set(member.at, [...(atThing.get(member.at) ?? []), member]);
    else byFire.push(member);
  }
  let aquaPlaced = false;

  const things: PlacedThing[] = [];
  for (const thing of view.things) {
    let common = 0;
    while (common < yards.length && common < thing.yards.length && yards[common].yard === thing.yards[common]) common += 1;
    while (yards.length > common) close();
    // On a street of its own, the thing, its yards' ends and what stands at
    // it fit: the thing first, then each member, then Aqua.
    const budget = reach - PAD * thing.yards.length;
    const drawn = thing.look === "hall" ? hallWall(thing.inside.length) + 6 : LOOKS[thing.look].width;
    const words = scale === 2 && thing.look !== "sign" ? bounded(thing.label, NARROW_COLUMNS) : thing.label;
    const own = Math.min(budget, Math.max(drawn, label(words)) + GAP);
    const standing: Member[] = [];
    let crewWidth = 0;
    for (const member of atThing.get(thing.card.id) ?? []) {
      const need = memberWidth(member);
      if (own + crewWidth + need > budget) byFire.push(member);
      else {
        standing.push(member);
        crewWidth += need;
      }
    }
    const aqua = view.aqua === thing.card.id && own + crewWidth + aquaWidth <= budget;
    aquaPlaced ||= aqua;
    const total = crewWidth + own + (aqua ? aquaWidth : 0);
    const opening = thing.yards.length - common;
    if (x > MARGIN && x + PAD * opening + total > end) wrap();
    for (const yard of thing.yards.slice(common)) {
      yards.push({ yard, from: x + 1, start: true });
      x += PAD;
    }
    let along = x;
    const crew = standing.map((member) => {
      const at: Spot = { row, x: along, width: memberWidth(member) };
      along += at.width;
      return { member, at };
    });
    const at: Spot = { row, x: along, width: own };
    things.push({ thing, label: words, slot: { row, x, width: total }, at, crew, aqua: aqua ? { row, x: along + own, width: aquaWidth } : null });
    x += total;
  }
  while (yards.length > 0) close();

  // The fire, and the members and Aqua beside it: a fire on each street
  // they run onto.
  const waiting: { member: Member | null; width: number }[] = byFire.map((member) => ({ member, width: memberWidth(member, true) }));
  if (!aquaPlaced) waiting.push({ member: null, width: aquaWidth });
  const camps: Camp[] = [];
  const light = (first: number): Camp => {
    if (x > MARGIN && x + FIRE.width + GAP + first > end) wrap();
    const camp: Camp = { slot: { row, x, width: FIRE.width + GAP }, fire: { row, x, width: FIRE.width }, crew: [], aqua: null };
    camps.push(camp);
    x += FIRE.width + GAP;
    return camp;
  };
  let camp = light(waiting[0]?.width ?? 0);
  for (const one of waiting) {
    if (x + one.width > end) camp = light(one.width);
    const spot: Spot = { row, x, width: one.width };
    if (one.member) camp.crew.push({ member: one.member, at: spot });
    else camp.aqua = spot;
    camp.slot = { ...camp.slot, width: x + one.width - camp.slot.x };
    x += one.width;
  }

  const rows = row + 1;
  const foot = Math.ceil(room.foot / scale);
  const spare = Math.max(0, Math.floor(room.height / scale) - (least + STREET * rows + foot));
  const sky = least + Math.round(spare * SKY_SHARE);
  const ground = foot + spare - (sky - least);
  const clear = { width: Math.ceil(room.heading / scale), height: Math.ceil(skyAbove / scale) + 2 };
  return { width, height: sky + STREET * rows + ground, sky, rows, ground, foot, clear, scale, gate, things, camps, fences };
}

// Where a street's ground begins.
export function streetTop(scene: Scene, row: number): number {
  return scene.sky + STREET * row;
}

// `words` cut to `most` columns, an ellipsis ending what was cut.
export function bounded(words: string, most: number): string {
  if (columns(words) <= most) return words;
  let kept = "";
  for (const point of Array.from(words)) {
    if (columns(kept + point) > most - 1) break;
    kept += point;
  }
  return `${kept}…`;
}

// How many columns `words` take in a monospace font: two for a wide
// character.
export function columns(words: string): number {
  let n = 0;
  for (const point of Array.from(words)) {
    const code = point.codePointAt(0) ?? 0;
    n += (code >= 0x1100 && code <= 0x115f) || (code >= 0x2e80 && code <= 0xa4cf) || (code >= 0xac00 && code <= 0xd7a3) || (code >= 0xf900 && code <= 0xfaff) || (code >= 0xfe30 && code <= 0xfe4f) || (code >= 0xff00 && code <= 0xff60) || (code >= 0xffe0 && code <= 0xffe6) || code >= 0x1f300 ? 2 : 1;
  }
  return n;
}

function readJob(item: Item): Job {
  return {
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

function capital(words: string): string {
  return words ? words[0].toUpperCase() + words.slice(1) : words;
}

// How long, as a person says it: "under a minute", "31 min", "5 h", "3 d".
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

function number(value: unknown): number {
  return typeof value === "number" && Number.isFinite(value) && value > 0 ? value : 0;
}

// A revision: a whole number, 0 for none.
function whole(value: unknown): number {
  return Number.isInteger(value) && (value as number) > 0 ? (value as number) : 0;
}

// A time of the stream as milliseconds, or null.
function time(value: unknown): number | null {
  if (typeof value !== "string") return null;
  const at = Date.parse(value);
  return Number.isNaN(at) ? null : at;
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

// What a press says where the person pressed, by the send's answer:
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

// Answers a card with what its form holds, for the person's Answer. An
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

// Answers a card that asks one with the choice at `index`, for the person's
// press on it: one press, one act, with whatever words the box holds.
export function chooseCard(sdk: Sdk, card: CardView, draft: Draft, index: number): Promise<string | null> {
  return answerCard(sdk, card, { ...draft, picked: [index] });
}

// Dismisses an open card, for the person's press on Dismiss; a finished
// card is never dismissed from here.
export function dismissCard(sdk: Sdk, card: CardView): Promise<string | null> {
  if (card.stands !== "open") return Promise.resolve(null);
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
