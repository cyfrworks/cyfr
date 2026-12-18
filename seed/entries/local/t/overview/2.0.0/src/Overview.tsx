import { useEffect, useRef, useState } from "react";
import {
  EMPTY,
  GONE,
  SAID_MS,
  answerCard,
  askAqua,
  beginEdit,
  boundWords,
  chooseCard,
  deliveryNote,
  dismissCard,
  draftOf,
  editNote,
  emptyWords,
  endEdit,
  keepDraft,
  redraft,
  keepWords,
  leftEdits,
  overview,
  pick,
  saveEdit,
  saveable,
  standing,
  start,
  type Ask,
  type CardView,
  type Day,
  type Draft,
  type Editing,
  type Edits,
  type Member,
} from "./model";

// How often the page draws its times again: how long a card has been
// open, how long a member has been at work, and the time line's now.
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
  // was the last), or to the page's heading when none is left, never to the
  // page's body.
  const top = useRef<HTMLHeadingElement>(null);
  const answered = (card: CardView, list: CardView[]) => {
    const index = list.findIndex((other) => other.id === card.id);
    const next = list[index + 1] ?? list[index - 1];
    return (text: string | null) => {
      if (text !== null) return say(card.id, text);
      const row = next ? document.querySelector(`[data-card="${CSS.escape(next.id)}"]`) : null;
      (row?.querySelector<HTMLElement>("button, input") ?? top.current)?.focus();
    };
  };

  // Drawn at the stream's time, so a picture just heard reads as now.
  const view = overview(state, Math.max(now, Date.now()));
  // The open Edits, by card, held here above the rows (`Edits`); one whose
  // card is no longer open keeps its words above the lists.
  const [edits, setEdits] = useState<Edits>(() => new Map());
  const held = { edits, setEdits };
  const gone = leftEdits(edits, [...view.waiting, ...view.open].map((card) => card.id));
  const note = deliveryNote(state);
  const shared = state.thread?.kind === "shared";

  return (
    <main>
      <header className="heading">
        <h1 ref={top} tabIndex={-1}>
          {view.title}
        </h1>
        {view.status && <span className={view.status === "Needs you" ? "tag waits" : "tag"}>{view.status}</span>}
        {view.said.length > 0 && <p className="said tabular">{view.said.join(" · ")}</p>}
      </header>
      {note && <p className="note">{note}</p>}
      {state.refusal && <p className="refusal">{state.refusal}</p>}
      {gone.map((open) => (
        <LeftEdit key={open.edit.card} open={open} close={() => setEdits((all) => endEdit(all, open.edit))} />
      ))}
      {(view.waiting.length > 0 || view.asks.length > 0) && (
        <section className="sec waiting" aria-label="Needs you">
          <h2 className="sh">Needs you</h2>
          {view.waiting.map((card) => (
            <Waiting key={card.form} card={card} said={saidOn(card)} say={answered(card, view.waiting)} {...held} />
          ))}
          {view.asks.map((ask) => (
            <AskRow key={ask.id} ask={ask} />
          ))}
        </section>
      )}
      {state.told && view.bare && (
        <div className="empty">
          <p>{emptyWords(state.thread)}</p>
          {!shared && (
            <button type="button" className="btn primary" onClick={() => askAqua(cyfr)}>
              Ask Aqua
            </button>
          )}
        </div>
      )}
      {view.day && (
        <section className="sec day" aria-label="Today">
          <h2 className="sh">
            Today <b className="tabular">{view.day.from} to now</b>
          </h2>
          <DayLine day={view.day} />
        </section>
      )}
      {(view.open.length > 0 || view.openMore > 0 || view.crew.length > 0) && (
        <div className={view.crew.length > 0 ? "cols" : "cols one"}>
          {(view.open.length > 0 || view.openMore > 0) && (
            <section className="sec" aria-label="Open">
              <h2 className="sh">Open</h2>
              {view.open.map((card) => (
                <OpenRow key={card.id} card={card} hues={view.hues} said={saidOn(card)} say={answered(card, view.open)} {...held} />
              ))}
              {view.openMore > 0 && <p className="more">{view.openMore} more open</p>}
            </section>
          )}
          {view.crew.length > 0 && (
            <section className="sec" aria-label="Crew">
              <h2 className="sh">
                Crew <b>{view.crew.filter((m) => m.state === "at_work").length} at work</b>
              </h2>
              {view.crew.map((member) => (
                <CrewRow key={member.name} member={member} />
              ))}
            </section>
          )}
        </div>
      )}
      {(view.todayCount > 0 || view.earlierCount > 0) && (
        <section className="sec" aria-label="Finished">
          {view.todayCount > 0 && <Finished label="Finished today" cards={view.today} count={view.todayCount} hues={view.hues} />}
          {view.earlierCount > 0 && <Finished label="Earlier days" cards={view.earlier} count={view.earlierCount} hues={view.hues} />}
        </section>
      )}
    </main>
  );
}

// A card that waits on the person, answered in place: its question, how
// long it has waited, its choices, words to write and Send. On a card that
// asks one, a press on a choice answers with it at once, and Send stands
// only once words are written (or the card has no choice); on one that
// asks many, the choices are picked and Send answers. From the press until
// its answer comes the form shows what was sent and takes no other choice
// and no other word; an answer refused leaves what the person chose. Under
// it stand Edit and Dismiss, as on every open card.
function Waiting({ card, said, say, edits, setEdits }: { card: CardView; said: string | null; say: (text: string | null) => void } & EditsHeld) {
  const [draft, setShown] = useState<Draft>(() => draftOf(card));
  const [sending, setSending] = useState(false);
  // While an answer is on its way the draft held stays (`redraft`).
  const setDraft = (next: Draft) => setShown((held) => keepDraft(card, redraft(held, next, sending)));
  const open = edits.get(card.id) ?? null;
  const sent = (answer: () => Promise<string | null>) => {
    if (sending) return;
    setSending(true);
    answer().then((text) => {
      setSending(false);
      say(text);
    });
  };
  const send = () => sent(() => answerCard(cyfr, card, draft));
  const one = card.asks === "one";
  const meta = [card.within && `in ${card.within}`, card.made && `asked ${card.made}`, card.age && `waiting ${card.age}`].filter(Boolean);
  return (
    <article className="waitrow" data-card={card.id}>
      {open ? (
        <EditForm card={card} open={open} setEdits={setEdits} say={say} />
      ) : (
        <div className="q">
          <span className="title">{card.title}</span>
          {card.text && <p className="text">{card.text}</p>}
          <span className="meta tabular">{meta.join(" · ")}</span>
        </div>
      )}
      <div className="a" role="group" aria-label={`Answer ${card.title}`}>
        {card.choices.map(({ label }, index) => (
          <button
            key={index}
            type="button"
            aria-disabled={sending}
            aria-pressed={one ? undefined : draft.picked.includes(index)}
            className={one ? "btn primary" : draft.picked.includes(index) ? "btn choice picked" : "btn choice"}
            onClick={() => (one ? sent(() => chooseCard(cyfr, card, draft, index)) : setDraft(pick(draft, card, index)))}
          >
            {label}
          </button>
        ))}
        <input
          aria-label="Your answer in words"
          placeholder={card.choices.length === 0 ? "Your answer" : one ? "Or say it in words" : "Words to add, if you like"}
          value={draft.words}
          readOnly={sending}
          onChange={(event) => setDraft({ ...draft, words: boundWords(event.target.value) })}
          onKeyDown={(event) => {
            if (event.key === "Enter") send();
          }}
        />
        {(!one || card.choices.length === 0 || draft.words.trim() !== "" || sending) && (
          <button type="button" className="btn primary" aria-disabled={sending} onClick={send}>
            {sending ? "Sending…" : "Send"}
          </button>
        )}
      </div>
      {!open && <Acts card={card} setEdits={setEdits} say={say} />}
      {said !== null && <p className="reason bad">{said}</p>}
    </article>
  );
}

// What waits for the person elsewhere than on a card here: its name, what
// it is and for how long. CYFR itself presents it; the page only says it.
function AskRow({ ask }: { ask: Ask }) {
  const meta = [ask.word, ask.age && `waiting ${ask.age}`].filter(Boolean);
  return (
    <div className="askrow">
      <span className="title">{ask.label || "Something waits for you"}</span>
      <span className="meta tabular">{meta.join(" · ")}</span>
    </div>
  );
}

// Today on one time line ending now: the cards, each a mark where it was
// made and where it finished, and a lane per member with their jobs.
function DayLine({ day }: { day: Day }) {
  return (
    <div className="lanes">
      {day.marks.length > 0 && (
        <div className="lane">
          <span className="who">Cards</span>
          <div className="track marks" role="img" aria-label={`Cards: ${day.said}`}>
            {day.marks.map((mark, index) => (
              <i key={index} className={mark.count > 1 ? `mark-${mark.kind} many` : `mark-${mark.kind}`} style={{ left: `${mark.left}%` }} title={mark.said}>
                {mark.count > 1 && mark.count}
              </i>
            ))}
          </div>
        </div>
      )}
      {day.lanes.map((lane) => (
        <div key={lane.name} className="lane">
          <span className="who" title={lane.name}>
            {lane.name}
          </span>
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
          {day.ticks.map((tick, index) => (
            <span key={index}>{tick}</span>
          ))}
        </div>
      </div>
      {day.marks.length > 0 && (
        <p className="key" aria-hidden="true">
          <i className="mark-made" /> made <i className="mark-done" /> finished
        </p>
      )}
    </div>
  );
}

// The open Edits the page holds, handed down to the rows it draws.
interface EditsHeld {
  edits: Edits;
  setEdits: (change: (edits: Edits) => Edits) => void;
}

// Edit and Dismiss, the acts every open card offers.
function Acts({ card, setEdits, say }: { card: CardView; setEdits: EditsHeld["setEdits"]; say: (text: string | null) => void }) {
  return (
    <span className="acts">
      <button type="button" className="btn" title="Change its title and text" onClick={() => setEdits((all) => beginEdit(all, card))}>
        Edit
      </button>
      <button type="button" className="btn" onClick={() => dismissCard(cyfr, card).then(say)}>
        {card.dismiss}
      </button>
    </span>
  );
}

// An open card's Edit: its title and text to change in place. Once the
// card changed after Edit opened, it is drawn above the words as it now
// stands, with why; Save is offered only while the card drawn is the one a
// Save would replace, sends what changed and closes the Edit, and one not
// taken stays open on the person's words.
function EditForm({ card, open, setEdits, say }: { card: CardView; open: Editing; setEdits: EditsHeld["setEdits"]; say: (text: string | null) => void }) {
  const now = standing(open.edit, card);
  const note = editNote(open.edit, card);
  const write = (values: { title: string; text: string }) => setEdits((all) => keepWords(all, open.edit, values));
  const close = () => setEdits((all) => endEdit(all, open.edit));
  // A Save's sending is its Edit's (`edit.sent`): a new map draws it again.
  const redraw = () => setEdits((all) => new Map(all));
  const saved = (reason: string | null | undefined) => {
    if (reason === undefined) return;
    if (reason === null) close();
    say(reason);
  };
  return (
    <div className="edit">
      {now && (
        <p className="now">
          Now on the card: <b>{now.title}</b>
          {now.text && ` · ${now.text}`}
        </p>
      )}
      <input aria-label="Title" value={open.values.title} onChange={(event) => write({ ...open.values, title: event.target.value })} />
      <textarea aria-label="Text" rows={3} value={open.values.text} onChange={(event) => write({ ...open.values, text: event.target.value })} />
      {note && <p className="reason">{note}</p>}
      <div className="acts">
        {saveable(open.edit, card) && (
          <button type="button" className="btn primary" onClick={() => saveEdit(cyfr, open.edit, open.values, redraw).then(saved)}>
            Save
          </button>
        )}
        <button type="button" className="btn" onClick={close}>
          Cancel
        </button>
      </div>
    </div>
  );
}

// An Edit whose card is no longer open: the person's words, to copy, and
// why there is no Save; Close lets them go.
function LeftEdit({ open, close }: { open: Editing; close: () => void }) {
  return (
    <section className="sec left" aria-label={`Your edit of ${open.edit.read.title}`}>
      <div className="edit">
        <p className="now">
          Your edit of <b>{open.edit.read.title}</b>
        </p>
        <input aria-label="Title" readOnly value={open.values.title} />
        <textarea aria-label="Text" rows={3} readOnly value={open.values.text} />
        <p className="reason">{GONE}</p>
        <div className="acts">
          <button type="button" className="btn" onClick={close}>
            Close
          </button>
        </div>
      </div>
    </section>
  );
}

// An open card: its title and how it stands, what holds it and what was
// answered, who is on it and since when, how long it has been open, and
// Edit and Dismiss.
function OpenRow({
  card,
  hues,
  said,
  say,
  edits,
  setEdits,
}: {
  card: CardView;
  hues: Record<string, number>;
  said: string | null;
  say: (text: string | null) => void;
} & EditsHeld) {
  const picked = card.choices.filter((choice) => choice.picked).map((choice) => choice.label);
  const answer = [...picked.map((label) => `✓ ${label}`), card.words && `“${card.words}”`].filter(Boolean);
  const under = [WORDS[card.kind], card.within && `in ${card.within}`, ...answer].filter(Boolean);
  const open = edits.get(card.id) ?? null;
  if (open) {
    return (
      <div className="r open editing" data-card={card.id}>
        <EditForm card={card} open={open} setEdits={setEdits} say={say} />
        {said !== null && <p className="reason bad">{said}</p>}
      </div>
    );
  }
  return (
    <div className="r open" data-card={card.id}>
      <span className="t">
        <span className="title" title={card.title}>
          {card.title}
        </span>
        {card.mark && <span className="mark">{card.mark}</span>}
        {under.length > 0 && <span className="meta">{under.join(" · ")}</span>}
      </span>
      <span className="m work">
        {card.workers.length > 0 && (
          <>
            <Pip hue={hues[card.workers[0]]} />
            {card.workers.join(", ")}
            {card.since && `, since ${card.since}`}
          </>
        )}
      </span>
      <span className="num tabular" title={card.made && `Made ${card.made}`}>
        {card.age && `for ${card.age}`}
      </span>
      <Acts card={card} setEdits={setEdits} say={say} />
      {said !== null && <p className="reason bad">{said}</p>}
    </div>
  );
}

// The word a row says for a card's kind, where its title alone does not: a
// task is the plain case and says none.
const WORDS: Record<string, string> = { note: "Note", question: "Question", group: "Group" };

// Finished cards folded into one line, "Finished today · n" and their
// titles, which Show opens and Hide folds again; the count holds those the
// stream did not send, said once it is open, or at once when none was sent
// to show.
function Finished({ label, cards, count, hues }: { label: string; cards: CardView[]; count: number; hues: Record<string, number> }) {
  const [shown, setShown] = useState(false);
  const more = count - cards.reduce((sum, card) => sum + 1 + insideCount(card), 0);
  return (
    <div className="finished" aria-label={label}>
      <div className="fold">
        <h2 className="sh">
          {label} <b className="tabular">{count}</b>
        </h2>
        <span className="titles">{cards.map((card) => card.title).join(", ")}</span>
        {cards.length > 0 && (
          <button type="button" className="btn" aria-expanded={shown} onClick={() => setShown(!shown)}>
            {shown ? "Hide" : "Show"}
          </button>
        )}
      </div>
      {shown && cards.map((card) => <DoneRows key={card.id} card={card} hues={hues} nested={false} />)}
      {more > 0 && (shown || cards.length === 0) && <p className="more">{more} more finished</p>}
    </div>
  );
}

function insideCount(card: CardView): number {
  return card.inside.reduce((sum, inner) => sum + 1 + insideCount(inner), 0);
}

// A finished card's row: its title, what held it, who finished it and
// when; and under it the finished cards inside it.
function DoneRows({ card, hues, nested }: { card: CardView; hues: Record<string, number>; nested: boolean }) {
  const by = card.by === "Aqua" ? null : card.by;
  return (
    <>
      <div className="r done">
        <span className={nested ? "t ins" : "t"}>
          <span className="title" title={card.title}>
            {card.title}
          </span>
          {card.mark && <span className="mark">{card.mark}</span>}
          {card.within && !nested && <span className="meta">in {card.within}</span>}
        </span>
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

// A member's colour.
function Pip({ hue }: { hue: number | undefined }) {
  return <i className={`pip hue-${hue ?? 0}`} />;
}
