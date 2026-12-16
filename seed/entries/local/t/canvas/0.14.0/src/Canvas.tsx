import { useEffect, useLayoutEffect, useRef, useState, type ReactNode } from "react";
import {
  CARDS,
  EMPTY,
  GONE,
  answerCard,
  boundWords,
  draftOf,
  emptyWords,
  keepDraft,
  atWork,
  attentionColumn,
  board,
  dismissCard,
  beginEdit,
  editNote,
  endEdit,
  keepWords,
  leftEdits,
  standing,
  linkWords,
  openLink,
  pick,
  prose,
  saveEdit,
  saveable,
  scope,
  showFile,
  showThread,
  causes,
  deliveryNote,
  finishedCount,
  firstSteps,
  hidden,
  isShown,
  monogram,
  openTincture,
  recentRows,
  sayer,
  scheduleRows,
  showRun,
  showSteps,
  showWidget,
  hideStep,
  start,
  strip,
  takeStep,
  today,
  told,
  week,
  type CardView,
  type Cause,
  type Draft,
  type Editing,
  type Edits,
  type InstalledTincture,
  type JobView,
  type Missed,
  type RunRow,
  type ScheduleRow,
  type State,
  type Status,
  type Summary,
  SENTENCES,
} from "./model";

// How many runs the rows show before "N more".
const ROWS = 8;
// The narrowest page the desk's two columns fit, below which it stacks
// them as the hand does.
const TWO_COLUMNS_PX = 860;

// Each section's heading, by its widget, and the thread's sections, which
// are always shown.
const TITLES: Record<string, string> = {
  attention: "Needs attention",
  runs: "Recent runs",
  tinctures: "Tinctures",
  schedules: "Schedules",
  cards: "Cards",
  jobs: "Jobs",
  threads: "Threads",
};

export default function Canvas() {
  const [state, setState] = useState(EMPTY);
  const [now, setNow] = useState(() => new Date());
  const [width, setWidth] = useState(() => window.innerWidth);

  useEffect(() => start(cyfr, setState), []);

  // Relative times move on, and the page follows its own width.
  useEffect(() => {
    const tick = setInterval(() => setNow(new Date()), 30_000);
    const resize = () => setWidth(window.innerWidth);
    window.addEventListener("resize", resize);
    return () => {
      clearInterval(tick);
      window.removeEventListener("resize", resize);
    };
  }, []);

  // A shared thread's canvas is its chat's: its frame reads the thread's
  // cards alone, so it draws the thread under its heading, and none of the
  // person's own runs, tinctures, schedules or first steps.
  if (state.thread?.kind === "shared") {
    return (
      <main className="stacked">
        <Heading state={state} now={now} />
        <Thread state={state} />
      </main>
    );
  }

  const stacked = state.posture === "hand" || width < TWO_COLUMNS_PX;
  const attention = <Attention state={state} />;

  return (
    <main className={stacked ? "stacked" : "desk"}>
      <Heading state={state} now={now} />
      <Hidden state={state} />
      <FirstSteps state={state} />
      <Thread state={state} />
      {stacked ? (
        <div className="column">
          {attention}
          <Runs state={state} />
          <Tinctures state={state} />
          <Schedules state={state} now={now} />
        </div>
      ) : (
        <Desk state={state} attention={attention} now={now} />
      )}
    </main>
  );
}

// The desk's two columns, of equal width, so "Needs attention" stands as
// tall in either. Each column keeps a slot at its top as tall as the card,
// and the card stands over the slot of one of them: the first while no
// window covers it there, otherwise the first column it stands uncovered
// in. Its move changes no other section's place, since both slots are
// always kept.
function Desk({ state, attention, now }: { state: State; attention: ReactNode; now: Date }) {
  const area = useRef<HTMLDivElement>(null);
  const columns = [useRef<HTMLDivElement>(null), useRef<HTMLDivElement>(null)];
  const block = useRef<HTMLDivElement>(null);
  const [slot, setSlot] = useState(0);
  const [height, setHeight] = useState(0);
  const [places, setPlaces] = useState<{ x: number; width: number }[]>([]);

  // Measured after every render: the card's height, the columns' places in
  // the desk, and the column the card stands in for what covers the page.
  useLayoutEffect(() => {
    const base = area.current?.getBoundingClientRect();
    const own = block.current?.getBoundingClientRect();
    const boxes = columns.map((ref) => ref.current?.getBoundingClientRect());
    if (!base || !own || !boxes[0] || !boxes[1]) return;
    if (own.height !== height) setHeight(own.height);
    const measured = boxes.map((box) => ({ x: box!.x - base.x, width: box!.width }));
    if (JSON.stringify(measured) !== JSON.stringify(places)) setPlaces(measured);
    const next = attentionColumn(
      boxes.map((box) => ({ x: box!.x, width: box!.width })),
      state.covered,
      boxes[0].y,
      own.height
    );
    if (next !== slot) setSlot(next);
  });

  const place = places[slot];
  const reserved = height > 0 && <div className="attention-slot" style={{ height }} aria-hidden="true" />;

  return (
    <div className="columns" ref={area}>
      <div className="column" ref={columns[0]}>
        {reserved}
        <Runs state={state} />
      </div>
      <div className="column" ref={columns[1]}>
        {reserved}
        <Tinctures state={state} />
        <Schedules state={state} now={now} />
      </div>
      <div
        className="attention"
        ref={block}
        style={place ? { left: place.x, width: place.width } : { left: 0, width: "50%" }}
      >
        {attention}
      </div>
    </div>
  );
}

// The daily thread's canvas says the day; a workspace or a shared thread's
// says its title and how it stands.
function Heading({ state, now }: { state: State; now: Date }) {
  if (state.thread?.kind === "workspace" || state.thread?.kind === "shared") {
    const view = board(state);
    const said = [view.status, view.count, atWork(view.atWork)];
    return (
      <header className="today">
        <h1>{view.title}</h1>
        <p>{said.filter(Boolean).join(" · ")}</p>
      </header>
    );
  }
  const day = today(state, now);
  return (
    <header className="today">
      <h1>{day.date}</h1>
      <p>{day.sentence}</p>
    </header>
  );
}

// The thread's cards; the jobs that name none; and on the daily thread
// each workspace thread, a press showing it.
function Thread({ state }: { state: State }) {
  const view = board(state);
  const refusal = state.refusals[CARDS];
  const known = told(state, CARDS);
  // The open Edits, by card, held here above the cards (`Edits`).
  const [edits, setEdits] = useState<Edits>(() => new Map());
  // The open cards drawn, each open card's open ones inside it among them.
  const drawn = (cards: CardView[]): string[] => cards.filter((card) => !card.closed).flatMap((card) => [card.id, ...drawn(card.inside)]);
  const gone = leftEdits(edits, drawn(view.open));
  return (
    <>
      <Section
        widget="cards"
        fixed
        state={state}
        count={known ? `${view.openCount} open` : undefined}
        refusal={refusal}
        streams={[CARDS]}
      >
        {gone.map((open) => (
          <LeftEdit key={open.edit.card} open={open} close={() => setEdits((held) => endEdit(held, open.edit))} />
        ))}
        {view.open.length === 0 && view.closed.length === 0 ? (
          known && <p className="empty">{emptyWords(state.thread)}</p>
        ) : (
          <div className="items">
            {view.open.map((card) => (
              <CardItem key={card.id} card={card} edits={edits} setEdits={setEdits} />
            ))}
          </div>
        )}
        {view.openMore > 0 && <p className="more">{view.openMore} more open</p>}
        <Finished cards={view.closed} count={view.finished} more={view.closedMore} edits={edits} setEdits={setEdits} />
      </Section>
      {(view.jobs.length > 0 || view.jobsMore > 0) && (
        <Section widget="jobs" fixed state={state} count={String(view.jobs.length + view.jobsMore)} refusal={refusal} streams={[CARDS]}>
          <ul className="jobs">
            {view.jobs.map((job) => (
              <li key={job.id}>
                <b>{job.member}</b> {job.title} <span className="muted">{job.status}</span> <JobTimes job={job} />
              </li>
            ))}
          </ul>
          {view.jobsMore > 0 && <p className="more">{view.jobsMore} more</p>}
        </Section>
      )}
      {state.thread?.kind === "daily" && (
        <Section
          widget="threads"
          fixed
          state={state}
          count={known ? String(view.threads.length + view.threadsMore) : undefined}
          refusal={refusal}
          streams={[CARDS]}
        >
          {view.threads.length === 0 ? (
            known && <p className="empty">No workspace threads. Ask Aqua to start one for a piece of work.</p>
          ) : (
            view.threads.map((thread) => <ThreadRow key={thread.id} thread={thread} />)
          )}
          {view.threadsMore > 0 && <p className="more">{view.threadsMore} more</p>}
        </Section>
      )}
    </>
  );
}

// When a job was handed over and, once it ended, when it ended.
function JobTimes({ job }: { job: JobView }) {
  return (
    <span className="muted tabular">
      {job.asked}
      {job.ended && ` – ${job.ended}`}
    </span>
  );
}

// A card: its title, how it stands, its text, who is on it, its answer
// form or its answer, its files, Edit and Dismiss while it is open, and
// the cards inside it, an open card's finished ones folded. Edit changes
// its title and text in place. A refused press says why for a moment; an
// accepted one shows in the next picture.
function CardItem({ card, edits, setEdits }: { card: CardView } & EditsHeld) {
  const [said, say] = useSaid();
  // A finished card takes no Edit; one open on it is drawn as left.
  const open = card.closed ? null : (edits.get(card.id) ?? null);
  const now = open && standing(open.edit, card);
  const classes = ["item", card.kind && `kind-${card.kind}`, card.waits && "waits", card.closed && "closed"];
  // Inside a finished card, which the person opened its line to see, every
  // card is drawn; inside an open one, the finished ones fold.
  const inside = card.closed ? card.inside : card.inside.filter((inner) => !inner.closed);
  const finished = card.closed ? [] : card.inside.filter((inner) => inner.closed);
  const begin = () => setEdits((held) => beginEdit(held, card));
  const write = (values: { title: string; text: string }) => open && setEdits((held) => keepWords(held, open.edit, values));
  // Closes this Edit wherever its card is drawn by then.
  const close = () => open && setEdits((held) => endEdit(held, open.edit));
  // A Save's sending is its Edit's (`edit.sent`): a new map draws it again.
  const redraw = () => setEdits((held) => new Map(held));
  // Save's answer: an Edit saved, or with nothing changed, closes; one
  // not taken stays open on the person's words with why; a Save that sent
  // nothing does nothing.
  const saved = (reason: string | null | undefined) => {
    if (reason === undefined) return;
    if (reason === null) close();
    say(reason);
  };
  return (
    <article className={classes.filter(Boolean).join(" ")}>
      {open ? (
        <div className="edit">
          {now && (
            <p className="muted">
              Now on the card: <b>{now.title}</b>
              {now.text && ` · ${now.text}`}
            </p>
          )}
          <input
            aria-label="Title"
            value={open.values.title}
            onChange={(event) => write({ ...open.values, title: event.target.value })}
          />
          <textarea
            aria-label="Text"
            rows={3}
            value={open.values.text}
            onChange={(event) => write({ ...open.values, text: event.target.value })}
          />
          {editNote(open.edit, card) && <p className="reason">{editNote(open.edit, card)}</p>}
          <div className="acts">
            {saveable(open.edit, card) && (
              <button
                type="button"
                className="chip action"
                onClick={() => saveEdit(cyfr, open.edit, open.values, redraw).then(saved)}
              >
                <b>Save</b>
              </button>
            )}
            <button type="button" className="chip" onClick={close}>
              Cancel
            </button>
          </div>
        </div>
      ) : (
        <>
          <header>
            <span className="title">{card.title}</span>
            {card.mark && <span className={card.waits ? "mark waits" : "mark"}>{card.mark}</span>}
            {card.count && <span className="muted tabular">{card.count}</span>}
          </header>
          {card.text && <Prose card={card} />}
        </>
      )}
      {card.jobs.length > 0 && (
        <ul className="jobs">
          {card.jobs.map((job) => (
            <li key={job.id}>
              <b>{job.member}</b> <span className="muted">{job.status}</span> <JobTimes job={job} />
            </li>
          ))}
          {card.jobsMore > 0 && <li className="muted">{card.jobsMore} more</li>}
        </ul>
      )}
      {card.question ? (
        <AnswerForm key={card.form} card={card} say={say} />
      ) : (
        (card.choices.length > 0 || card.words) && (
          <div className="chips">
            {card.choices.map(({ label, picked }, index) => (
              <span key={index} className={picked ? "chip picked" : "chip"}>
                {label}
              </span>
            ))}
            {card.words && <span className="answer">{card.words}</span>}
          </div>
        )
      )}
      {card.files.length > 0 && (
        <ul className="files">
          {card.files.map((file) => (
            <li key={file.id}>
              <button className="link" title={`Open ${file.name}`} onClick={() => showFile(cyfr, file)}>
                {file.name}
              </button>
            </li>
          ))}
          {card.filesMore > 0 && <li className="muted">{card.filesMore} more</li>}
        </ul>
      )}
      {!card.closed && (
        <footer className="acts">
          {!open && (
            <button className="chip" title="Change its title and text" onClick={begin}>
              Edit
            </button>
          )}
          <button className="chip" onClick={() => dismissCard(cyfr, card).then(say)}>
            {card.dismiss}
          </button>
          {said !== null && <span className="reason bad">{said}</span>}
        </footer>
      )}
      {inside.length > 0 && (
        <div className="inside">
          {inside.map((inner) => (
            <CardItem key={inner.id} card={inner} edits={edits} setEdits={setEdits} />
          ))}
        </div>
      )}
      <Finished cards={finished} count={finishedCount(finished)} edits={edits} setEdits={setEdits} />
    </article>
  );
}

// The open Edits Thread holds, handed down to the cards it draws.
interface EditsHeld {
  edits: Edits;
  setEdits: (change: (edits: Edits) => Edits) => void;
}

// An Edit whose card is no longer open: the person's words, to copy, and
// why there is no Save; Close lets them go.
function LeftEdit({ open, close }: { open: Editing; close: () => void }) {
  return (
    <article className="item">
      <div className="edit">
        <p className="muted">
          Your edit of <b>{open.edit.read.title}</b>
        </p>
        <input aria-label="Title" readOnly value={open.values.title} />
        <textarea aria-label="Text" rows={3} readOnly value={open.values.text} />
        <p className="reason">{GONE}</p>
        <div className="acts">
          <button type="button" className="chip" onClick={close}>
            Close
          </button>
        </div>
      </div>
    </article>
  );
}

// A card's text, each link in it drawn as a link whose press asks CYFR to
// open it at the card's revision drawn; a press that opened nothing says
// why after the text for a moment, read against the card as drawn now.
function Prose({ card }: { card: CardView }) {
  const [missed, say] = useSaid<Missed>();
  return (
    <p className="text">
      {prose(card.text, cyfr.links(card.text)).map((piece, index) =>
        "link" in piece ? (
          <button key={index} className="link" onClick={() => openLink(cyfr, card, piece.link).then(say)}>
            {piece.link}
          </button>
        ) : (
          piece.text
        ),
      )}
      {missed !== null && <span className="reason bad"> {linkWords(missed, card)}</span>}
    </p>
  );
}

// The finished cards of a list folded into one line, "Finished · n" and
// their titles, which Show opens and Hide folds again; `more` counts those
// the stream did not send, said once it is open, or at once when no
// finished card was sent to show.
function Finished({ cards, count, more = 0, edits, setEdits }: { cards: CardView[]; count: number; more?: number } & EditsHeld) {
  const [shown, setShown] = useState(false);
  if (count === 0) return null;
  return (
    <div className="finished" aria-label="Finished cards">
      <div className="fold">
        <b className="tabular">Finished · {count}</b>
        <span className="muted titles">{cards.map((card) => card.title).join(", ")}</span>
        {cards.length > 0 && (
          <button type="button" className="chip" aria-expanded={shown} onClick={() => setShown(!shown)}>
            {shown ? "Hide" : "Show"}
          </button>
        )}
      </div>
      {shown && (
        <div className="items closed">
          {cards.map((card) => (
            <CardItem key={card.id} card={card} edits={edits} setEdits={setEdits} />
          ))}
        </div>
      )}
      {more > 0 && (shown || cards.length === 0) && <p className="more">{more} more finished</p>}
    </div>
  );
}

// A waiting card's answer form: its choices to pick, a box for words and
// Send, which answers with what the form holds. Its draft is the model's,
// kept by card and question (`draftOf`), so a form drawn again finds it.
function AnswerForm({ card, say }: { card: CardView; say: (said: string | null) => void }) {
  const [draft, setShown] = useState<Draft>(() => draftOf(card));
  const setDraft = (next: Draft) => setShown(keepDraft(card, next));
  return (
    <div className="answer-form">
      {card.choices.length > 0 && (
        <div className="chips">
          {card.choices.map(({ label }, index) => (
            <button
              key={index}
              type="button"
              aria-pressed={draft.picked.includes(index)}
              className={draft.picked.includes(index) ? "chip action picked" : "chip action"}
              onClick={() => setDraft(pick(draft, card, index))}
            >
              <b>{label}</b>
            </button>
          ))}
        </div>
      )}
      <textarea
        aria-label="Your answer in words"
        rows={2}
        placeholder={card.asks === "words" ? "Your answer" : "Words to add, if you like"}
        value={draft.words}
        onChange={(event) => setDraft({ ...draft, words: boundWords(event.target.value) })}
      />
      <button type="button" className="chip action" onClick={() => answerCard(cyfr, card, draft).then(say)}>
        <b>Send</b>
      </button>
    </div>
  );
}

// A workspace thread on the daily thread's canvas; a press shows it.
function ThreadRow({ thread }: { thread: Summary }) {
  const said = [thread.count, atWork(thread.atWork)];
  return (
    <button className="thread" title={`Show ${thread.title}`} onClick={() => showThread(cyfr, thread)}>
      <span className="title">{thread.title}</span>
      {thread.status && <span className={thread.waits ? "mark waits" : "mark"}>{thread.status}</span>}
      <span className="muted">{said.filter(Boolean).join(" · ")}</span>
    </button>
  );
}

// The sections the person hid, each to show again.
function Hidden({ state }: { state: State }) {
  const list = hidden(state);
  if (list.length === 0) return null;
  return (
    <nav className="hidden" aria-label="Hidden sections">
      <span className="muted">Hidden</span>
      {list.map((widget) => (
        <button key={widget} className="chip action" onClick={() => showWidget(cyfr, widget, true)}>
          <b>Show {TITLES[widget]}</b>
        </button>
      ))}
    </nav>
  );
}

// The first steps, each to open or hide, and the way back to the hidden
// ones.
function FirstSteps({ state }: { state: State }) {
  const steps = firstSteps(state);
  return (
    <>
      {steps.offered.length > 0 && (
        <section className="card steps" aria-label="First steps">
          <h2>First steps</h2>
          {steps.offered.map((step) => (
            <div key={step.page} className="step">
              <div className="body">
                <div className="title">{step.title}</div>
                <p className="why">{step.text}</p>
              </div>
              <button className="chip action" onClick={() => takeStep(cyfr, step)}>
                <b>{step.title}</b>
              </button>
              <button className="chip" title="Hide this step" onClick={() => hideStep(cyfr, state, step)}>
                Hide
              </button>
            </div>
          ))}
        </section>
      )}
      {steps.hidden.length > 0 && (
        <nav className="hidden" aria-label="Hidden steps">
          <button className="chip action" title="Show the steps you hid" onClick={() => showSteps(cyfr, state)}>
            <b>Getting started</b>
          </button>
        </nav>
      )}
    </>
  );
}

// Whose runs a section lists, where its heading could be read as the
// workspace's own.
function Scope({ state }: { state: State }) {
  const whose = scope(state.thread);
  return whose && <p className="note">{whose}</p>;
}

function Attention({ state }: { state: State }) {
  const list = causes(state);
  if (list.length === 0) return null;
  return (
    <Section
      widget="attention"
      state={state}
      count={String(list.length)}
      refusal={state.refusals["runs.changes"]}
      streams={["runs.changes"]}
    >
      <Scope state={state} />
      {list.map((cause) => (
        <CauseRow key={cause.cause} cause={cause} />
      ))}
    </Section>
  );
}

function CauseRow({ cause }: { cause: Cause }) {
  return (
    <div className="issue">
      <Dot status="warn" />
      <div className="body">
        <div className="title">
          {cause.count} {cause.count === 1 ? "run" : "runs"} failed
          {cause.short !== "Failed" && <span className="muted"> · {cause.short.toLowerCase()}</span>}
        </div>
        <div className="chips">
          {cause.entries.map(({ ref, name, count }) => (
            <span key={ref ?? name} className="chip">
              <b>{name}</b>
              {count > 1 && <span className="muted"> ×{count}</span>}
            </span>
          ))}
        </div>
      </div>
    </div>
  );
}

function Runs({ state }: { state: State }) {
  const { rows, more } = recentRows(state, ROWS);
  const squares = strip(state);
  return (
    <Section
      widget="runs"
      state={state}
      count={state.runs.length > 0 ? `last ${state.runs.length}` : undefined}
      refusal={state.refusals["runs.changes"]}
      streams={["runs.changes"]}
    >
      <Scope state={state} />
      {rows.length === 0 ? (
        told(state, "runs.changes") && (
          <p className="empty">No runs yet. A run of any reagent shows here as it happens.</p>
        )
      ) : (
        <>
          <div className="strip" aria-label="Your last runs, newest first">
            {squares.map((status, i) => (
              <i key={i} className={status} title={label(status)} />
            ))}
          </div>
          <div className="strip-ends">
            <span>newest</span>
            <span>oldest</span>
          </div>
          {rows.map((row) => (
            <Run key={row.id} row={row} />
          ))}
          {more > 0 && <p className="more">{more} more</p>}
        </>
      )}
      <p className="sentence">{SENTENCES.reagent}</p>
    </Section>
  );
}

function Tinctures({ state }: { state: State }) {
  return (
    <Section
      widget="tinctures"
      state={state}
      count={state.tinctures?.length ? String(state.tinctures.length) : undefined}
    >
      {state.tinctures === null ? null : state.tinctures.length === 0 ? (
        <p className="empty">No tinctures are installed yet. Ask Aqua to make you one.</p>
      ) : (
        <div className="launcher">
          {state.tinctures.map((tincture) => (
            <TinctureTile key={tincture.ref} tincture={tincture} />
          ))}
        </div>
      )}
      <p className="sentence">{SENTENCES.tincture}</p>
    </Section>
  );
}

// A tincture's tile; a tap the shell dropped says so under it for a moment.
function TinctureTile({ tincture }: { tincture: InstalledTincture }) {
  const mark = monogram(tincture.name);
  const [said, say] = useSaid();
  return (
    <button
      className={tincture.open ? "tile open" : "tile"}
      title={tincture.open ? `${tincture.name} is open` : `Open ${tincture.name}`}
      onClick={() => openTincture(cyfr, tincture).then(say)}
    >
      {tincture.icon ? (
        <span className="icon">{tincture.icon}</span>
      ) : (
        <span className="icon monogram" style={{ ["--hue" as string]: String(mark.hue) }}>
          {mark.letter}
        </span>
      )}
      <span className="label">{tincture.name}</span>
      {said !== null && <span className="said">{said}</span>}
    </button>
  );
}

function Schedules({ state, now }: { state: State; now: Date }) {
  const rows = scheduleRows(state, now);
  const days = week(state, now);
  const known = told(state, "schedules.changes");
  return (
    <Section
      widget="schedules"
      state={state}
      count={rows.length > 0 ? String(rows.length) : known ? "none yet" : undefined}
      refusal={state.refusals["schedules.changes"]}
      streams={["schedules.changes", "schedule_runs.changes"]}
    >
      {rows.length === 0 ? (
        known && (
          <p className="empty">
            Nothing is scheduled. Ask Aqua to run something for you, say every morning at seven.
          </p>
        )
      ) : (
        rows.map((row) => <Schedule key={row.id} row={row} />)
      )}
      <div className="week" aria-label="Next runs this week">
        {days.map((day) => (
          <div
            key={day.label + day.day}
            className={day.today ? "day today" : "day"}
          >
            <span>{day.label}</span>
            <b>{day.day}</b>
            {day.next.length > 0 ? (
              <span className="fires">
                {day.next.map((name, i) => (
                  <i key={i} title={`Next run: ${name}`}>
                    ●
                  </i>
                ))}
              </span>
            ) : (
              <span className="fires none">·</span>
            )}
          </div>
        ))}
      </div>
    </Section>
  );
}

// A run's row. A failed one names who started it and opens its run's page.
function Run({ row }: { row: RunRow }) {
  const detail = [row.detail, row.starter].filter(Boolean).join(" · ");
  return (
    <div className="run">
      <Dot status={row.status} />
      <span className="name">
        {row.status === "bad" ? (
          <button className="link" title={`See why ${row.name} failed`} onClick={() => showRun(cyfr, row)}>
            <b>{row.name}</b>
          </button>
        ) : (
          <b>{row.name}</b>
        )}{" "}
        <span className="muted">{detail}</span>
      </span>
      <span className={`reason ${row.status}`}>{row.reason}</span>
      <span className="muted tabular">{row.duration}</span>
    </div>
  );
}

// A schedule's row: when it runs next and last, and its runs and errors.
function Schedule({ row }: { row: ScheduleRow }) {
  return (
    <div className="schedule">
      <Dot status={row.paused ? "warn" : row.lastOutcome === "bad" ? "bad" : "ok"} />
      <div className="body">
        <div className="title">{row.name}</div>
        <div className="muted">
          next {row.next} · last {row.last} · {row.tally}
        </div>
        {row.lastFailure !== null && <div className="reason bad">{row.lastFailure}</div>}
      </div>
    </div>
  );
}

// A section, unless the person hid it: its heading with a control to hide
// it, then its content, or the sentence its stream was refused with in
// place of the content.
function Section({
  widget,
  fixed = false,
  state,
  count,
  refusal,
  streams = [],
  children,
}: {
  widget: string;
  // A section the person cannot hide.
  fixed?: boolean;
  state: State;
  count?: string;
  refusal?: string;
  // The streams the section reads, whose delivery it says.
  streams?: string[];
  children: ReactNode;
}) {
  if (!fixed && !isShown(state.prefs, widget)) return null;
  const note = deliveryNote(state, streams);
  return (
    <section className="card">
      <h2>
        {TITLES[widget]} {count && <span className="count">{count}</span>}
        {!fixed && (
          <button className="hide" title={`Hide ${TITLES[widget]}`} onClick={() => showWidget(cyfr, widget, false)}>
            Hide
          </button>
        )}
      </h2>
      {refusal ? (
        <p className="refusal">{refusal}</p>
      ) : note?.state === "denied" ? (
        <p className="refusal">{note.text}</p>
      ) : note ? (
        <>
          <p className="note">{note.text}</p>
          <div className={note.state === "stale" ? "tired" : undefined}>{children}</div>
        </>
      ) : (
        children
      )}
    </section>
  );
}

// What a tap's answer says, held for a moment after the last answer and
// then gone (`sayer`).
function useSaid<T = string>(): [T | null, (said: T | null) => void] {
  const [said, setSaid] = useState<T | null>(null);
  const [{ say, stop }] = useState(() => sayer<T>(setSaid));
  useEffect(() => stop, [stop]);
  return [said, say];
}

function Dot({ status }: { status: Status }) {
  return <span className={`dot ${status}`} aria-label={label(status)} />;
}

function label(status: Status): string {
  return { ok: "finished", bad: "failed", warn: "stopped", run: "running" }[status];
}
