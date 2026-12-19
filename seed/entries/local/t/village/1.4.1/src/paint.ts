// Paints the village into picture pixels, as model.ts placed it: the sky
// and its hills over the first street, each street's ground and road, the
// yards' fences, each thing by its look, the crew, Aqua and the fires.
// Every colour here is decoration: what a thing is and how it stands is
// said in its label's words. Under the light scheme the same painting is a
// day: the roles' day values make the sky blue, the moon a sun and the
// stars nothing.

import { CAPYBARA, CREW, FIRE, GATE, LOOKS, SKY, STREET, hallWall, streetTop, type Member, type PlacedThing, type Scene, type Spot } from "./model";

// Every colour the village paints, by its role: index.css gives each one a
// day and a night value as `--v-<role>`, and the page hands the pen the
// value that stands now. No colour is written here.
export const ROLES = [
  "coat-0", "hair-0", "coat-1", "hair-1", "coat-2", "hair-2", "coat-3", "hair-3", "coat-4", "hair-4", "coat-5",
  "hair-5", "coat-6", "hair-6", "coat-7", "hair-7", "sky-1", "sky-2", "sky-3", "sky-4", "sky-5", "sky-6", "sky-7",
  "sky-8", "star", "star-dim", "moon", "moon-bite-1", "moon-bite-2", "hill-far", "hill-near", "flame", "spark",
  "flame-glow", "tree-light", "tree-dark", "tree-mid", "pine-dark", "pane-lit", "pane-dark", "lamp-post-lit",
  "lamp-post", "lamp-lit", "lamp-unlit", "lamp-foot-lit", "lamp-foot", "lamp-glow", "pin", "paper-faint", "shadow",
  "shadow-deep", "ink", "grain-dark", "grass-edge", "grass-edge-2", "grass", "dark", "grain-light", "doorway", "legs",
  "teal", "teal-light", "trunk", "hall-roof-dark", "hall-roof", "stone-dark", "wood-dark", "chimney", "chimney-top",
  "road-edge", "pebble", "brick-dark", "stone", "wood", "road", "stone-light", "wood-light", "paper-old", "brick",
  "road-top", "sand", "smoke", "brick-light", "pole", "skin", "paper", "brass", "wall-0", "wall-1", "wall-2",
  "wall-3", "roof-0", "roof-0-shade", "roof-1", "roof-1-shade", "roof-2", "roof-2-shade", "roof-3", "roof-3-shade",
  "capy", "capy-belly", "capy-dark", "capy-nose",
] as const;
export type Role = (typeof ROLES)[number];

// Paints one rectangle of picture pixels in a role's colour.
export type Pen = (x: number, y: number, width: number, height: number, role: Role) => void;

// The member colours, by a member's hue: their coat and their hair.
export const HUES: { coat: Role; hair: Role }[] = [
  { coat: "coat-0", hair: "hair-0" },
  { coat: "coat-1", hair: "hair-1" },
  { coat: "coat-2", hair: "hair-2" },
  { coat: "coat-3", hair: "hair-3" },
  { coat: "coat-4", hair: "hair-4" },
  { coat: "coat-5", hair: "hair-5" },
  { coat: "coat-6", hair: "hair-6" },
  { coat: "coat-7", hair: "hair-7" },
];

// The village's own colour, on its gate and its halls' flags.
const TEAL: Role = "teal";

// Aqua's coat: a capybara's brown.
export const COAT: Role = "capy";

// Walls and roofs a house or a hut takes, by its card.
const WALLS: Role[] = ["wall-0", "wall-1", "wall-2", "wall-3"];
const ROOFS: Role[][] = [
  ["roof-0", "roof-0-shade"],
  ["roof-1", "roof-1-shade"],
  ["roof-2", "roof-2-shade"],
  ["roof-3", "roof-3-shade"],
];

const HUMAN = ["..HHHH..", ".HHHHHH.", ".HSSSSH.", ".SKSSKS.", ".SSSSSS.", "..CCCC..", ".CCCCCC.", "SCCCCCCS", ".CCCCCC.", "..LLLL..", "..L..L..", ".BB..BB."];
const CAPY = ["..........E.E.", ".........TTTTT", "..TTTTTTTTTTTT", ".TTTTTTTTTTKTT", "TTTTTTTTTTTTTN", "TTUTTTTTTTTTTN", "TUUUTTTTTTTTT.", ".DD.DD..DD.DD."];

// Paints the whole scene for animation frame `frame` (0 or 1). `hueOf`
// names the colour of the member who finished a card, by the card's id.
export function paint(R: Pen, scene: Scene, frame: number, hueOf: (card: string) => number | null = () => null): void {
  const W = scene.width;
  let seed = 7;
  const rnd = () => (seed = (seed * 16807) % 2147483647) / 2147483647;
  const sprite = (rows: string[], palette: Record<string, Role>, x: number, y: number) =>
    rows.forEach((line, j) => [...line].forEach((ch, i) => palette[ch] && R(x + i, y + j, 1, 1, palette[ch])));

  // The sky over the first street: its bands, each as much taller as the
  // sky is than its least; its stars, none in the corner the heading
  // stands over; the moon and two hills.
  const bands: [Role, number][] = [["sky-1", 14], ["sky-2", 11], ["sky-3", 9], ["sky-4", 8], ["sky-5", 7], ["sky-6", 6], ["sky-7", 4], ["sky-8", 5]];
  let y = 0;
  let below = 0;
  for (const [colour, height] of bands) {
    below += height;
    const to = Math.round((below * scene.sky) / SKY);
    R(0, y, W, to - y, colour);
    y = to;
  }
  const starry = Math.round((30 * scene.sky) / SKY);
  seed = 11;
  for (let i = 0; i < Math.round((W * 0.16 * scene.sky) / SKY); i++) {
    const sx = Math.floor(rnd() * W);
    const sy = Math.floor(rnd() * starry);
    const bright = rnd() > 0.6;
    if (sx < scene.clear.width && sy < scene.clear.height) continue;
    R(sx, sy, 1, 1, bright ? "star" : "star-dim");
  }
  const mx = W < 300 ? W - 22 : Math.round(W * 0.53);
  const my = Math.max(10, Math.round((10 * scene.sky) / SKY));
  [[2, 5], [1, 7], [0, 9], [0, 9], [0, 9], [0, 9], [0, 9], [1, 7], [2, 5]].forEach(([o, w], j) => R(mx + o, my + j, w, 1, "moon"));
  R(mx + 5, my + 1, 3, 2, "moon-bite-1");
  R(mx + 6, my + 3, 3, 2, "moon-bite-2");
  const ridge = (amp: number, colour: Role, f: number, ph: number) => {
    for (let x = 0; x < W; x++) {
      const h = Math.round(amp * (0.55 + 0.45 * Math.sin(x * f + ph)) * (0.7 + 0.3 * Math.sin(x * f * 2.7 + ph * 2)));
      R(x, scene.sky - h, 1, h + 2, colour);
    }
  };
  ridge(26, "hill-far", 0.045, 1.2);
  ridge(15, "hill-near", 0.09, 4);

  // Each street: its grass, the trees behind it, and its road.
  for (let row = 0; row < scene.rows; row++) {
    const g = streetTop(scene, row);
    R(0, g, W, STREET, "grass");
    if (row === 0) {
      R(0, g, W, 5, "grass-edge");
      R(0, g + 5, W, 2, "grass-edge-2");
    } else R(0, g, W, 2, "grass-edge");
    seed = 3 + row * 31;
    for (let i = 0; i < Math.round(W * 0.9); i++) {
      const gx = Math.floor(rnd() * W);
      const gy = g + 2 + Math.floor(rnd() * (STREET - 2));
      R(gx, gy, rnd() > 0.5 ? 2 : 1, 1, rnd() > 0.5 ? "grain-light" : "grain-dark");
    }
    seed = 17 + row * 13;
    for (let tx = 6 + Math.floor(rnd() * 20); tx < W - 4; tx += 30 + Math.floor(rnd() * 34)) {
      if (rnd() > 0.45) tree(R, tx, g + 12 + Math.floor(rnd() * 3), rnd() > 0.5);
      else pine(R, tx, g + 16 + Math.floor(rnd() * 3));
    }
    for (let x = 0; x < W; x++) {
      const ry = road(g, x);
      R(x, ry, 1, 6, "road");
      R(x, ry, 1, 1, "road-top");
      R(x, ry + 5, 1, 1, "road-edge");
    }
    seed = 5 + row * 7;
    for (let i = 0; i < Math.round(W * 0.25); i++) R(Math.floor(rnd() * W), g + 36 + Math.floor(rnd() * 4), 1, 1, "pebble");
  }

  // The ground under the last street, down to the page's end: grass, and
  // trees above the foot the strip lies over.
  if (scene.ground > 0) {
    const g = streetTop(scene, scene.rows);
    R(0, g, W, scene.ground, "grass");
    R(0, g, W, 2, "grass-edge");
    seed = 29;
    for (let i = 0; i < Math.round((W * 0.9 * scene.ground) / STREET); i++) {
      const gx = Math.floor(rnd() * W);
      const gy = g + 2 + Math.floor(rnd() * Math.max(1, scene.ground - 2));
      R(gx, gy, rnd() > 0.5 ? 2 : 1, 1, rnd() > 0.5 ? "grain-light" : "grain-dark");
    }
    seed = 41;
    for (let ty = g + 20; ty < g + scene.ground - scene.foot; ty += 22 + Math.floor(rnd() * 10)) {
      for (let tx = 4 + Math.floor(rnd() * 40); tx < W - 4; tx += 44 + Math.floor(rnd() * 60)) {
        if (rnd() > 0.5) tree(R, tx, ty, rnd() > 0.5);
        else pine(R, tx, ty);
      }
    }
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
    R(x, by - 18, 4, 18, "stone");
    R(x + 16, by - 18, 4, 18, "stone");
    R(x + 3, by - 18, 1, 18, "stone-dark");
    R(x + 19, by - 18, 1, 18, "stone-dark");
    R(x - 1, by - 20, 6, 2, "stone-light");
    R(x + 15, by - 20, 6, 2, "stone-light");
    R(x + 2, by - 24, 16, 3, "wood-dark");
    R(x + 2, by - 24, 16, 1, "wood");
    R(x + 6, by - 21, 8, 5, TEAL);
    R(x + 6, by - 16, 2, 1, TEAL);
    R(x + 12, by - 16, 2, 1, TEAL);
    R(x + 8, by - 19, 4, 1, "teal-light");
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
    R(fx - 3, by - 1, 7, 2, "trunk");
    R(fx - 2, by - 2, 5, 1, "wood-dark");
    const flames = frame ? [[0, -5, 1], [-1, -4, 3], [-1, -3, 3]] : [[1, -5, 1], [-1, -4, 2], [-1, -3, 3]];
    for (const [dx, dy, w] of flames) R(fx + dx, by + dy, w, 1, "flame");
    R(fx, by - 3, 1, 1, "spark");
    R(fx - 6, by, 13, 1, "flame-glow");
    for (const { member, at } of camp.crew) {
      R(centre(at) - 3, g + CREW.camp, 7, 2, "trunk");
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

const capy: Record<string, Role> = { T: COAT, U: "capy-belly", E: "capy-dark", K: "ink", N: "capy-nose", D: "capy-dark" };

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
  R(x - 2, base, 4, to - base, "road");
  R(x - 2, base, 1, to - base, "road-top");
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
    const post: Role = t.lit ? "lamp-post-lit" : "lamp-post";
    R(cx, by - 11, 1, 11, post);
    if (!t.lit) R(cx - 2, by - 15, 5, 5, "ink");
    R(cx - 1, by - 14, 3, 3, t.lit ? "lamp-lit" : "lamp-unlit");
    R(cx - 1, by - 15, 3, 1, post);
    R(cx - 2, by, 5, 1, t.lit ? "lamp-foot-lit" : "lamp-foot");
    if (t.lit) R(cx - 2, by - 15, 5, 5, "lamp-glow");
  } else if (t.look === "board") {
    const x = cx - 6;
    R(x, by - 9, 1, 9, "wood-dark");
    R(x + 11, by - 9, 1, 9, "wood-dark");
    R(x - 1, by - 12, 14, 8, "wood");
    R(x - 1, by - 12, 14, 1, "wood-light");
    const paper = t.card.stands === "open" ? "paper" : "paper-old";
    R(x + 1, by - 11, 5, 6, paper);
    R(x + 2, by - 9, 3, 1, "stone");
    R(x + 2, by - 7, 2, 1, "stone");
    if (t.card.stands === "open") R(x + 3, by - 11, 1, 1, "pin");
    R(x + 8, by - 10, 3, 3, "paper-faint");
  } else if (t.look === "rubble") {
    R(cx - 6, by - 2, 12, 2, "stone-dark");
    R(cx - 4, by - 4, 5, 2, "stone");
    R(cx + 1, by - 3, 4, 1, "stone-light");
    R(cx - 5, by - 7, 1, 5, "wood-dark");
    R(cx - 4, by - 8, 1, 2, "wood-dark");
    R(cx + 3, by - 5, 2, 2, "brick");
  } else if (t.look === "hut") {
    const [roof, shade] = ROOFS[pick];
    path(R, cx, by, g);
    for (let j = 0; j < 12; j++) {
      const half = Math.floor(j * 0.8);
      R(cx - half, by - 12 + j, half * 2 + 1, 1, j % 3 === 0 ? shade : roof);
    }
    R(cx - 1, by - 5, 3, 5, "dark");
    R(cx - 9, by - 1, 19, 1, "shadow");
  } else if (t.look === "sign") {
    const sy = g + 40;
    R(cx, sy, 1, 12, "wood-dark");
    R(cx + 1, sy, 1, 12, "trunk");
    R(cx - 3, sy, 8, 3, "wood");
    R(cx - 3, sy, 8, 1, "wood-light");
  }
}

function win(R: Pen, x: number, y: number, lit: Role = "pane-lit") {
  R(x, y, 5, 5, "dark");
  R(x + 1, y + 1, 3, 3, lit);
  R(x + 2, y + 1, 1, 3, "dark");
}

function house(R: Pen, x: number, by: number, w: number, h: number, wall: Role, [roof, shade]: Role[]) {
  R(x, by - h, w, h, wall);
  R(x + w - 2, by - h, 2, h, "shadow");
  R(x, by - 1, w, 1, "shadow");
  const n = Math.ceil((w + 4) / 4);
  for (let i = 0; i < n; i++) R(x - 2 + 2 * i, by - h - 1 - i, w + 4 - 4 * i, 1, i % 2 ? shade : roof);
  R(x - 2, by - h, w + 4, 1, "shadow-deep");
  R(x + w / 2 - 2, by - 7, 4, 7, "doorway");
  R(x + w / 2 + 1, by - 4, 1, 1, "brass");
  win(R, x + 2, by - h + 3);
  win(R, x + w - 7, by - h + 3);
}

function chimney(R: Pen, x: number, y: number, frame: number) {
  R(x, y, 3, 5, "chimney");
  R(x, y, 3, 1, "chimney-top");
  [[1, -3], [2, -6], [0, -9]].forEach(([dx, dy], i) => R(x + dx + frame * (i % 2 ? 1 : -1), y + dy, 2, 2, "smoke"));
}

// A building site: its bricks half up while a member is at work on it, its
// footing alone while nobody is.
function site(R: Pen, x: number, by: number, busy: boolean) {
  const w = 24;
  const tops = busy ? [10, 10, 9, 7, 6, 4] : [2, 2, 2, 1, 1, 1];
  for (let j = 0; j < 10; j++) {
    for (let i = 0; i < w; i += 4) {
      if (j < tops[i / 4]) {
        R(x + i, by - 1 - j, 4, 1, (i / 4 + j) % 2 ? "brick-light" : "brick");
        R(x + i + (j % 2 ? 2 : 0), by - 1 - j, 1, 1, "brick-dark");
      }
    }
  }
  R(x, by - 1, w, 1, "shadow");
  R(x - 3, by - 22, 1, 22, "wood");
  R(x + w + 2, by - 22, 1, 22, "wood");
  R(x + 10, by - 22, 1, 15, "wood");
  R(x - 4, by - 13, w + 8, 1, "wood-light");
  R(x - 4, by - 22, w + 8, 1, "wood-light");
  for (let i = 0; i < 7; i++) R(x - 3 + i * 2, by - 23 - i, 2, 1, "wood-dark");
  for (let j = 0; j < 13; j += 2) R(x + w + 4, by - 13 + j, 3, 1, "wood");
  R(x + w + 4, by - 13, 1, 13, "wood-dark");
  R(x + w + 6, by - 13, 1, 13, "wood-dark");
  if (busy) {
    R(x - 12, by - 3, 7, 3, "sand");
    R(x - 11, by - 5, 5, 2, "wall-0");
    R(x - 12, by - 1, 7, 1, "shadow");
  }
}

// A closed group's hall: a window for each card inside, lit for one built
// and dark for one dropped, a banner under it in the colour of the member
// who built it.
function hall(R: Pen, x: number, by: number, w: number, windows: { lit: boolean; hue: number | null }[], built: boolean) {
  const h = 19;
  R(x, by - h, w, h, built ? "wall-2" : "stone");
  R(x + w - 2, by - h, 2, h, "shadow");
  for (let i = 0; i < 12; i++) {
    const rw = w + 6 - 4 * i;
    if (rw > 0) R(x - 3 + 2 * i, by - h - 1 - i, rw, 1, i % 2 ? "hall-roof-dark" : "hall-roof");
  }
  R(x - 3, by - h, w + 6, 1, "shadow-deep");
  const mid = x + Math.floor(w / 2);
  R(mid - 1, by - h - 18, 1, 6, "pole");
  R(mid, by - h - 18, 5, 3, TEAL);
  R(mid - 4, by - 9, 8, 9, "doorway");
  R(mid, by - 9, 1, 9, "dark");
  R(mid - 2, by - 5, 1, 1, "brass");
  R(mid + 1, by - 5, 1, 1, "brass");
  win(R, mid - 2, by - h - 6, built ? "pane-lit" : "pane-dark");
  R(mid - 2, by - h + 2, 5, 1, TEAL);
  const shown = windows.slice(0, Math.floor((w - 14) / 8));
  const left = Math.ceil(shown.length / 2);
  shown.forEach((one, i) => {
    const wx = i < left ? x + 4 + i * 8 : x + w - 9 - (i - left) * 8;
    win(R, wx, by - h + 4, one.lit ? "pane-lit" : "pane-dark");
    if (one.hue !== null) {
      const coat = HUES[one.hue % HUES.length].coat;
      R(wx, by - h + 10, 5, 1, "dark");
      R(wx + 1, by - h + 11, 3, 4, coat);
      R(wx + 2, by - h + 15, 1, 1, coat);
    }
  });
}

function rail(R: Pen, from: number, to: number, y: number) {
  if (to <= from) return;
  for (let x = from; x <= to; x += 5) R(x, y - 4, 1, 5, "wood");
  R(from, y - 3, to - from + 1, 1, "wood-light");
  R(from, y - 1, to - from + 1, 1, "wood-dark");
}

function side(R: Pen, x: number, from: number, to: number) {
  for (let y = from; y <= to; y += 5) R(x, y - 4, 1, 5, "wood");
}

function tree(R: Pen, x: number, by: number, big: boolean) {
  const dark = "tree-dark";
  const mid = "tree-mid";
  const light = "tree-light";
  R(x - 1, by - 5, 2, 5, "trunk");
  const rows = big ? [[3, 2], [2, 4], [1, 6], [0, 8], [0, 8], [1, 6], [2, 4]] : [[2, 2], [1, 4], [0, 6], [0, 6], [1, 4]];
  rows.forEach(([o, w], j) => R(x - rows[3][1] / 2 + o, by - 5 - rows.length + j, w, 1, j < 2 ? light : j < rows.length - 2 ? mid : dark));
}

function pine(R: Pen, x: number, by: number) {
  R(x, by - 3, 1, 3, "trunk");
  for (let i = 0; i < 4; i++) {
    R(x - i, by - 12 + i * 3, 1 + 2 * i, 1, "tree-light");
    R(x - i, by - 11 + i * 3, 1 + 2 * i, 2, "pine-dark");
  }
}

// A crew member, a hammer in hand while at work.
function human(R: Pen, member: Member, x: number, y: number, working: boolean, frame: number) {
  const hue = HUES[member.hue % HUES.length];
  const palette: Record<string, Role> = { H: hue.hair, S: "skin", K: "dark", C: hue.coat, L: "legs", B: "dark" };
  HUMAN.forEach((line, j) => [...line].forEach((ch, i) => palette[ch] && R(x + i, y + j, 1, 1, palette[ch])));
  if (!working) return;
  if (frame) {
    R(x + 8, y + 3, 1, 4, "wood-dark");
    R(x + 7, y + 1, 3, 2, "stone");
  } else {
    R(x + 8, y + 6, 4, 1, "wood-dark");
    R(x + 11, y + 5, 2, 3, "stone");
  }
}
