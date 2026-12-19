import { useEffect, useRef, useState, type PointerEvent as ReactPointerEvent } from "react";
import {
  COLUMNS,
  DONE_REFUSED,
  EMPTY,
  GONE,
  STAYS,
  SAID_MS,
  answerCard,
  askAqua,
  asksAqua,
  beginEdit,
  board,
  boundWords,
  chooseCard,
  deliveryNote,
  dismissCard,
  draftOf,
  dropped,
  editNote,
  emptyWords,
  endEdit,
  keepDraft,
  redraft,
  keepWords,
  leftEdits,
  linkWords,
  moveCard,
  openLink,
  paramsKey,
  pick,
  prose,
  saveEdit,
  saveable,
  showFile,
  standing,
  start,
  type CardView,
  type Column,
  type Draft,
  type Editing,
  type Edits,
  type JobView,
  type Missed,
  type Moving,
} from "./model";

// How far a pointer goes, in CSS pixels, before a press on a card becomes
// a drag.
const DRAG_PX = 6;

// The kinds of card whose name tells something on the card; a task, the
// plain card of a board, says none.
const KIND_WORDS: Record<string, string> = { question: "Question", note: "Note", group: "Group" };

// Where a card dragged with the pointer is: how far it has gone from where
// it was pressed, and the column under the pointer it would move to, or
// Done, which refuses it; null over its own column or between columns.
interface Drag {
  card: string;
  x: number;
  y: number;
  over: Column | "done" | null;
}

// What a press's answer said, and on which card.
interface Said {
  card: string;
  text: string;
}

// The card whose Move press is to keep the keyboard's focus once the card
// is drawn in its new column.
let refocus: string | null = null;

export default function Kanban() {
  const [state, setState] = useState(EMPTY);
  const [moving, setMoving] = useState<Map<string, Moving>>(() => new Map());
  const [drag, setDrag] = useState<Drag | null>(null);
  const [said, setSaid] = useState<Said | null>(null);
  // The open Edits, by card, held here above the cards (`Edits`).
  const [edits, setEdits] = useState<Edits>(() => new Map());
  const columns = useRef(new Map<string, HTMLElement>());
  const quiet = useRef<ReturnType<typeof setTimeout> | null>(null);

  useEffect(() => start(cyfr, setState), []);

  // A move stands once the card's params read otherwise than it was moved
  // from: the stream showed the move, or another change came.
  useEffect(() => {
    const stood = [...moving].filter(([id, move]) => {
      const card = state.cards.get(id);
      return !card || paramsKey(card.params) !== move.from;
    });
    if (stood.length === 0) return;
    setMoving((now) => {
      const next = new Map(now);
      for (const [id] of stood) next.delete(id);
      return next;
    });
  }, [state, moving]);

  // A press's answer is said on its card for SAID_MS; null says nothing.
  const say = (card: string, text: string | null) => {
    if (text === null) return;
    if (quiet.current !== null) clearTimeout(quiet.current);
    setSaid({ card, text });
    quiet.current = setTimeout(() => setSaid(null), SAID_MS);
  };

  const view = board(state, moving);

  const move = (card: CardView, column: Column) => {
    if (!card.movable || card.column === column) return;
    setMoving((now) => new Map(now).set(card.id, { column, from: paramsKey(card.params) }));
    moveCard(cyfr, card, column).then((text) => {
      if (text === null) return;
      setMoving((now) => {
        const next = new Map(now);
        next.delete(card.id);
        return next;
      });
      say(card.id, text);
    });
  };

  // The column under a point of the page, Done among them, or null.
  const under = (x: number, y: number): Column | "done" | null => {
    for (const [id, el] of columns.current) {
      const box = el.getBoundingClientRect();
      if (x >= box.left && x <= box.right && y >= box.top && y <= box.bottom) return id as Column | "done";
    }
    return null;
  };

  // A press on a card with the pointer: the mouse's or a pen's anywhere but
  // its fields and presses, a finger's on its Move only, so a finger
  // elsewhere scrolls the page. Past DRAG_PX it drags the card; let go over
  // a column, it moves there, over Done it says why not. Escape lets it go
  // where it was.
  const press = (card: CardView, event: ReactPointerEvent<HTMLElement>) => {
    if (!card.movable || event.button !== 0) return;
    const target = event.target as HTMLElement;
    const onMove = target.closest(".move") !== null;
    if (!onMove && (event.pointerType === "touch" || target.closest("button, input, textarea, a"))) return;
    const el = event.currentTarget;
    const pointer = event.pointerId;
    // Page coordinates, so a card lifted while the page scrolls stays
    // under the pointer.
    const from = { x: event.pageX, y: event.pageY };
    let active = false;
    const follow = (e: PointerEvent) => {
      if (e.pointerId !== pointer) return;
      const x = e.pageX - from.x;
      const y = e.pageY - from.y;
      if (!active && Math.hypot(x, y) < DRAG_PX) return;
      if (!active) {
        active = true;
        el.setPointerCapture?.(pointer);
        window.getSelection()?.removeAllRanges();
      }
      const at = under(e.clientX, e.clientY);
      setDrag({ card: card.id, x, y, over: dropped(card, at) ? at : null });
    };
    // The click a drag ends in presses nothing, Move's included.
    const swallow = (c: MouseEvent) => {
      c.stopPropagation();
      c.preventDefault();
    };
    const end = (e: PointerEvent, cancelled: boolean) => {
      if (e.pointerId !== pointer) return;
      stop();
      if (!active) return;
      window.addEventListener("click", swallow, true);
      setTimeout(() => window.removeEventListener("click", swallow, true), 0);
      setDrag(null);
      if (cancelled) return;
      const outcome = dropped(card, under(e.clientX, e.clientY));
      if (outcome && "column" in outcome) move(card, outcome.column);
      else if (outcome) say(card.id, outcome.said);
    };
    const up = (e: PointerEvent) => end(e, false);
    const cancel = (e: PointerEvent) => end(e, true);
    const escape = (e: KeyboardEvent) => {
      if (e.key !== "Escape") return;
      stop();
      setDrag(null);
    };
    const stop = () => {
      window.removeEventListener("pointermove", follow);
      window.removeEventListener("pointerup", up);
      window.removeEventListener("pointercancel", cancel);
      window.removeEventListener("keydown", escape);
    };
    window.addEventListener("pointermove", follow);
    window.addEventListener("pointerup", up);
    window.addEventListener("pointercancel", cancel);
    window.addEventListener("keydown", escape);
  };

  const note = deliveryNote(state);
  const gone = leftEdits(
    edits,
    view.columns.flatMap((column) => column.cards.map((card) => card.id)),
  );
  const empty = state.told && view.columns.every((c) => c.cards.length === 0) && view.done.length === 0 && view.finished === 0;
  const keep = (id: string) => (el: HTMLElement | null) => {
    if (el) columns.current.set(id, el);
    else columns.current.delete(id);
  };

  return (
    <main className={drag ? "dragging" : undefined}>
      <header className="heading">
        <h1>{view.title}</h1>
        {state.told && !empty && (
          <p className="tabular">
            {view.openCount} open · {view.finished} finished
          </p>
        )}
      </header>
      {note && <p className="note">{note}</p>}
      {state.refusal && <p className="refusal">{state.refusal}</p>}
      {gone.map((open) => (
        <LeftEdit key={open.edit.card} open={open} close={() => setEdits((now) => endEdit(now, open.edit))} />
      ))}
      {empty ? (
        <div className="empty">
          <p>{emptyWords(state.thread)}</p>
          {asksAqua(state.thread) && (
            <button type="button" className="chip action" onClick={() => askAqua(cyfr)}>
              Ask Aqua
            </button>
          )}
        </div>
      ) : (
        <div className="board">
          {view.columns.map((column) => (
            <section
              key={column.id}
              ref={keep(column.id)}
              className={drag && drag.over === column.id ? "column over" : "column"}
              aria-label={column.label}
            >
              <h2>
                {column.label} <b className="tabular">{column.cards.length}</b>
                {drag && drag.over === column.id && <span className="aside drop">Drop here</span>}
              </h2>
              {column.cards.map((card) => (
                <CardItem
                  key={card.id}
                  card={card}
                  open={edits.get(card.id) ?? null}
                  setEdits={setEdits}
                  drag={drag && drag.card === card.id ? drag : null}
                  said={said && said.card === card.id ? said.text : null}
                  say={(text) => say(card.id, text)}
                  press={press}
                  move={move}
                />
              ))}
              {column.id === "new" && view.openMore > 0 && <p className="more">{view.openMore} more open</p>}
            </section>
          ))}
          <section
            ref={keep("done")}
            className={drag && drag.over === "done" ? "column done refuse" : "column done"}
            aria-label="Done"
          >
            <h2>
              Done <b className="tabular">{view.finished}</b>
            </h2>
            {drag && drag.over === "done" && <p className="slot">{DONE_REFUSED}</p>}
            {state.told && <Finished cards={view.done} count={view.finished} more={view.closedMore} />}
          </section>
        </div>
      )}
    </main>
  );
}

// An open card in its column: what it says, who is on it, its answer form
// or its answer, its files, and Move, Edit and Dismiss. Move drags it with
// the pointer, and pressed, by a tap or a key, offers the other columns.
function CardItem({
  card,
  open,
  setEdits,
  drag,
  said,
  say,
  press,
  move,
}: {
  card: CardView;
  open: Editing | null;
  setEdits: (change: (edits: Edits) => Edits) => void;
  drag: Drag | null;
  said: string | null;
  say: (text: string | null) => void;
  press: (card: CardView, event: ReactPointerEvent<HTMLElement>) => void;
  move: (card: CardView, column: Column) => void;
}) {
  const now = open && standing(open.edit, card);
  const [choosing, setChoosing] = useState(false);
  const moveButton = useRef<HTMLButtonElement>(null);
  const firstChoice = useRef<HTMLButtonElement>(null);

  useEffect(() => {
    if (refocus !== card.id) return;
    refocus = null;
    moveButton.current?.focus();
  }, [card.id]);

  // The row of columns, once opened, holds the focus on its first column.
  useEffect(() => {
    if (choosing) firstChoice.current?.focus();
  }, [choosing]);

  const classes = ["item", card.kind && `kind-${card.kind}`, card.waits && "waits", drag && "lifted"];
  const begin = () => setEdits((edits) => beginEdit(edits, card));
  const write = (values: { title: string; text: string }) => open && setEdits((edits) => keepWords(edits, open.edit, values));
  // Closes this Edit wherever its card is drawn by then.
  const close = () => open && setEdits((edits) => endEdit(edits, open.edit));
  // A Save's sending is its Edit's (`edit.sent`): a new map draws it again.
  const redraw = () => setEdits((edits) => new Map(edits));
  // A Save that stands closes Edit; one refused keeps the person's words in
  // it, to be saved again or cancelled.
  const saved = (reason: string | null | undefined) => {
    if (reason === undefined) return;
    if (reason === null) close();
    say(reason);
  };
  const choose = (column: Column) => {
    setChoosing(false);
    refocus = card.id;
    move(card, column);
  };
  return (
    <article
      className={classes.filter(Boolean).join(" ")}
      style={drag ? { transform: `translate(${drag.x}px, ${drag.y}px) rotate(1.5deg)` } : undefined}
      onPointerDown={(event) => press(card, event)}
    >
      <Meta card={card} />
      {open ? (
        <div className="edit">
          {now && (
            <p className="muted">
              Now on the card: <b>{now.title}</b>
              {now.text && ` · ${now.text}`}
            </p>
          )}
          <input aria-label="Title" value={open.values.title} onChange={(event) => write({ ...open.values, title: event.target.value })} />
          <textarea
            aria-label="Text"
            rows={3}
            value={open.values.text}
            onChange={(event) => write({ ...open.values, text: event.target.value })}
          />
          {editNote(open.edit, card) && <p className="reason">{editNote(open.edit, card)}</p>}
          <div className="acts">
            {saveable(open.edit, card) && (
              <button type="button" className="chip action" onClick={() => saveEdit(cyfr, open.edit, open.values, redraw).then(saved)}>
                Save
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
      <Jobs jobs={card.jobs} more={card.jobsMore} />
      {card.question ? <AnswerForm key={card.form} card={card} say={say} /> : <Answer card={card} />}
      <Files card={card} />
      <footer className="acts">
        {!card.movable && <span className="muted">{STAYS}</span>}
        {card.movable && (
          <button
            ref={moveButton}
            type="button"
            className="chip move"
            aria-expanded={choosing}
            title="Drag to another column, or press to choose one"
            onClick={() => setChoosing(!choosing)}
          >
            Move
          </button>
        )}
        {!open && (
          <button type="button" className="chip" title="Change its title and text" onClick={begin}>
            Edit
          </button>
        )}
        <button type="button" className="chip" onClick={() => dismissCard(cyfr, card).then(say)}>
          {card.dismiss}
        </button>
        {said !== null && <span className="reason bad">{said}</span>}
      </footer>
      {choosing && (
        <div
          className="chips choose"
          role="group"
          aria-label="Move to"
          onKeyDown={(event) => {
            if (event.key !== "Escape") return;
            setChoosing(false);
            moveButton.current?.focus();
          }}
        >
          <span className="label">Move to</span>
          {COLUMNS.filter(({ id }) => id !== card.column).map(({ id, label }, index) => (
            <button key={id} ref={index === 0 ? firstChoice : undefined} type="button" className="chip action" onClick={() => choose(id)}>
              {label}
            </button>
          ))}
        </div>
      )}
    </article>
  );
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
// open it at the card's revision drawn; what came of a press that opened
// nothing is said after the text, read against the card as drawn now.
function Prose({ card }: { card: CardView }) {
  const [missed, setMissed] = useState<Missed | null>(null);
  return (
    <p className="text">
      {prose(card.text, cyfr.links(card.text)).map((piece, index) =>
        "link" in piece ? (
          <button key={index} type="button" className="link" onClick={() => openLink(cyfr, card, piece.link).then(setMissed)}>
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

// Who is on a card: each job's member, how it stands and its times.
function Jobs({ jobs, more }: { jobs: JobView[]; more: number }) {
  if (jobs.length === 0) return null;
  return (
    <ul className="jobs">
      {jobs.map((job) => (
        <li key={job.id}>
          <b>{job.member}</b> <span className="muted">{job.status}</span>{" "}
          <span className="muted tabular">
            {job.asked}
            {job.ended && ` – ${job.ended}`}
          </span>
        </li>
      ))}
      {more > 0 && <li className="muted">{more} more</li>}
    </ul>
  );
}

// A card's files, each shown by a press on its name.
function Files({ card }: { card: CardView }) {
  if (card.files.length === 0) return null;
  return (
    <ul className="files">
      {card.files.map((file) => (
        <li key={file.id}>
          <button type="button" className="link" title={`Open ${file.name}`} onClick={() => showFile(cyfr, file)}>
            {file.name}
          </button>
        </li>
      ))}
      {card.filesMore > 0 && <li className="muted">{card.filesMore} more</li>}
    </ul>
  );
}

// Done's finished cards folded into one line, "Finished · n" and their
// titles, which Show opens and Hide folds again; `more` counts those the
// stream did not send, said once it is open, or at once when none was
// sent to show.
function Finished({ cards, count, more }: { cards: CardView[]; count: number; more: number }) {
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
        <div className="closed">
          {cards.map((card) => (
            <ClosedItem key={card.id} card={card} />
          ))}
        </div>
      )}
      {more > 0 && (shown || cards.length === 0) && <p className="more">{more} more finished</p>}
    </div>
  );
}

// A finished card in Done: what holds it, unless it is drawn inside that
// card, what it says, how it ended and when, its answer and its files, and
// the finished cards inside it. It takes no act: a card's mark is Aqua's.
function ClosedItem({ card, nested = false }: { card: CardView; nested?: boolean }) {
  return (
    <article className={["item", "closed", card.kind && `kind-${card.kind}`].filter(Boolean).join(" ")}>
      {((card.within && !nested) || card.closedAt) && (
        <div className="meta">
          {card.within && !nested && <span className="within">in {card.within}</span>}
          {card.closedAt && <span className="tabular when">{card.closedAt}</span>}
        </div>
      )}
      <header>
        <span className="title">{card.title}</span>
        {card.mark && <span className="mark">{card.mark}</span>}
        {card.count && <span className="muted tabular">{card.count}</span>}
      </header>
      {card.text && <Prose card={card} />}
      <Answer card={card} />
      <Files card={card} />
      {card.inside.length > 0 && (
        <div className="inside">
          {card.inside.map((inner) => (
            <ClosedItem key={inner.id} card={inner} nested />
          ))}
        </div>
      )}
    </article>
  );
}

// What a card says of itself above its title: its kind where the kind
// tells something, and the card it stands inside. A card with neither has
// no such line.
function Meta({ card }: { card: CardView }) {
  const kind = KIND_WORDS[card.kind];
  if (!kind && !card.within) return null;
  return (
    <div className="meta">
      {kind && <span>{kind}</span>}
      {card.within && <span className="within">in {card.within}</span>}
    </div>
  );
}

// What a card was answered: its choices, each one picked filled and
// ticked and the others dim, and the words, quoted. A card with no answer
// draws nothing.
function Answer({ card }: { card: CardView }) {
  if (!card.choices.some((choice) => choice.picked) && !card.words) return null;
  return (
    <div className="chips answered" aria-label="Answered">
      {card.choices.map(({ label, picked }, index) => (
        <span key={index} className={picked ? "chip picked" : "chip"}>
          {picked && "✓ "}
          {label}
        </span>
      ))}
      {card.words && <q className="answer">{card.words}</q>}
    </div>
  );
}

// A waiting card's answer form. On a card that asks one, a press on a
// choice answers with it at once, beside the words the box holds; on one
// that asks many, the choices are picked and Send answers; words alone go
// by Send. While an answer is on its way the form says so and takes no
// second press; a refused one is said on the card, and the form takes the
// next.
function AnswerForm({ card, say }: { card: CardView; say: (text: string | null) => void }) {
  const [draft, setShown] = useState<Draft>(() => draftOf(card));
  const [sending, setSending] = useState(false);
  // While an answer is on its way the draft held stays (`redraft`).
  const setDraft = (next: Draft) => setShown((held) => keepDraft(card, redraft(held, next, sending)));
  const send = (answer: () => Promise<string | null>) => {
    if (sending) return;
    setSending(true);
    answer().then((said) => {
      // An answer that stands stays "Sending…" until the card is drawn answered.
      if (said !== null) setSending(false);
      say(said);
    });
  };
  const one = card.asks === "one";
  return (
    <div className="answer-form" aria-busy={sending}>
      {card.choices.length > 0 && (
        <div className="chips">
          {card.choices.map(({ label }, index) => (
            <button
              key={index}
              type="button"
              aria-disabled={sending}
              aria-pressed={one ? undefined : draft.picked.includes(index)}
              className={draft.picked.includes(index) ? "chip action picked" : "chip action"}
              onClick={() => (one ? send(() => chooseCard(cyfr, card, draft, index)) : setDraft(pick(draft, index)))}
            >
              {label}
            </button>
          ))}
        </div>
      )}
      <textarea
        aria-label="Your answer in words"
        rows={card.choices.length > 0 ? 1 : 2}
        placeholder={card.choices.length === 0 ? "Your answer" : one ? "Or say it in words" : "Words to add, if you like"}
        value={draft.words}
        readOnly={sending}
        onChange={(event) => setDraft({ ...draft, words: boundWords(event.target.value) })}
      />
      {/* On a card that asks one, Send is for words alone, so it shows once
          there are some. It stays while it sends, so the focus a press by the
          keyboard left on it stays too; a choice's own send says so beside it. */}
      {!one || draft.words.trim() !== "" ? (
        <button type="button" className="chip action" aria-disabled={sending} onClick={() => send(() => answerCard(cyfr, card, draft))}>
          {sending ? "Sending…" : "Send"}
        </button>
      ) : (
        sending && <span className="muted">Sending…</span>
      )}
    </div>
  );
}
