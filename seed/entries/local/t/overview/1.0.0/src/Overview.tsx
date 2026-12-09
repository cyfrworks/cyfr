import { useEffect, useRef, useState } from "react";
import {
  EMPTY,
  SAID_MS,
  answerCard,
  boundWords,
  clearNote,
  deliveryNote,
  draftOf,
  keepDraft,
  overview,
  pick,
  start,
  type CardView,
  type Draft,
  type Figure,
  type Lanes,
  type Member,
} from "./model";

// How often the page draws its times again: how long a card has been
// open, how long a member has been at work, and the lanes' now.
const TICK_MS = 30_000;

// What a press's answer said, and on which card.
interface Said {
  card: string;
  text: string;
}

export default function Overview() {
  const [state, setState] = useState(EMPTY);
  const [now, setNow] = useState(() => Date.now());
  const [said, setSaid] = useState<Said | null>(null);
  const quiet = useRef<ReturnType<typeof setTimeout> | null>(null);

  useEffect(() => start(cyfr, setState), []);
  useEffect(() => {
    const timer = setInterval(() => setNow(Date.now()), TICK_MS);
    return () => clearInterval(timer);
  }, []);

  // A press's answer is said on its card for SAID_MS; null says nothing.
  const say = (card: string, text: string | null) => {
    if (text === null) return;
    if (quiet.current !== null) clearTimeout(quiet.current);
    setSaid({ card, text });
    quiet.current = setTimeout(() => setSaid(null), SAID_MS);
  };
  const saidOn = (card: CardView) => (said && said.card === card.id ? said.text : null);

  // A refused act is said on its card, where focus stays. An act done takes
  // its card from its list, so focus goes to the first control of the card
  // after it in that list as drawn when pressed (the one before it when it
  // was the last), or to the Open section's heading when none is left,
  // never to the page's body.
  const openHeading = useRef<HTMLHeadingElement>(null);
  const answered = (card: CardView, list: CardView[]) => {
    const index = list.findIndex((other) => other.id === card.id);
    const next = list[index + 1] ?? list[index - 1];
    return (text: string | null) => {
      if (text !== null) return say(card.id, text);
      const row = next ? document.querySelector(`[data-card="${CSS.escape(next.id)}"]`) : null;
      (row?.querySelector<HTMLElement>("button, input") ?? openHeading.current)?.focus();
    };
  };

  // Drawn at the stream's time, so a picture just heard reads as now.
  const view = overview(state, Math.max(now, Date.now()));
  const note = deliveryNote(state);
  const notes = view.open.filter((card) => card.clears);
  const empty = state.told && view.waiting.length === 0 && view.open.length === 0 && view.todayCount === 0 && view.earlierCount === 0;

  return (
    <main>
      <header className="heading">
        <h1>{view.title}</h1>
        {view.status && <span className="tag">{view.status}</span>}
        <span className="sub tabular">Overview · {view.at}</span>
      </header>
      {note && <p className="note">{note}</p>}
      {state.refusal && <p className="refusal">{state.refusal}</p>}
      {view.waiting.length > 0 && (
        <section className="sec waiting" aria-label="Waits for you">
          <h2 className="sh">
            Waits for you <b className="tabular">{view.waiting.length}</b>
          </h2>
          {view.waiting.map((card) => (
            <Waiting key={card.form} card={card} said={saidOn(card)} say={answered(card, view.waiting)} />
          ))}
        </section>
      )}
      <div className="figs">
        {view.figures.map((figure) => (
          <FigureBox key={figure.id} figure={figure} />
        ))}
      </div>
      {empty && <p className="empty">No cards yet. Aqua writes them here as you talk.</p>}
      <div className="cols">
        <div className="col">
          <section className="sec" aria-label="Open">
            <h2 className="sh" ref={openHeading} tabIndex={-1}>
              Open <b className="tabular">{view.open.length + view.openMore}</b>
            </h2>
            {view.open.length > 0 && (
              <div className="r open hd" aria-hidden="true">
                <span />
                <span>Card</span>
                <span>Kind</span>
                <span>In</span>
                <span>Who</span>
                <span className="num">Open for</span>
              </div>
            )}
            {view.open.map((card) => (
              <OpenRow key={card.id} card={card} hues={view.hues} said={saidOn(card)} say={answered(card, notes)} />
            ))}
            {state.told && view.open.length === 0 && <p className="none">Nothing open.</p>}
            {view.openMore > 0 && <p className="more">{view.openMore} more open</p>}
          </section>
          <section className="sec" aria-label="Finished">
            <Finished label="Finished today" cards={view.today} count={view.todayCount} hues={view.hues} told={state.told} none="Nothing finished today." />
            {view.earlierCount > 0 && (
              <Finished label="Earlier days" cards={view.earlier} count={view.earlierCount} hues={view.hues} told={state.told} none="" />
            )}
          </section>
        </div>
        <div className="col">
          <section className="sec" aria-label="Crew">
            <h2 className="sh">
              Crew <b>{view.crew.filter((m) => m.state === "at_work").length} at work</b>
            </h2>
            {view.crew.map((member) => (
              <CrewRow key={member.name} member={member} />
            ))}
            {state.told && view.crew.length === 0 && (
              <p className="none">
                {view.unseen ? `None of your crew of ${view.unseen} has had a job here yet.` : "No crew member has had a job here yet."}
              </p>
            )}
            {view.crew.length > 0 && view.unseen !== null && view.unseen > 0 && (
              <p className="more">
                {view.unseen} more of the crew {view.unseen === 1 ? "has" : "have"} no job here
              </p>
            )}
          </section>
          <section className="sec" aria-label="Today">
            <h2 className="sh">Today {view.lanes && <b className="tabular">{view.lanes.from} to now</b>}</h2>
            {view.lanes ? <TodayLanes lanes={view.lanes} /> : state.told && <p className="none">No jobs today.</p>}
          </section>
        </div>
      </div>
    </main>
  );
}

// A figure: what it counts, its number and the line under it, which wraps
// with each separator kept with what it follows and each number with its
// word. The first lights while a card waits on the person.
function FigureBox({ figure }: { figure: Figure }) {
  const classes = ["fig", figure.lit && "lit", figure.zero && "zero"].filter(Boolean).join(" ");
  const detail = figure.detail.replace(/ · /g, "\u00a0· ").replace(/(\d) /g, "$1\u00a0");
  return (
    <div className={classes} data-figure={figure.id}>
      <div className="l">{figure.label}</div>
      <div className="n tabular">
        {figure.value}
        {figure.unit && <small>{figure.unit}</small>}
      </div>
      <div className="d">{detail}</div>
    </div>
  );
}

// A card that waits on the person, answered in place: its question, where
// it stands and how long it has waited, its choices to pick, words to
// write and Answer, which answers with what the form holds.
function Waiting({ card, said, say }: { card: CardView; said: string | null; say: (text: string | null) => void }) {
  const [draft, setShown] = useState<Draft>(() => draftOf(card));
  const setDraft = (next: Draft) => setShown(keepDraft(card, next));
  const answer = () => answerCard(cyfr, card, draft).then(say);
  const meta = [card.key, card.kindWord, card.within || "This thread", card.made && `asked ${card.made}, waiting ${card.age}`].filter(Boolean);
  return (
    <article className="waitrow" data-card={card.id}>
      <div className="q">
        <span className="title">{card.title}</span>
        <span className="meta tabular">{meta.join(" · ")}</span>
      </div>
      <div className="a" role="group" aria-label={`Answer ${card.title}`}>
        {card.choices.map(({ label }, index) => (
          <button
            key={index}
            type="button"
            aria-pressed={draft.picked.includes(index)}
            className={draft.picked.includes(index) ? "btn picked" : "btn"}
            onClick={() => setDraft(pick(draft, card, index))}
          >
            {label}
          </button>
        ))}
        <input
          aria-label="Your answer in words"
          placeholder={card.choices.length > 0 ? "or say it in words" : "Your answer"}
          value={draft.words}
          onChange={(event) => setDraft({ ...draft, words: boundWords(event.target.value) })}
          onKeyDown={(event) => {
            if (event.key === "Enter") answer();
          }}
        />
        <button type="button" className="btn primary" onClick={answer}>
          Answer
        </button>
      </div>
      {said !== null && <p className="reason bad">{said}</p>}
    </article>
  );
}

// An open card: its key, title, kind, what holds it, who is on it and for
// how long it has been open; a note's Clear clears it.
function OpenRow({
  card,
  hues,
  said,
  say,
}: {
  card: CardView;
  hues: Record<string, number>;
  said: string | null;
  say: (text: string | null) => void;
}) {
  return (
    <div className="r open" data-card={card.id}>
      <span className="k tabular">{card.key}</span>
      <span className="t">
        <span className="title" title={card.title}>
          {card.title}
        </span>
        {card.clears && (
          <button type="button" className="btn small" title="Clear this note" onClick={() => clearNote(cyfr, card).then(say)}>
            Clear
          </button>
        )}
      </span>
      <span className="m">{card.kindWord}</span>
      <span className="m">{card.within || "This thread"}</span>
      {card.workers.length > 0 ? (
        <span className="m work">
          <Pip hue={hues[card.workers[0]]} />
          {card.workers.join(", ")}
          {card.since && `, since ${card.since}`}
        </span>
      ) : (
        <span className="m">Nobody</span>
      )}
      <span className="num tabular">{card.age}</span>
      {said !== null && <p className="reason bad">{said}</p>}
    </div>
  );
}

// Finished cards folded into one line, "Finished today · n" and their
// titles, which Show opens and Hide folds again; the count holds those the
// stream did not send, said once it is open, or at once when none was sent
// to show.
function Finished({
  label,
  cards,
  count,
  hues,
  told,
  none,
}: {
  label: string;
  cards: CardView[];
  count: number;
  hues: Record<string, number>;
  told: boolean;
  none: string;
}) {
  const [shown, setShown] = useState(false);
  if (!told) return null;
  if (count === 0) {
    return (
      <>
        <h2 className="sh">
          {label} <b className="tabular">0</b>
        </h2>
        {none && <p className="none">{none}</p>}
      </>
    );
  }
  const more = count - cards.reduce((sum, card) => sum + 1 + insideCount(card), 0);
  return (
    <div className="finished" aria-label={label}>
      <div className="fold">
        <h2 className="sh">
          {label} <b className="tabular">· {count}</b>
        </h2>
        <span className="titles">{cards.map((card) => card.title).join(", ")}</span>
        {cards.length > 0 && (
          <button type="button" className="btn small" aria-expanded={shown} onClick={() => setShown(!shown)}>
            {shown ? "Hide" : "Show"}
          </button>
        )}
      </div>
      {shown && (
        <>
          <div className="r done hd" aria-hidden="true">
            <span />
            <span>Card</span>
            <span>Kind</span>
            <span>In</span>
            <span>By</span>
            <span className="num">At</span>
          </div>
          {cards.map((card) => (
            <DoneRows key={card.id} card={card} hues={hues} nested={false} />
          ))}
        </>
      )}
      {more > 0 && (shown || cards.length === 0) && <p className="more">{more} more finished</p>}
    </div>
  );
}

function insideCount(card: CardView): number {
  return card.inside.reduce((sum, inner) => sum + 1 + insideCount(inner), 0);
}

// A finished card's row, and under it the finished cards inside it.
function DoneRows({ card, hues, nested }: { card: CardView; hues: Record<string, number>; nested: boolean }) {
  const by = card.by === "Aqua" ? null : card.by;
  return (
    <>
      <div className="r done">
        <span className="k tabular">{card.key}</span>
        <span className={nested ? "t ins" : "t"}>
          <span className="title" title={card.title}>
            {card.title}
          </span>
          {card.dropped && <span className="mark">Dropped</span>}
        </span>
        <span className="m">{card.kindWord}</span>
        <span className="m">{card.within || "This thread"}</span>
        <span className="m">
          {by && by !== "You" && <Pip hue={hues[by]} />}
          {by === "You" && <i className="pip you" />}
          {card.by}
        </span>
        <span className="num tabular">{card.closedAt}</span>
      </div>
      {card.inside.map((inner) => (
        <DoneRows key={inner.id} card={inner} hues={hues} nested />
      ))}
    </>
  );
}

// A crew member seen in the thread's jobs: what they are on, or when they
// were last free and their jobs today.
function CrewRow({ member }: { member: Member }) {
  return (
    <div className={`crew ${member.state}`}>
      <span className="n" title={member.name}>
        <Pip hue={member.hue} />
        {member.name}
      </span>
      <span className="w">{member.state === "free" ? member.line : member.on || member.line}</span>
      <span className="st tabular">{member.word}</span>
    </div>
  );
}

// Today's jobs, one lane per member, on one time line ending now.
function TodayLanes({ lanes }: { lanes: Lanes }) {
  return (
    <div className="lanes">
      {lanes.lanes.map((lane) => (
        <div key={lane.name} className="lane">
          <span className="who">{lane.name}</span>
          <div className="track" role="img" aria-label={lane.said} title={lane.said}>
            {lane.bars.map((bar, index) => (
              <i
                key={index}
                className={`hue-${lane.hue}${bar.live ? " live" : ""}`}
                style={{ left: `${bar.left}%`, width: `${bar.width}%` }}
              />
            ))}
          </div>
        </div>
      ))}
      <div className="axis tabular" aria-hidden="true">
        <span />
        <div>
          {lanes.ticks.map((tick, index) => (
            <span key={index}>{tick}</span>
          ))}
        </div>
      </div>
    </div>
  );
}

// A member's colour.
function Pip({ hue }: { hue: number | undefined }) {
  return <i className={`pip hue-${hue ?? 0}`} />;
}
