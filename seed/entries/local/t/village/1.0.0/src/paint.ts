// Paints the village into picture pixels, as model.ts placed it: the sky
// and its hills over the first street, each street's ground and road, the
// yards' fences, each thing by its look, the crew, Aqua and the fires.
// Every colour here is decoration: what a thing is and how it stands is
// said in its label's words.

import { CAPYBARA, CREW, FIRE, GATE, LOOKS, STREET, hallWall, streetTop, type Member, type PlacedThing, type Scene, type Spot } from "./model";

// Paints one rectangle of picture pixels.
export type Pen = (x: number, y: number, width: number, height: number, colour: string) => void;

// The member colours, by a member's hue: their coat and their hair.
export const HUES = [
  { coat: "#818cf8", hair: "#c7d2fe" },
  { coat: "#f59e0b", hair: "#fcd34d" },
  { coat: "#f472b6", hair: "#fbcfe8" },
  { coat: "#22c55e", hair: "#bbf7d0" },
  { coat: "#38bdf8", hair: "#bae6fd" },
  { coat: "#ef4444", hair: "#fecaca" },
  { coat: "#a3e635", hair: "#ecfccb" },
  { coat: "#e879f9", hair: "#f5d0fe" },
];

// Aqua's colour.
export const TEAL = "#3fc1b0";

// Walls and roofs a house or a hut takes, by its card.
const WALLS = ["#c9b089", "#d6c7a1", "#b9a7c9", "#a9b8c9"];
const ROOFS = [
  ["#a3483f", "#8a3a34"],
  ["#3f5aa3", "#34488a"],
  ["#3f8a5a", "#2f6b46"],
  ["#7a5236", "#5e3f29"],
];

const HUMAN = ["..HHHH..", ".HHHHHH.", ".HSSSSH.", ".SKSSKS.", ".SSSSSS.", "..CCCC..", ".CCCCCC.", "SCCCCCCS", ".CCCCCC.", "..LLLL..", "..L..L..", ".BB..BB."];
const CAPY = ["..........EE..", ".........TTTT.", "..TTTTTTTTTTTT", ".TTTTTTTTTTKTT", "TTTTTTTTTTTTTN", "TTUTTTTTTTTTT.", "TUUUTTTTTTTT..", ".DD.DD..DD.DD."];

// Paints the whole scene for animation frame `frame` (0 or 1). `hueOf`
// names the colour of the member who finished a card, by the card's id.
export function paint(R: Pen, scene: Scene, frame: number, hueOf: (card: string) => number | null = () => null): void {
  const W = scene.width;
  let seed = 7;
  const rnd = () => (seed = (seed * 16807) % 2147483647) / 2147483647;
  const sprite = (rows: string[], palette: Record<string, string>, x: number, y: number) =>
    rows.forEach((line, j) => [...line].forEach((ch, i) => palette[ch] && R(x + i, y + j, 1, 1, palette[ch])));

  // The sky over the first street: its bands (the first taller when the
  // heading needs more), its stars, the moon and two hills.
  const extra = scene.sky - 64;
  const bands: [string, number][] = [["#15133a", 14 + extra], ["#1d1848", 11], ["#2b1f5a", 9], ["#46296a", 8], ["#6d3a78", 7], ["#a0507a", 6], ["#d4776e", 4], ["#f0a868", 5]];
  let y = 0;
  for (const [colour, height] of bands) {
    R(0, y, W, height, colour);
    y += height;
  }
  seed = 11;
  for (let i = 0; i < Math.round(W * 0.16); i++) {
    const sx = Math.floor(rnd() * W);
    const sy = Math.floor(rnd() * (30 + extra));
    R(sx, sy, 1, 1, rnd() > 0.6 ? "#ffffff" : "#9b94d6");
  }
  const mx = W < 300 ? W - 22 : Math.round(W * 0.53);
  const my = 10;
  [[2, 5], [1, 7], [0, 9], [0, 9], [0, 9], [0, 9], [0, 9], [1, 7], [2, 5]].forEach(([o, w], j) => R(mx + o, my + j, w, 1, "#f6efd2"));
  R(mx + 5, my + 1, 3, 2, "#15133a");
  R(mx + 6, my + 3, 3, 2, "#1d1848");
  const ridge = (amp: number, colour: string, f: number, ph: number) => {
    for (let x = 0; x < W; x++) {
      const h = Math.round(amp * (0.55 + 0.45 * Math.sin(x * f + ph)) * (0.7 + 0.3 * Math.sin(x * f * 2.7 + ph * 2)));
      R(x, scene.sky - h, 1, h + 2, colour);
    }
  };
  ridge(26, "#3b2c63", 0.045, 1.2);
  ridge(15, "#2a2350", 0.09, 4);

  // Each street: its grass, the trees behind it, and its road.
  for (let row = 0; row < scene.rows; row++) {
    const g = streetTop(scene, row);
    R(0, g, W, STREET, "#27584c");
    if (row === 0) {
      R(0, g, W, 5, "#214a44");
      R(0, g + 5, W, 2, "#245248");
    } else R(0, g, W, 2, "#214a44");
    seed = 3 + row * 31;
    for (let i = 0; i < Math.round(W * 0.9); i++) {
      const gx = Math.floor(rnd() * W);
      const gy = g + 2 + Math.floor(rnd() * (STREET - 2));
      R(gx, gy, rnd() > 0.5 ? 2 : 1, 1, rnd() > 0.5 ? "#2f6b5a" : "#1e463f");
    }
    seed = 17 + row * 13;
    for (let tx = 6 + Math.floor(rnd() * 20); tx < W - 4; tx += 30 + Math.floor(rnd() * 34)) {
      if (rnd() > 0.45) tree(R, tx, g + 12 + Math.floor(rnd() * 3), rnd() > 0.5);
      else pine(R, tx, g + 16 + Math.floor(rnd() * 3));
    }
    for (let x = 0; x < W; x++) {
      const ry = road(g, x);
      R(x, ry, 1, 6, "#9a8566");
      R(x, ry, 1, 1, "#b39d7a");
      R(x, ry + 5, 1, 1, "#7c6a50");
    }
    seed = 5 + row * 7;
    for (let i = 0; i < Math.round(W * 0.25); i++) R(Math.floor(rnd() * W), g + 36 + Math.floor(rnd() * 4), 1, 1, "#84725a");
  }

  // The yards' back rails, behind everything in them.
  for (const fence of scene.fences) {
    const g = streetTop(scene, fence.row);
    rail(R, fence.from, fence.to, g + 15 + fence.depth * 2);
  }

  // The gate at the village's start.
  {
    const g = streetTop(scene, scene.gate.row);
    const x = centre(scene.gate) - 10;
    const by = g + GATE.base;
    path(R, x + 8, by, g);
    R(x, by - 18, 4, 18, "#8b8799");
    R(x + 16, by - 18, 4, 18, "#8b8799");
    R(x + 3, by - 18, 1, 18, "#6a6678");
    R(x + 19, by - 18, 1, 18, "#6a6678");
    R(x - 1, by - 20, 6, 2, "#a8a4b6");
    R(x + 15, by - 20, 6, 2, "#a8a4b6");
    R(x + 2, by - 24, 16, 3, "#6b4a2a");
    R(x + 2, by - 24, 16, 1, "#8f6b3f");
    R(x + 6, by - 21, 8, 5, TEAL);
    R(x + 6, by - 16, 2, 1, TEAL);
    R(x + 12, by - 16, 2, 1, TEAL);
    R(x + 8, by - 19, 4, 1, "#a7f3e8");
  }

  for (const placed of scene.things) {
    thing(R, scene, placed, frame, hueOf);
    const g = streetTop(scene, placed.slot.row);
    for (const { member, at } of placed.crew) human(R, member, centre(at) - 4, g + CREW.feet - 12, member.state === "at_work", frame);
    if (placed.aqua) sprite(CAPY, capy, centre(placed.aqua) - 7, g + CAPYBARA.top);
  }

  for (const camp of scene.camps) {
    const g = streetTop(scene, camp.slot.row);
    const fx = centre(camp.fire);
    const by = g + FIRE.base;
    R(fx - 3, by - 1, 7, 2, "#4a3423");
    R(fx - 2, by - 2, 5, 1, "#6b4a2a");
    const flames = frame ? [[0, -5, 1], [-1, -4, 3], [-1, -3, 3]] : [[1, -5, 1], [-1, -4, 2], [-1, -3, 3]];
    for (const [dx, dy, w] of flames) R(fx + dx, by + dy, w, 1, "#f59e0b");
    R(fx, by - 3, 1, 1, "#fde68a");
    R(fx - 6, by, 13, 1, "#f59e0b22");
    for (const { member, at } of camp.crew) {
      R(centre(at) - 3, g + CREW.camp, 7, 2, "#4a3423");
      human(R, member, centre(at) - 4, g + CREW.camp - 12, member.state === "at_work", frame);
    }
    if (camp.aqua) sprite(CAPY, capy, centre(camp.aqua) - 7, g + CAPYBARA.top + 4);
  }

  // The yards' front rails and their ends, a gap where each sign stands.
  for (const fence of scene.fences) {
    const g = streetTop(scene, fence.row);
    const front = g + 52 - fence.depth * 2;
    const sign = scene.things.find((placed) => placed.thing.look === "sign" && placed.thing.card.id === fence.yard && placed.slot.row === fence.row);
    if (sign && fence.start) {
      rail(R, fence.from, sign.at.x - 1, front);
      rail(R, sign.at.x + sign.at.width + 1, fence.to, front);
    } else rail(R, fence.from, fence.to, front);
    if (fence.start) side(R, fence.from, g + 20 + fence.depth * 2, front - 4);
    if (fence.end) side(R, fence.to, g + 20 + fence.depth * 2, front - 4);
  }
}

const capy = { T: TEAL, U: "#35a898", E: "#2a8f85", K: "#0b0b16", N: "#1f6f67", D: "#2a8f85" };

// Where the road runs on a street at `x`.
function road(g: number, x: number): number {
  return g + 35 + Math.round(1.2 * Math.sin(x / 17));
}

function centre(spot: Spot): number {
  return spot.x + Math.floor(spot.width / 2);
}

// A short path from the road up to a thing at `x`.
function path(R: Pen, x: number, base: number, g: number) {
  const to = road(g, x);
  if (to <= base) return;
  R(x - 2, base, 4, to - base, "#9a8566");
  R(x - 2, base, 1, to - base, "#b39d7a");
}

// A number from a card's id, to pick its colours by.
function pickOf(id: string, n: number): number {
  let h = 0;
  for (const ch of id) h = (h * 31 + ch.charCodeAt(0)) >>> 0;
  return h % n;
}

function thing(R: Pen, scene: Scene, placed: PlacedThing, frame: number, hueOf: (card: string) => number | null) {
  const { thing: t, at } = placed;
  const g = streetTop(scene, at.row);
  const cx = centre(at);
  const look = LOOKS[t.look];
  const by = g + look.base;
  const pick = pickOf(t.card.id, 4);
  if (t.look === "house") {
    const x = cx - 11;
    path(R, cx, by, g);
    house(R, x, by, 22, 13, WALLS[pick], ROOFS[pick]);
    chimney(R, x + 15, by - 22, frame);
  } else if (t.look === "site") {
    const x = cx - 9;
    path(R, cx, by, g);
    site(R, x, by, t.card.workers.length > 0);
  } else if (t.look === "hall") {
    const w = hallWall(t.inside.length);
    path(R, cx, by, g);
    hall(R, cx - Math.floor(w / 2), by, w, t.inside.map((inner) => ({ lit: inner.stands === "done", hue: hueOf(inner.id) })), t.card.stands === "done");
  } else if (t.look === "lamp") {
    // Unlit, a pale post and an indigo head in a dark frame, so it shows on
    // the grass without its label.
    const post = t.lit ? "#3b3b52" : "#b8b4cc";
    R(cx, by - 11, 1, 11, post);
    if (!t.lit) R(cx - 2, by - 15, 5, 5, "#0b0b16");
    R(cx - 1, by - 14, 3, 3, t.lit ? "#ffd27a" : "#818cf8");
    R(cx - 1, by - 15, 3, 1, post);
    R(cx - 2, by, 5, 1, t.lit ? "#ffd27a55" : "#b39d7a55");
    if (t.lit) R(cx - 2, by - 15, 5, 5, "#ffd27a22");
  } else if (t.look === "board") {
    const x = cx - 6;
    R(x, by - 9, 1, 9, "#6b4a2a");
    R(x + 11, by - 9, 1, 9, "#6b4a2a");
    R(x - 1, by - 12, 14, 8, "#8f6b3f");
    R(x - 1, by - 12, 14, 1, "#a98250");
    const paper = t.card.stands === "open" ? "#e8e2d0" : "#a89f86";
    R(x + 1, by - 11, 5, 6, paper);
    R(x + 2, by - 9, 3, 1, "#8b8799");
    R(x + 2, by - 7, 2, 1, "#8b8799");
    if (t.card.stands === "open") R(x + 3, by - 11, 1, 1, "#ef4444");
    R(x + 8, by - 10, 3, 3, "#e8e2d066");
  } else if (t.look === "rubble") {
    R(cx - 6, by - 2, 12, 2, "#6a6678");
    R(cx - 4, by - 4, 5, 2, "#8b8799");
    R(cx + 1, by - 3, 4, 1, "#a8a4b6");
    R(cx - 5, by - 7, 1, 5, "#6b4a2a");
    R(cx - 4, by - 8, 1, 2, "#6b4a2a");
    R(cx + 3, by - 5, 2, 2, "#b3734f");
  } else if (t.look === "hut") {
    const [roof, shade] = ROOFS[pick];
    path(R, cx, by, g);
    for (let j = 0; j < 12; j++) {
      const half = Math.floor(j * 0.8);
      R(cx - half, by - 12 + j, half * 2 + 1, 1, j % 3 === 0 ? shade : roof);
    }
    R(cx - 1, by - 5, 3, 5, "#2a1c14");
    R(cx - 9, by - 1, 19, 1, "#00000033");
  } else if (t.look === "sign") {
    const sy = g + 40;
    R(cx, sy, 1, 12, "#6b4a2a");
    R(cx + 1, sy, 1, 12, "#4a3423");
    R(cx - 3, sy, 8, 3, "#8f6b3f");
    R(cx - 3, sy, 8, 1, "#a98250");
  }
}

function win(R: Pen, x: number, y: number, lit = "#ffd27a") {
  R(x, y, 5, 5, "#2a1c14");
  R(x + 1, y + 1, 3, 3, lit);
  R(x + 2, y + 1, 1, 3, "#2a1c14");
}

function house(R: Pen, x: number, by: number, w: number, h: number, wall: string, [roof, shade]: string[]) {
  R(x, by - h, w, h, wall);
  R(x + w - 2, by - h, 2, h, "#00000033");
  R(x, by - 1, w, 1, "#00000033");
  const n = Math.ceil((w + 4) / 4);
  for (let i = 0; i < n; i++) R(x - 2 + 2 * i, by - h - 1 - i, w + 4 - 4 * i, 1, i % 2 ? shade : roof);
  R(x - 2, by - h, w + 4, 1, "#00000044");
  R(x + w / 2 - 2, by - 7, 4, 7, "#3a2618");
  R(x + w / 2 + 1, by - 4, 1, 1, "#ffd27a");
  win(R, x + 2, by - h + 3);
  win(R, x + w - 7, by - h + 3);
}

function chimney(R: Pen, x: number, y: number, frame: number) {
  R(x, y, 3, 5, "#6b5648");
  R(x, y, 3, 1, "#8a7566");
  [[1, -3], [2, -6], [0, -9]].forEach(([dx, dy], i) => R(x + dx + frame * (i % 2 ? 1 : -1), y + dy, 2, 2, "#b9b3d6"));
}

// A building site: its bricks half up while a member is at work on it, its
// footing alone while nobody is.
function site(R: Pen, x: number, by: number, busy: boolean) {
  const w = 24;
  const tops = busy ? [10, 10, 9, 7, 6, 4] : [2, 2, 2, 1, 1, 1];
  for (let j = 0; j < 10; j++) {
    for (let i = 0; i < w; i += 4) {
      if (j < tops[i / 4]) {
        R(x + i, by - 1 - j, 4, 1, (i / 4 + j) % 2 ? "#c98d6a" : "#b3734f");
        R(x + i + (j % 2 ? 2 : 0), by - 1 - j, 1, 1, "#8a5238");
      }
    }
  }
  R(x, by - 1, w, 1, "#00000033");
  R(x - 3, by - 22, 1, 22, "#8f6b3f");
  R(x + w + 2, by - 22, 1, 22, "#8f6b3f");
  R(x + 10, by - 22, 1, 15, "#8f6b3f");
  R(x - 4, by - 13, w + 8, 1, "#a98250");
  R(x - 4, by - 22, w + 8, 1, "#a98250");
  for (let i = 0; i < 7; i++) R(x - 3 + i * 2, by - 23 - i, 2, 1, "#6b4a2a");
  for (let j = 0; j < 13; j += 2) R(x + w + 4, by - 13 + j, 3, 1, "#8f6b3f");
  R(x + w + 4, by - 13, 1, 13, "#6b4a2a");
  R(x + w + 6, by - 13, 1, 13, "#6b4a2a");
  if (busy) {
    R(x - 12, by - 3, 7, 3, "#b79c74");
    R(x - 11, by - 5, 5, 2, "#c9b089");
    R(x - 12, by - 1, 7, 1, "#00000033");
  }
}

// A closed group's hall: a window for each card inside, lit for one built
// and dark for one dropped, a banner under it in the colour of the member
// who built it.
function hall(R: Pen, x: number, by: number, w: number, windows: { lit: boolean; hue: number | null }[], built: boolean) {
  const h = 19;
  R(x, by - h, w, h, built ? "#b9a7c9" : "#8b8799");
  R(x + w - 2, by - h, 2, h, "#00000033");
  for (let i = 0; i < 12; i++) {
    const rw = w + 6 - 4 * i;
    if (rw > 0) R(x - 3 + 2 * i, by - h - 1 - i, rw, 1, i % 2 ? "#4b3a7a" : "#5b4794");
  }
  R(x - 3, by - h, w + 6, 1, "#00000044");
  const mid = x + Math.floor(w / 2);
  R(mid - 1, by - h - 18, 1, 6, "#cbd5e1");
  R(mid, by - h - 18, 5, 3, TEAL);
  R(mid - 4, by - 9, 8, 9, "#3a2618");
  R(mid, by - 9, 1, 9, "#2a1c14");
  R(mid - 2, by - 5, 1, 1, "#ffd27a");
  R(mid + 1, by - 5, 1, 1, "#ffd27a");
  win(R, mid - 2, by - h - 6, built ? "#ffd27a" : "#3a3550");
  R(mid - 2, by - h + 2, 5, 1, TEAL);
  const shown = windows.slice(0, Math.floor((w - 14) / 8));
  const left = Math.ceil(shown.length / 2);
  shown.forEach((one, i) => {
    const wx = i < left ? x + 4 + i * 8 : x + w - 9 - (i - left) * 8;
    win(R, wx, by - h + 4, one.lit ? "#ffd27a" : "#3a3550");
    if (one.hue !== null) {
      const coat = HUES[one.hue % HUES.length].coat;
      R(wx, by - h + 10, 5, 1, "#2a1c14");
      R(wx + 1, by - h + 11, 3, 4, coat);
      R(wx + 2, by - h + 15, 1, 1, coat);
    }
  });
}

function rail(R: Pen, from: number, to: number, y: number) {
  if (to <= from) return;
  for (let x = from; x <= to; x += 5) R(x, y - 4, 1, 5, "#8f6b3f");
  R(from, y - 3, to - from + 1, 1, "#a98250");
  R(from, y - 1, to - from + 1, 1, "#6b4a2a");
}

function side(R: Pen, x: number, from: number, to: number) {
  for (let y = from; y <= to; y += 5) R(x, y - 4, 1, 5, "#8f6b3f");
}

function tree(R: Pen, x: number, by: number, big: boolean) {
  const dark = "#173b38";
  const mid = "#1f4d45";
  const light = "#2f6b5a";
  R(x - 1, by - 5, 2, 5, "#4a3423");
  const rows = big ? [[3, 2], [2, 4], [1, 6], [0, 8], [0, 8], [1, 6], [2, 4]] : [[2, 2], [1, 4], [0, 6], [0, 6], [1, 4]];
  rows.forEach(([o, w], j) => R(x - rows[3][1] / 2 + o, by - 5 - rows.length + j, w, 1, j < 2 ? light : j < rows.length - 2 ? mid : dark));
}

function pine(R: Pen, x: number, by: number) {
  R(x, by - 3, 1, 3, "#4a3423");
  for (let i = 0; i < 4; i++) {
    R(x - i, by - 12 + i * 3, 1 + 2 * i, 1, "#2f6b5a");
    R(x - i, by - 11 + i * 3, 1 + 2 * i, 2, "#1b443f");
  }
}

// A crew member, a hammer in hand while at work.
function human(R: Pen, member: Member, x: number, y: number, working: boolean, frame: number) {
  const hue = HUES[member.hue % HUES.length];
  const palette: Record<string, string> = { H: hue.hair, S: "#e8b48a", K: "#2a1c14", C: hue.coat, L: "#3b3555", B: "#2a1c14" };
  HUMAN.forEach((line, j) => [...line].forEach((ch, i) => palette[ch] && R(x + i, y + j, 1, 1, palette[ch])));
  if (!working) return;
  if (frame) {
    R(x + 8, y + 3, 1, 4, "#6b4a2a");
    R(x + 7, y + 1, 3, 2, "#8b8799");
  } else {
    R(x + 8, y + 6, 4, 1, "#6b4a2a");
    R(x + 11, y + 5, 2, 3, "#8b8799");
  }
}
