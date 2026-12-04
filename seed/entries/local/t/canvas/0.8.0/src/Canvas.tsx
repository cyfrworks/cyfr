import { useEffect, useLayoutEffect, useRef, useState, type ReactNode } from "react";
import {
  EMPTY,
  attentionColumn,
  causes,
  deliveryNote,
  firstSteps,
  grantEntry,
  hidden,
  isShown,
  monogram,
  openTincture,
  pressSchedule,
  recentRows,
  retryRun,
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
  week,
  type Cause,
  type InstalledTincture,
  type RunRow,
  type ScheduleRow,
  type State,
  type Status,
  SENTENCES,
} from "./model";

// How many runs the rows show before "N more".
const ROWS = 8;
// The narrowest page the desk's two columns fit, below which it stacks
// them as the hand does.
const TWO_COLUMNS_PX = 860;

// Each section's heading, by its widget.
const TITLES: Record<string, string> = {
  attention: "Needs attention",
  runs: "Recent runs",
  tinctures: "Tinctures",
  schedules: "Schedules",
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

  const stacked = state.posture === "hand" || width < TWO_COLUMNS_PX;
  const day = today(state, now);
  const attention = <Attention state={state} />;

  return (
    <main className={stacked ? "stacked" : "desk"}>
      <header className="today">
        <h1>{day.date}</h1>
        <p>{day.sentence}</p>
      </header>
      <Hidden state={state} />
      <FirstSteps state={state} />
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
      {list.map((cause) => (
        <CauseRow key={cause.cause} cause={cause} />
      ))}
    </Section>
  );
}

function CauseRow({ cause }: { cause: Cause }) {
  return (
    <div className="issue">
      <Dot status={cause.grantable ? "bad" : "warn"} />
      <div className="body">
        <div className="title">
          {cause.count} {cause.count === 1 ? "run" : "runs"} failed
          {cause.short !== "Failed" && <span className="muted"> · {cause.short.toLowerCase()}</span>}
        </div>
        <div className="chips">
          {cause.entries.map(({ ref, name, count }) =>
            cause.grantable && ref !== null ? (
              <button
                key={ref}
                className="chip action"
                title={`Ask CYFR to grant ${name}`}
                onClick={() => grantEntry(cyfr, ref)}
              >
                <b>Grant {name}</b>
                {count > 1 && <span className="muted"> ×{count}</span>}
              </button>
            ) : (
              <span key={ref ?? name} className="chip">
                <b>{name}</b>
                {count > 1 && <span className="muted"> ×{count}</span>}
              </span>
            )
          )}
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
      {rows.length === 0 ? (
        <p className="empty">No runs yet. A run of any reagent shows here as it happens.</p>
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
      count={state.tinctures.length > 0 ? String(state.tinctures.length) : undefined}
    >
      {state.tinctures.length === 0 ? (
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
  return (
    <Section
      widget="schedules"
      state={state}
      count={rows.length > 0 ? String(rows.length) : "none yet"}
      refusal={state.refusals["schedules.changes"]}
      streams={["schedules.changes", "schedule_runs.changes"]}
    >
      {rows.length === 0 ? (
        <p className="empty">
          Nothing is scheduled. Ask Aqua to run something for you, say every morning at seven.
        </p>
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

// A run's row. A failed one names who started it and opens its run's page;
// one a retry runs offers Retry, which says its answer for a moment, the
// new run showing as its own row.
function Run({ row }: { row: RunRow }) {
  const [said, setSaid] = useSaid();
  const [waiting, setWaiting] = useState(false);

  const retry = () => {
    setWaiting(true);
    retryRun(cyfr, row)
      .then(setSaid)
      .finally(() => setWaiting(false));
  };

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
      <span className={`reason ${said === null ? row.status : ""}`}>{said ?? row.reason}</span>
      <span className="muted tabular">{row.duration}</span>
      {row.retry ? (
        <button
          className="chip action retry"
          disabled={waiting}
          aria-label={`Retry ${row.name}`}
          onClick={retry}
        >
          <b>{waiting ? "Retrying" : "Retry"}</b>
        </button>
      ) : (
        <span />
      )}
    </div>
  );
}

// A schedule's row, with Pause or Resume; a refused press says why for a
// moment, and an accepted one shows as the schedule's next change.
function Schedule({ row }: { row: ScheduleRow }) {
  const [refused, setRefused] = useSaid();

  return (
    <div className="schedule">
      <Dot status={row.paused ? "warn" : row.lastOutcome === "bad" ? "bad" : "ok"} />
      <div className="body">
        <div className="title">{row.name}</div>
        <div className="muted">
          next {row.next} · last {row.last} · {row.runs} runs, {row.errors} errors
        </div>
        {refused !== null && <div className="reason bad">Refused · {refused}</div>}
      </div>
      {row.control !== null && (
        <button className="chip action" onClick={() => pressSchedule(cyfr, row).then(setRefused)}>
          <b>{row.paused ? "Resume" : "Pause"}</b>
        </button>
      )}
    </div>
  );
}

// A section, unless the person hid it: its heading with a control to hide
// it, then its content, or the sentence its stream was refused with in
// place of the content.
function Section({
  widget,
  state,
  count,
  refusal,
  streams = [],
  children,
}: {
  widget: string;
  state: State;
  count?: string;
  refusal?: string;
  // The streams the section reads, whose delivery it says.
  streams?: string[];
  children: ReactNode;
}) {
  if (!isShown(state.prefs, widget)) return null;
  const note = deliveryNote(state, streams);
  return (
    <section className="card">
      <h2>
        {TITLES[widget]} {count && <span className="count">{count}</span>}
        <button className="hide" title={`Hide ${TITLES[widget]}`} onClick={() => showWidget(cyfr, widget, false)}>
          Hide
        </button>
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
function useSaid(): [string | null, (said: string | null) => void] {
  const [said, setSaid] = useState<string | null>(null);
  const [{ say, stop }] = useState(() => sayer(setSaid));
  useEffect(() => stop, [stop]);
  return [said, say];
}

function Dot({ status }: { status: Status }) {
  return <span className={`dot ${status}`} aria-label={label(status)} />;
}

function label(status: Status): string {
  return { ok: "finished", bad: "failed", warn: "stopped", run: "running" }[status];
}
