import { useEffect, useLayoutEffect, useRef, useState, type CSSProperties, type ReactNode } from "react";
import {
  CAPYBARA,
  CREW,
  EMPTY,
  GONE,
  LABEL,
  LOOKS,
  SAID_MS,
  answerCard,
  askAqua,
  asksAqua,
  beginEdit,
  chooseCard,
  boundWords,
  deliveryNote,
  dismissCard,
  draftOf,
  editNote,
  emptyWords,
  endEdit,
  keepDraft,
  redraft,
  keepWords,
  layout,
  leftEdits,
  linkWords,
  memberLabel,
  openLink,
  pick,
  prose,
  saveEdit,
  saveable,
  standing,
  start,
  streetTop,
  village,
  type CardView,
  type Draft,
  type Editing,
  type Edits,
  type Member,
  type Missed,
  type Scene,
  type Spot,
  type Thing,
} from "./model";
import { COAT, HUES, ROLES, paint, type Role } from "./paint";

// How often the page draws its times again: how long a member has been at
// work and how long ago a card finished.
const TICK_MS = 30_000;
// How often the fire, the smoke and the hammers move.
const FRAME_MS = 600;
// The widest a card opened over the village stands, and the least it
// keeps from the window's edges.
const POP_WIDTH = 320;
const EDGE = 8;

// Each role's colour as it stands now, under the scheme in force: read
// through an element coloured by the role, since a custom property's own
// value is its unresolved `light-dark()`.
type Ink = Record<Role, string>;

function readInk(): Ink {
  const probe = document.createElement("i");
  probe.hidden = true;
  document.body.append(probe);
  const ink = {} as Ink;
  for (const role of ROLES) {
    probe.style.color = `var(--v-${role})`;
    ink[role] = getComputedStyle(probe).color;
  }
  probe.remove();
  return ink;
}

// What is opened over the village: a thing's card, or a member who stands
// by the fire.
type Opened = { thing: string } | { member: string };

export default function Village() {
  const [state, setState] = useState(EMPTY);
  const [now, setNow] = useState(() => Date.now());
  const [width, setWidth] = useState(() => document.documentElement.clientWidth);
  const [heading, setHeading] = useState({ width: 0, height: 0 });
  const [room, setRoom] = useState(() => ({ height: window.innerHeight, foot: 0 }));
  const [ink, setInk] = useState(readInk);
  const [opened, setOpened] = useState<Opened | null>(null);
  const [said, setSaid] = useState<{ card: string; text: string } | null>(null);
  // The open Edits, by card, held here above the things (`Edits`).
  const [edits, setEdits] = useState<Edits>(() => new Map());
  const quiet = useRef<ReturnType<typeof setTimeout> | null>(null);
  const nextWait = useRef(0);
  const sceneBox = useRef<HTMLDivElement>(null);
  const headingBox = useRef<HTMLElement>(null);
  const stripBox = useRef<HTMLElement>(null);
  const title = useRef<HTMLHeadingElement>(null);
  const art = useRef<HTMLCanvasElement>(null);

  useEffect(() => start(cyfr, setState), []);
  useEffect(() => {
    const timer = setInterval(() => setNow(Date.now()), TICK_MS);
    return () => clearInterval(timer);
  }, []);
  // The scene is painted again when the scheme turns: the system's, or the
  // `color-scheme` CYFR sets on the root for the person's choice.
  useEffect(() => {
    const again = () => setInk(readInk());
    const scheme = window.matchMedia("(prefers-color-scheme: light)");
    scheme.addEventListener("change", again);
    const root = new MutationObserver(again);
    root.observe(document.documentElement, { attributes: true, attributeFilter: ["style", "class"] });
    return () => {
      scheme.removeEventListener("change", again);
      root.disconnect();
    };
  }, []);
  // The village takes the width and the height it is given: the sky holds
  // the heading, and the ground the strip.
  useLayoutEffect(() => {
    const box = sceneBox.current;
    const head = headingBox.current;
    const strip = stripBox.current;
    if (!box || !head || !strip) return;
    const measure = () => {
      setWidth(box.clientWidth);
      setHeading((held) => {
        const next = { width: head.offsetLeft + head.offsetWidth, height: head.offsetTop + head.offsetHeight };
        return next.width === held.width && next.height === held.height ? held : next;
      });
      setRoom((held) => {
        const next = { height: window.innerHeight, foot: strip.offsetHeight };
        return next.height === held.height && next.foot === held.foot ? held : next;
      });
    };
    measure();
    const watcher = new ResizeObserver(measure);
    watcher.observe(box);
    watcher.observe(head);
    watcher.observe(strip);
    window.addEventListener("resize", measure);
    return () => {
      watcher.disconnect();
      window.removeEventListener("resize", measure);
    };
  }, []);

  const view = village(state, Math.max(now, Date.now()));
  const scene = layout(view, width, heading.height, { ...room, heading: heading.width });
  const S = scene.scale;
  const left = Math.max(0, Math.floor((width - scene.width * S) / 2));
  const hues = new Map(view.crew.map((member) => [member.name, member.hue]));
  const builder = new Map(view.things.flatMap((thing) => [thing.card, ...thing.inside]).map((card) => [card.id, card.by]));

  // Painted at its own pixels and drawn `S` times larger; the fire, the
  // smoke and the hammers move unless the person asks for less motion.
  useEffect(() => {
    const canvas = art.current;
    const pen = canvas?.getContext("2d");
    if (!canvas || !pen) return;
    canvas.width = scene.width;
    canvas.height = scene.height;
    const hueOf = (card: string) => hues.get(builder.get(card) ?? "") ?? null;
    let frame = 0;
    const draw = () => paint((x, y, w, h, role) => {
      pen.fillStyle = ink[role];
      pen.fillRect(Math.round(x), Math.round(y), w, h);
    }, scene, frame, hueOf);
    draw();
    const still = window.matchMedia("(prefers-reduced-motion: reduce)");
    let timer: ReturnType<typeof setInterval> | null = null;
    const motion = () => {
      if (timer !== null) clearInterval(timer);
      timer = still.matches ? null : setInterval(() => {
        frame ^= 1;
        draw();
      }, FRAME_MS);
    };
    motion();
    still.addEventListener("change", motion);
    return () => {
      if (timer !== null) clearInterval(timer);
      still.removeEventListener("change", motion);
    };
  });

  // A press's answer is said on its card for SAID_MS; null says nothing.
  const say = (card: string, words: string | null) => {
    if (words === null) return;
    if (quiet.current !== null) clearTimeout(quiet.current);
    setSaid({ card, text: words });
    quiet.current = setTimeout(() => setSaid(null), SAID_MS);
  };

  // Every button over the village in the order they stand: each thing's
  // members, the thing, then those by the fire.
  const order = [
    ...scene.things.flatMap((placed) => [...placed.crew.map(({ member }) => `member:${member.name}`), `thing:${placed.thing.card.id}`]),
    ...scene.camps.flatMap((camp) => camp.crew.map(({ member }) => `member:${member.name}`)),
  ];
  // The focus moves with the act that closes a card, never a frame later
  // from the page's top.
  const focusOn = (key: string | null) => {
    const button = key ? sceneBox.current?.querySelector<HTMLElement>(`[data-key="${CSS.escape(key)}"]`) : null;
    (button ?? title.current)?.focus();
  };
  const close = (refocus: string | null) => {
    setOpened(null);
    focusOn(refocus);
  };
  // After a card leaves the village, the focus goes to what stood after it,
  // or before it when it stood last.
  const after = (key: string) => {
    const index = order.indexOf(key);
    return order[index + 1] ?? order[index - 1] ?? null;
  };

  // "N wait for you" pressed opens the first question that waits, where it
  // is answered; the next press the next one.
  const waiting = scene.things.filter(({ thing }) => thing.card.stands === "open" && thing.card.waits).map(({ thing }) => thing.card.id);
  const toWaiting = () => {
    if (waiting.length === 0) return;
    const card = waiting[nextWait.current % waiting.length];
    nextWait.current += 1;
    sceneBox.current?.querySelector<HTMLElement>(`[data-key="${CSS.escape(`thing:${card}`)}"]`)?.scrollIntoView({ block: "center" });
    setOpened({ thing: card });
  };
  const waitWords = `${view.waits === 1 ? "waits" : "wait"} for you`;

  // Closed by a press anywhere outside what is open.
  useEffect(() => {
    if (!opened) return;
    const away = (event: PointerEvent) => {
      const target = event.target as HTMLElement | null;
      if (target?.closest(".pop, .thing, .who")) return;
      setOpened(null);
    };
    document.addEventListener("pointerdown", away);
    return () => document.removeEventListener("pointerdown", away);
  }, [opened]);

  const empty = state.told && view.things.length === 0;
  const gone = leftEdits(
    edits,
    view.things.filter((thing) => thing.card.stands === "open").map((thing) => thing.card.id),
  );
  const note = deliveryNote(state);
  const top = (row: number) => streetTop(scene, row);
  const huts = view.things.some((thing) => thing.look === "hut");

  return (
    <main className="village">
      <div
        className="scene"
        ref={sceneBox}
        style={{ height: `max(100vh, ${scene.height * S}px)`, background: `linear-gradient(var(--v-sky-1) 0 ${scene.sky * S}px, var(--v-grass) ${scene.sky * S}px)` }}
      >
        <canvas ref={art} className="art" aria-hidden="true" style={{ left, width: scene.width * S, height: scene.height * S }} />
        <header className="hud" ref={headingBox}>
          <h1 ref={title} tabIndex={-1}>
            {view.title}
          </h1>
          {state.told && (view.sub || view.waits > 0) && (
            <p className="sub tabular">
              {view.sub}
              {view.waits > 0 && (
                <>
                  {view.sub && " · "}
                  <button type="button" className="go" onClick={toWaiting}>
                    {view.waits} {waitWords}
                  </button>
                </>
              )}
            </p>
          )}
          {view.unsent && <p className="note">{view.unsent}</p>}
          {empty && (
            <div className="none">
              <p>{emptyWords(state.thread)}</p>
              {asksAqua(state.thread) && (
                <button type="button" className="btn primary" onClick={() => askAqua(cyfr)}>
                  Ask Aqua
                </button>
              )}
            </div>
          )}
          {note && <p className="note">{note}</p>}
          {state.refusal && <p className="refusal">{state.refusal}</p>}
          {gone.map((open) => (
            <LeftEdit key={open.edit.card} open={open} close={() => setEdits((held) => endEdit(held, open.edit))} />
          ))}
        </header>
        <div className="layer" style={{ left }}>
          {scene.things.map((placed) => {
            const key = `thing:${placed.thing.card.id}`;
            const isOpen = opened !== null && "thing" in opened && opened.thing === placed.thing.card.id;
            return (
              <div key={key} className="slot">
                {placed.crew.map(({ member, at }) => (
                  <Who key={member.name} member={member} at={at} scene={scene} camp={false} open={() => setOpened({ thing: placed.thing.card.id })} />
                ))}
                <ThingButton thing={placed.thing} label={placed.label} at={placed.at} scene={scene} open={isOpen} press={() => setOpened(isOpen ? null : { thing: placed.thing.card.id })} />
                {placed.aqua && <AquaLabel at={placed.aqua} g={top(placed.aqua.row)} S={S} />}
                {isOpen && (
                  <Pop anchor={placed.at} top={top(placed.at.row) + LOOKS[placed.thing.look].top} bottom={top(placed.at.row) + LOOKS[placed.thing.look].label} scene={scene} width={width - left} label={placed.thing.card.title} close={() => close(key)}>
                    <CardBody
                      thing={placed.thing}
                      editing={edits.get(placed.thing.card.id) ?? null}
                      setEdits={setEdits}
                      hues={hues}
                      said={said && said.card === placed.thing.card.id ? said.text : null}
                      say={(words) => say(placed.thing.card.id, words)}
                      dismissed={() => close(after(key))}
                    />
                  </Pop>
                )}
              </div>
            );
          })}
          {scene.camps.map((camp, index) => (
            <div key={`camp-${index}`} className="slot">
              {camp.crew.map(({ member, at }) => {
                const key = `member:${member.name}`;
                const thing = member.state !== "free" && member.at ? scene.things.find((placed) => placed.thing.card.id === member.at) : undefined;
                const isOpen = opened !== null && "member" in opened && opened.member === member.name;
                return (
                  <div key={key} className="slot">
                    <Who member={member} at={at} scene={scene} camp open={() => setOpened(thing ? { thing: thing.thing.card.id } : isOpen ? null : { member: member.name })} />
                    {isOpen && (
                      <Pop anchor={at} top={top(at.row) + CREW.camp - 13 - LABEL.height / S} bottom={top(at.row) + CREW.camp} scene={scene} width={width - left} label={member.name} close={() => close(key)}>
                        <div className="m">
                          <span>Crew</span>
                        </div>
                        <div className="t">{member.name}</div>
                        <p>{memberLine(member)}</p>
                      </Pop>
                    )}
                  </div>
                );
              })}
              {camp.aqua && <AquaLabel at={camp.aqua} g={top(camp.aqua.row) + 4} S={S} />}
            </div>
          ))}
        </div>
      </div>
      <footer className="strip" ref={stripBox}>
        {view.builtToday > 0 && (
          <span className="tabular">
            <b>{view.builtToday}</b>built today
          </span>
        )}
        <span className="sp" />
        <span className="k">
          <i style={{ background: "var(--v-wall-0)" }} />
          House: a task
        </span>
        <span className="k">
          <i style={{ background: "var(--v-lamp-lit)" }} />
          Lamp: a question, lit once answered
        </span>
        <span className="k">
          <i style={{ background: "var(--v-paper)" }} />
          Board: a note
        </span>
        <span className="k">
          <i style={{ background: "var(--v-wood)" }} />
          Fence: a group
        </span>
        {huts && (
          <span className="k">
            <i style={{ background: "var(--v-roof-3)" }} />
            Hut: another card
          </span>
        )}
      </footer>
    </main>
  );
}

// A member's state in a line.
function memberLine(member: Member): string {
  if (member.state === "at_work") return `At work${member.on ? ` on ${member.on}` : ""}${member.since ? `, since ${member.since} · ${member.for}` : ""}`;
  if (member.state === "asked") return `Asked${member.on ? ` for ${member.on}` : ""}, not started`;
  return `Free${member.since ? ` since ${member.since}` : ""}`;
}

// A box in page pixels.
function box(x: number, y: number, width: number, height: number): CSSProperties {
  return { left: x, top: y, width, height };
}

// A thing's button: its drawing and its label, which a press opens.
function ThingButton({ thing, label, at, scene, open, press }: { thing: Thing; label: string; at: Spot; scene: Scene; open: boolean; press: () => void }) {
  const S = scene.scale;
  const g = streetTop(scene, at.row);
  const look = LOOKS[thing.look];
  // Below the first street a thing's button starts at its own street, so
  // it never covers the street above.
  const from = at.row === 0 ? look.top : Math.max(look.top, -2);
  const top = (g + from) * S;
  const bottom = (g + look.label) * S + LABEL.height;
  return (
    <button
      type="button"
      className={`thing ${thing.look}`}
      data-key={`thing:${thing.card.id}`}
      data-card={thing.card.id}
      aria-label={thing.said}
      aria-expanded={open}
      aria-haspopup="dialog"
      style={box(at.x * S, top, at.width * S, bottom - top)}
      onClick={press}
    >
      <span className={`lab ${thing.tone}`} style={{ top: (g + look.label) * S - top, maxWidth: at.width * S - 2 }}>
        {label}
      </span>
    </button>
  );
}

// A crew member's button, their name over their head: a press opens the
// card they are on, or says how they stand.
function Who({ member, at, scene, camp, open }: { member: Member; at: Spot; scene: Scene; camp: boolean; open: () => void }) {
  const S = scene.scale;
  const feet = streetTop(scene, at.row) + (camp ? CREW.camp : CREW.feet);
  const top = (feet - 13) * S - LABEL.height;
  return (
    <button type="button" className="who" data-key={`member:${member.name}`} aria-label={member.said} style={box(at.x * S, top, at.width * S, feet * S - top)} onClick={open}>
      <span className="lab" style={{ maxWidth: at.width * S - 2 }}>
        <i style={{ background: `var(--v-${HUES[member.hue % HUES.length].coat})` }} />
        {memberLabel(member, camp)}
      </span>
    </button>
  );
}

// Aqua's name under the capybara: what the picture shows, said by the
// heading's figures, so it is not read twice.
function AquaLabel({ at, g, S }: { at: Spot; g: number; S: number }) {
  return (
    <span className="lab aqua" aria-hidden="true" style={{ left: (at.x + at.width / 2) * S, top: (g + CAPYBARA.label) * S }}>
      <i style={{ background: `var(--v-${COAT})` }} />
      Aqua
    </span>
  );
}

// What is opened over the village, within the page: above what was
// pressed when the window shows room for it there, below when it shows
// room there, and brought into the window once placed and as it grows,
// its top first when it is taller. Escape or Close closes it; until then
// Tab keeps to it.
function Pop({
  anchor,
  top,
  bottom,
  scene,
  width,
  label,
  close,
  children,
}: {
  anchor: Spot;
  top: number;
  bottom: number;
  scene: Scene;
  width: number;
  label: string;
  close: () => void;
  children: ReactNode;
}) {
  const S = scene.scale;
  const self = useRef<HTMLDivElement>(null);
  const [height, setHeight] = useState(0);
  const [above, setAbove] = useState<boolean | null>(null);
  const popWidth = Math.min(POP_WIDTH, width - 2 * EDGE);
  const centre = (anchor.x + anchor.width / 2) * S;
  const x = Math.max(EDGE, Math.min(centre - popWidth / 2, width - popWidth - EDGE));
  const high = top * S - 18;
  const low = bottom * S + LABEL.height + 12;
  useLayoutEffect(() => {
    const el = self.current;
    if (!el) return;
    el.focus({ preventScroll: true });
    const measure = () => setHeight(el.offsetHeight);
    measure();
    const watcher = new ResizeObserver(measure);
    watcher.observe(el);
    return () => watcher.disconnect();
  }, []);
  // Its side, once its height is known: the window's room, not the page's.
  useLayoutEffect(() => {
    const el = self.current;
    if (!el || height === 0 || above !== null) return;
    const origin = el.offsetParent?.getBoundingClientRect().top ?? 0;
    const roomAbove = origin + high - EDGE;
    const roomBelow = window.innerHeight - EDGE - (origin + low);
    setAbove(roomAbove >= height || (roomBelow < height && roomAbove > roomBelow && high - height >= 0));
  }, [height, above, high, low]);
  // Then into the window, and again each time it grows (Edit opened, a
  // refusal's words said).
  const shown = useRef(0);
  useLayoutEffect(() => {
    const el = self.current;
    if (!el || above === null || height <= shown.current) return;
    shown.current = height;
    const box = el.getBoundingClientRect();
    const over = box.top - EDGE;
    const under = box.bottom - (window.innerHeight - EDGE);
    if (over < 0) window.scrollBy(0, over);
    else if (under > 0) window.scrollBy(0, Math.min(under, over));
  }, [above, height]);
  const y = above ? Math.max(0, high - height) : low;
  return (
    <div
      ref={self}
      className={above ? "pop above" : "pop below"}
      role="dialog"
      aria-label={label}
      tabIndex={-1}
      style={{ left: x, top: y, width: popWidth, opacity: above === null ? 0 : 1, ["--stem" as string]: `${centre - x}px` }}
      onKeyDown={(event) => {
        if (event.key === "Escape") {
          // A card in Edit leaves the edit first, wherever the focus is in
          // it; the next Escape closes it.
          event.stopPropagation();
          const leave = event.currentTarget.querySelector<HTMLButtonElement>("[data-leave-edit]");
          if (leave) leave.click();
          else close();
        } else if (event.key === "Tab") {
          const stops = [...event.currentTarget.querySelectorAll<HTMLElement>("button, input, textarea")];
          const at = document.activeElement;
          const edge = event.shiftKey ? at === stops[0] || at === event.currentTarget : at === stops[stops.length - 1];
          if (!edge || stops.length === 0) return;
          event.preventDefault();
          (event.shiftKey ? stops[stops.length - 1] : stops[0]).focus();
        }
      }}
    >
      <button type="button" className="x" aria-label="Close" onClick={close}>
        ×
      </button>
      {children}
    </div>
  );
}

// An Edit whose card is no longer open, kept in the heading: the person's
// words, to copy, and why there is no Save; Close lets them go.
function LeftEdit({ open, close }: { open: Editing; close: () => void }) {
  return (
    <div className="pop left" role="group" aria-label={`Your edit of ${open.edit.read.title}`}>
      <div className="edit">
        <p>
          Your edit of <b>{open.edit.read.title}</b>
        </p>
        <input aria-label="Title" readOnly value={open.values.title} />
        <textarea aria-label="Text" rows={3} readOnly value={open.values.text} />
        <p className="reason">{GONE}</p>
        <div className="a">
          <button type="button" className="btn" onClick={close}>
            Close
          </button>
        </div>
      </div>
    </div>
  );
}

// A card's text, each link in it drawn as a link whose press asks CYFR to
// open it at the card's revision drawn; a press that opened nothing says
// why under the text, read against the card as drawn now.
function Prose({ card }: { card: CardView }) {
  const [missed, setMissed] = useState<Missed | null>(null);
  return (
    <>
      <p>
        {prose(card.text, cyfr.links(card.text)).map((piece, index) =>
          "link" in piece ? (
            <button key={index} type="button" className="link" onClick={() => openLink(cyfr, card, piece.link).then(setMissed)}>
              {piece.link}
            </button>
          ) : (
            piece.text
          ),
        )}
      </p>
      {missed !== null && (
        <p className="reason" role="status">
          {linkWords(missed, card)}
        </p>
      )}
    </>
  );
}

// A thing's card: where it stands, its words, who is on it, and the acts it
// takes: a question that waits answered in place, an open card edited or
// dismissed. A refused act is said here, where it was pressed.
function CardBody({
  thing,
  editing,
  setEdits,
  hues,
  said,
  say,
  dismissed,
}: {
  thing: Thing;
  editing: Editing | null;
  setEdits: (change: (edits: Edits) => Edits) => void;
  hues: Map<string, number>;
  said: string | null;
  say: (words: string | null) => void;
  dismissed: () => void;
}) {
  const card = thing.card;
  const [draft, setShown] = useState<Draft>(() => draftOf(card));
  const open = card.stands === "open";
  // A finished card takes no Edit; one open on it is drawn as left.
  const edit = open ? (editing?.edit ?? null) : null;
  const values = editing?.values ?? { title: "", text: "" };
  const now = edit && standing(edit, card);
  const editButton = useRef<HTMLButtonElement>(null);
  const titleInput = useRef<HTMLInputElement>(null);

  // One answer on its way at a time: the form says so and takes no second
  // press, its controls staying where they are so the focus does. One that
  // stands shows on the card, which stays open, the focus on it; a refused
  // one is said here.
  const [answering, setAnswering] = useState(false);
  // While an answer is on its way the draft held stays (`redraft`).
  const setDraft = (next: Draft) => setShown((held) => keepDraft(card, redraft(held, next, answering)));
  const body = useRef<HTMLDivElement>(null);
  const send = (sent: () => Promise<string | null>) => {
    if (answering) return;
    setAnswering(true);
    sent().then((words) => {
      setAnswering(false);
      if (words === null) body.current?.closest<HTMLElement>(".pop")?.focus();
      else say(words);
    });
  };
  const answer = () => send(() => answerCard(cyfr, card, draft));
  const dismiss = () =>
    dismissCard(cyfr, card).then((words) => {
      if (words === null) dismissed();
      else say(words);
    });
  const begin = () => setEdits((held) => beginEdit(held, card));
  const write = (next: { title: string; text: string }) => edit && setEdits((held) => keepWords(held, edit, next));
  // A Save's sending is its Edit's (`edit.sent`): a new map draws it again.
  const redraw = () => setEdits((held) => new Map(held));
  // Edit opened holds the focus on the title; Save or Cancel gives it back
  // to Edit, as the edit leaves.
  const leaving = useRef(false);
  useLayoutEffect(() => {
    if (edit) titleInput.current?.focus();
    else if (leaving.current) editButton.current?.focus();
    leaving.current = false;
  }, [edit]);
  // Closes this Edit wherever its card is drawn by then.
  const stop = () => {
    leaving.current = true;
    if (edit) setEdits((held) => endEdit(held, edit));
  };
  const save = () =>
    edit &&
    saveEdit(cyfr, edit, values, redraw).then((words) => {
      if (words === undefined) return;
      // Only a Save that stands closes Edit; one refused keeps the person's
      // words in it, to be saved again or cancelled.
      if (words === null) stop();
      else say(words);
    });

  const one = card.asks === "one";
  const answered = !card.waits && (card.choices.some((choice) => choice.picked) || card.words !== "");
  const ended = card.stands === "done" ? (thing.look === "lamp" ? "Answered" : thing.look === "board" || thing.look === "hut" ? "Done" : "Built") : "Dropped";
  return (
    <>
      <div className="m" ref={body}>
        <span>{card.kindWord}</span>
        {card.mark && <span className={card.waits ? "mark waits" : "mark"}>{card.mark}</span>}
        {card.within && <span className="in">{card.within}</span>}
      </div>
      {edit ? (
        <div className="edit">
          {now && (
            <p>
              Now on the card: <b>{now.title}</b>
              {now.text && ` · ${now.text}`}
            </p>
          )}
          <input ref={titleInput} aria-label="Title" value={values.title} onChange={(event) => write({ ...values, title: event.target.value })} />
          <textarea aria-label="Text" rows={3} value={values.text} onChange={(event) => write({ ...values, text: event.target.value })} />
          {editNote(edit, card) && <p className="reason">{editNote(edit, card)}</p>}
          <div className="a">
            {saveable(edit, card) && (
              <button type="button" className="btn primary" onClick={save}>
                Save
              </button>
            )}
            <button type="button" className="btn" data-leave-edit onClick={stop}>
              Cancel
            </button>
          </div>
        </div>
      ) : (
        <>
          <div className="t">{card.title}</div>
          {card.text && <Prose card={card} />}
        </>
      )}
      {card.workers.map((worker) => (
        <div key={worker.name} className="j">
          <i style={{ background: `var(--v-${HUES[(hues.get(worker.name) ?? 0) % HUES.length].coat})` }} />
          {worker.name}, since {worker.since}
          <span className="tabular">{worker.for}</span>
        </div>
      ))}
      {card.asked.map((name) => (
        <div key={name} className="j asked">
          <i style={{ background: `var(--v-${HUES[(hues.get(name) ?? 0) % HUES.length].coat})` }} />
          {name}, asked, not started
        </div>
      ))}
      {answered && (
        <div className="choices" aria-label={`Answered: ${card.answer}`}>
          {card.choices.map(({ label, picked }, index) => (
            <span key={index} className={picked ? "chip picked" : "chip"}>
              {picked && "✓ "}
              {label}
            </span>
          ))}
          {card.words && <q className="said">{card.words}</q>}
        </div>
      )}
      {!open && (
        <p className="said tabular">
          {ended} {card.closedAt}
          {card.by !== "You" && thing.look !== "lamp" ? ` · by ${card.by}` : ""}
        </p>
      )}
      {thing.look === "sign" && <p className="said">{thing.holds} inside</p>}
      {thing.look === "hall" && (
        <>
          <p className="said">{thing.holds} inside</p>
          {thing.inside.length > 0 && (
            <ul className="inside">
              {thing.inside.map((inner) => (
                <li key={inner.id}>
                  {inner.title}
                  <span className="when tabular">
                    {inner.stands === "done" ? "built" : "dropped"} {inner.closedAt}
                  </span>
                </li>
              ))}
            </ul>
          )}
        </>
      )}
      {open && card.waits && (
        <div className="answer" role="group" aria-label={`Answer ${card.title}`} aria-busy={answering}>
          {card.choices.length > 0 && (
            <div className="choices">
              {card.choices.map(({ label }, index) => (
                <button
                  key={index}
                  type="button"
                  aria-disabled={answering}
                  aria-pressed={one ? undefined : draft.picked.includes(index)}
                  className={draft.picked.includes(index) ? "btn picked" : one ? "btn primary" : "btn"}
                  onClick={() => (one ? send(() => chooseCard(cyfr, card, draft, index)) : setDraft(pick(draft, card, index)))}
                >
                  {label}
                </button>
              ))}
            </div>
          )}
          <input
            aria-label="Your answer in words"
            placeholder={card.choices.length > 0 ? (one ? "Or say it in words" : "Words to add, if you like") : "Your answer"}
            value={draft.words}
            readOnly={answering}
            onChange={(event) => setDraft({ ...draft, words: boundWords(event.target.value) })}
            onKeyDown={(event) => {
              if (event.key === "Enter") answer();
            }}
          />
          {(!one || card.choices.length === 0 || draft.words.trim() !== "") && (
            <div className="a">
              <button type="button" className="btn primary" aria-disabled={answering} onClick={answer}>
                {answering ? "Sending…" : "Send"}
              </button>
            </div>
          )}
          {answering && one && card.choices.length > 0 && draft.words.trim() === "" && <p className="said">Sending…</p>}
        </div>
      )}
      {open && !edit && (
        <div className="a">
          <button ref={editButton} type="button" className="btn q" onClick={begin}>
            Edit
          </button>
          <button type="button" className="btn q" onClick={dismiss}>
            {thing.look === "sign" ? "Dismiss with all inside" : "Dismiss"}
          </button>
        </div>
      )}
      {said !== null && (
        <p className="reason" role="status">
          {said}
        </p>
      )}
    </>
  );
}
