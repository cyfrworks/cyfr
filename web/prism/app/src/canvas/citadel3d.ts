// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The torchlit world: a ruined hall by night, open to the moon. What is
// written on the canvas lies open on lecterns and is cut into steles, what
// is used there stands as altars whose fire says how they are set, and
// figures and pictures are set in gilded monoliths. All of its stone,
// glass and fire is painted and shaped here.

import {
  AdditiveBlending,
  BoxGeometry,
  BufferGeometry,
  CircleGeometry,
  Color,
  CylinderGeometry,
  DirectionalLight,
  ExtrudeGeometry,
  Float32BufferAttribute,
  FogExp2,
  Group,
  HemisphereLight,
  InstancedMesh,
  type Material,
  Matrix4,
  Mesh,
  MeshBasicMaterial,
  MeshStandardMaterial,
  OctahedronGeometry,
  PlaneGeometry,
  PointLight,
  Points,
  PointsMaterial,
  RepeatWrapping,
  type Scene,
  Shape,
  Sprite,
  SpriteMaterial,
  TorusGeometry,
} from "three";

import { type Craft, Holdings, type Ink, type Raised, board, chance, hash, hung, painted, set } from "./art3d.ts";
import type { Palette } from "./colours.ts";
import type { Landmark, Link, Plan, Standing } from "./landmarks.ts";

const FONT = (size: number) => `700 ${size}px "Palatino Linotype", Palatino, P052, "Book Antiqua", Georgia, serif`;
const GILT = "#d9ae5c";
const PARCHMENT = "#f3e4bd";
const NIGHT = "#0b0d13";
/** How far apart the columns of the hall stand, and how high. */
const BAY = 7;
const TALL = 13;

/** Rough stone, darker in its pits. */
function stone(ink: Ink, size: number, base: readonly [number, number, number], seed: number): void {
  const falls = chance(seed);
  ink.fillStyle = `rgb(${base.join()})`;
  ink.fillRect(0, 0, size, size);
  for (let nth = 0; nth < size * 9; nth++) {
    const light = falls() > 0.5;
    ink.fillStyle = light ? `rgba(255,244,220,${falls() * 0.055})` : `rgba(0,0,0,${falls() * 0.16})`;
    const wide = 1 + falls() * falls() * 22;
    ink.fillRect(falls() * size, falls() * size, wide, 1 + falls() * wide * 0.6);
  }
}

/** The floor: slabs of basalt, no two quite alike, with the light caught along their edges. */
function flags(ink: Ink): void {
  stone(ink, 1024, [92, 90, 92], 11);
  const falls = chance(23);
  const high = 128;
  for (let row = 0; row < 8; row++) {
    let x = row % 2 === 0 ? 0 : -96;
    while (x < 1024) {
      const wide = 160 + Math.floor(falls() * 3) * 32;
      ink.fillStyle = `rgba(${falls() > 0.5 ? "20,18,22" : "150,138,120"},${falls() * 0.2})`;
      ink.fillRect(x, row * high, wide, high);
      ink.fillStyle = "rgba(255,240,210,0.13)";
      ink.fillRect(x + 4, row * high + 4, wide - 8, 3);
      ink.fillStyle = "rgba(8,8,10,0.85)";
      ink.fillRect(x, row * high, 5, high);
      ink.fillRect(x, row * high, wide, 5);
      if (falls() > 0.7) {
        // A crack across it.
        ink.strokeStyle = "rgba(6,6,8,0.7)";
        ink.lineWidth = 2.5;
        ink.beginPath();
        let [cx, cy] = [x + falls() * wide, row * high];
        ink.moveTo(cx, cy);
        for (let step = 0; step < 5; step++) ink.lineTo((cx += (falls() - 0.5) * 60), (cy += high / 5));
        ink.stroke();
      }
      x += wide;
    }
  }
}

/** A window with the moon behind it: panes between bars of lead, blue below and gold at the heart. */
function rose(ink: Ink): void {
  const middle = 512;
  ink.fillStyle = "#050609";
  ink.fillRect(0, 0, 1024, 1024);
  const falls = chance(5);
  const glass = (from: number, to: number, parts: number, colours: readonly string[], turned = 0) => {
    for (let nth = 0; nth < parts; nth++) {
      const [start, end] = [((nth + turned) * Math.PI * 2) / parts + 0.02, ((nth + 1 + turned) * Math.PI * 2) / parts - 0.02];
      ink.fillStyle = colours[nth % colours.length] as string;
      ink.globalAlpha = 0.72 + falls() * 0.28;
      ink.beginPath();
      ink.arc(middle, middle, to, start, end);
      ink.arc(middle, middle, from, end, start, true);
      ink.closePath();
      ink.fill();
    }
    ink.globalAlpha = 1;
  };
  glass(392, 500, 32, ["#3a5f9e", "#6b93cf", "#2b4a86"]);
  glass(262, 380, 16, ["#7fa6dc", "#43689f", "#a9c6ea", "#36578f"], 0.5);
  glass(120, 250, 16, ["#4c74b2", "#c9a35a", "#6f97d2", "#8fb2e4"]);
  glass(30, 108, 8, ["#f0cd84", "#d9a94f"], 0.5);
  ink.strokeStyle = "#07080c";
  ink.lineWidth = 13;
  for (let nth = 0; nth < 16; nth++) {
    const turn = (nth * Math.PI) / 8;
    // A petal of tracery in each part of the wheel.
    ink.beginPath();
    ink.arc(middle + Math.cos(turn) * 318, middle + Math.sin(turn) * 318, 62, 0, Math.PI * 2);
    ink.stroke();
    ink.beginPath();
    ink.moveTo(middle + Math.cos(turn) * 112, middle + Math.sin(turn) * 112);
    ink.lineTo(middle + Math.cos(turn) * 256, middle + Math.sin(turn) * 256);
    ink.stroke();
  }
  for (const ring of [112, 256, 386, 504]) {
    ink.beginPath();
    ink.arc(middle, middle, ring, 0, Math.PI * 2);
    ink.stroke();
  }
}

/** A narrow window with a pointed head. */
function lancet(ink: Ink): void {
  const falls = chance(9);
  ink.clearRect(0, 0, 128, 512);
  ink.save();
  ink.beginPath();
  ink.moveTo(8, 512);
  ink.lineTo(8, 130);
  ink.quadraticCurveTo(12, 50, 64, 6);
  ink.quadraticCurveTo(116, 50, 120, 130);
  ink.lineTo(120, 512);
  ink.closePath();
  ink.clip();
  for (let x = 0; x < 4; x++) for (let y = 0; y < 16; y++) {
    ink.fillStyle = ["#33568f", "#5880bd", "#27447a", "#86aadb", "#4a70ab"][Math.floor(falls() * 5)] as string;
    ink.fillRect(x * 32, y * 32, 32, 32);
  }
  ink.fillStyle = "#07080c";
  for (let x = 0; x <= 4; x++) ink.fillRect(x * 32 - 2, 0, 4, 512);
  for (let y = 0; y <= 16; y++) ink.fillRect(0, y * 32 - 2, 128, 4);
  ink.fillRect(60, 0, 8, 512);
  ink.restore();
}

/** Fire as it is seen for a moment: white at its heart and gone at its edge. */
function fire(ink: Ink): void {
  const glow = ink.createRadialGradient(64, 176, 4, 64, 150, 74);
  [["rgba(255,250,224,1)", 0], ["rgba(255,205,104,0.95)", 0.25], ["rgba(255,128,32,0.6)", 0.58], ["rgba(160,36,6,0)", 1]].forEach(([colour, at]) => glow.addColorStop(at as number, colour as string));
  ink.clearRect(0, 0, 128, 256);
  ink.fillStyle = glow;
  ink.beginPath();
  ink.moveTo(64, 6);
  ink.bezierCurveTo(76, 78, 122, 118, 108, 190);
  ink.bezierCurveTo(100, 236, 28, 236, 20, 190);
  ink.bezierCurveTo(8, 118, 54, 84, 64, 6);
  ink.fill();
}

function halo(ink: Ink): void {
  const glow = ink.createRadialGradient(64, 64, 0, 64, 64, 64);
  [["rgba(255,255,255,1)", 0], ["rgba(255,255,255,0.35)", 0.3], ["rgba(255,255,255,0)", 1]].forEach(([colour, at]) => glow.addColorStop(at as number, colour as string));
  ink.clearRect(0, 0, 128, 128);
  ink.fillStyle = glow;
  ink.fillRect(0, 0, 128, 128);
}

/** Letters nobody reads, cut one under another. */
function runes(ink: Ink, w: number, h: number, seed: number, colour: string): void {
  const falls = chance(seed);
  ink.strokeStyle = colour;
  ink.lineWidth = Math.max(3, w * 0.06);
  ink.lineCap = "round";
  for (let y = w * 0.6; y < h - w * 0.4; y += w * 0.95) {
    const spot = () => [w * (0.24 + Math.floor(falls() * 3) * 0.26), y + (Math.floor(falls() * 3) - 1) * w * 0.3] as const;
    ink.beginPath();
    ink.moveTo(w / 2, y - w * 0.34);
    ink.lineTo(w / 2, y + w * 0.34);
    for (let stroke = 0; stroke < 2; stroke++) {
      ink.moveTo(...spot());
      ink.lineTo(...spot());
    }
    ink.stroke();
  }
}

/** A column with flutes: a cylinder drawn in along its height. */
function fluted(radius: number, height: number): BufferGeometry {
  const shape = new CylinderGeometry(radius * 0.94, radius, height, 72, 1);
  const at = shape.getAttribute("position");
  for (let nth = 0; nth < at.count; nth++) {
    const [x, z] = [at.getX(nth), at.getZ(nth)];
    const far = Math.hypot(x, z);
    if (far < 0.01) continue;
    const drawn = 1 - 0.1 * Math.abs(Math.sin(Math.atan2(z, x) * 9)) ** 0.7;
    at.setX(nth, x * drawn);
    at.setZ(nth, z * drawn);
  }
  shape.computeVertexNormals();
  return shape;
}

/** A pointed arch from one column to the next, its feet at nothing high. */
function arch(width: number, height: number, thick: number, deep: number): BufferGeometry {
  const half = width / 2;
  const line = (inset: number): readonly [number, number][] => Array.from({ length: 25 }, (_, nth) => {
    const part = nth / 12 - 1;
    // Two arcs that meet in a point.
    const reach = half - inset;
    const rise = Math.sqrt(Math.max(0, 4 - (Math.abs(part) + 1) ** 2)) / Math.sqrt(3);
    return [part * reach, (height - inset * 1.4) * rise] as [number, number];
  });
  const shape = new Shape();
  line(0).forEach(([x, y], nth) => (nth === 0 ? shape.moveTo(x, y) : shape.lineTo(x, y)));
  [...line(thick)].reverse().forEach(([x, y]) => shape.lineTo(x, y));
  const made = new ExtrudeGeometry(shape, { depth: deep, bevelEnabled: false });
  made.translate(0, 0, -deep / 2);
  return made;
}

export function citadel(scene: Scene): Craft {
  const kept = new Holdings();
  scene.background = new Color(NIGHT);
  const fog = new FogExp2(NIGHT, 0.014);
  scene.fog = fog;

  const rough = kept.add(painted(512, 512, (ink) => stone(ink, 512, [150, 143, 132], 3)));
  rough.wrapS = rough.wrapT = RepeatWrapping;
  const floor = kept.add(painted(1024, 1024, flags));
  floor.wrapS = floor.wrapT = RepeatWrapping;
  const flame = kept.add(painted(128, 256, fire));
  const glow = kept.add(painted(128, 128, halo));

  const grey = kept.add(new MeshStandardMaterial({ map: rough, color: "#a39c90", bumpMap: rough, bumpScale: 1.4, roughness: 0.92 }));
  const obsidian = kept.add(new MeshStandardMaterial({ map: rough, color: "#3c3d47", roughness: 0.34, metalness: 0.25 }));
  const gilt = kept.add(new MeshStandardMaterial({ color: GILT, roughness: 0.32, metalness: 0.55, emissive: new Color("#6b4714"), emissiveIntensity: 0.55 }));
  const iron = kept.add(new MeshStandardMaterial({ color: "#26262b", roughness: 0.6, metalness: 0.6 }));
  const page = kept.add(new MeshStandardMaterial({ color: PARCHMENT, roughness: 0.85, emissive: new Color("#8a6a34"), emissiveIntensity: 0.4 }));
  const wax = kept.add(new MeshStandardMaterial({ color: "#efdfb8", emissive: new Color("#a5702c"), emissiveIntensity: 0.7, roughness: 0.8 }));
  const shines = (colour: string, opacity: number, map = glow) => new SpriteMaterial({ map, color: colour, transparent: true, opacity, blending: AdditiveBlending, depthWrite: false });
  const flares = kept.add(shines("#ffd9a0", 0.95, flame));
  const warm = kept.add(shines("#ff9a3c", 0.5));

  // The moon stands behind one side, and what faces away from the fires is edged in it.
  const moon = kept.add(new DirectionalLight("#9dbcf2", 1.5));
  moon.castShadow = true;
  moon.shadow.mapSize.set(2048, 2048);
  moon.shadow.bias = -0.0008;
  moon.shadow.normalBias = 0.04;
  const overhead = new PointLight("#ffb765", 260, 60, 1.7);
  scene.add(new HemisphereLight("#5a6f9c", "#3b2a1c", 0.85), moon, moon.target, overhead);

  /** A few fires light what is around them. The rest only burn. */
  const fires: { light: PointLight; full: number; seed: number }[] = [{ light: overhead, full: 260, seed: 3 }];
  const flickers: { sprite: Sprite; wide: number; high: number; seed: number }[] = [];
  let hall: { group: Group; holdings: Holdings } | undefined;
  let embers: { points: Points; ground: number; seeds: Float32Array } | undefined;

  const solid = (shape: BufferGeometry, material: Material, x = 0, y = 0, z = 0): Mesh => {
    const mesh = new Mesh(shape, material);
    mesh.position.set(x, y, z);
    mesh.castShadow = mesh.receiveShadow = true;
    return mesh;
  };
  const box = (holdings: Holdings, w: number, h: number, d: number, material: Material, x = 0, y = 0, z = 0): Mesh => solid(holdings.once(`${w}x${h}x${d}`, () => new BoxGeometry(w, h, d)), material, x, y, z);
  /** A light in the air. Nothing a pointer meets. */
  const air = (material: SpriteMaterial, w: number, h: number, x: number, y: number, z: number): Sprite => {
    const sprite = new Sprite(material);
    sprite.scale.set(w, h, 1);
    sprite.position.set(x, y, z);
    sprite.raycast = () => {};
    return sprite;
  };
  const burns = (group: Group, x: number, y: number, z: number, wide: number, high: number): { sprite: Sprite; wide: number; high: number; seed: number } => {
    const sprite = air(flares, wide, high, x, y, z);
    group.add(sprite, air(warm, wide * 3.4, wide * 3.4, x, y - high * 0.1, z));
    return { sprite, wide, high, seed: x * 7 + z * 3 };
  };
  const flicker = (at: number, seed: number) => 0.86 + 0.09 * Math.sin(at * 9.1 + seed) + 0.07 * Math.sin(at * 15.7 + seed * 2.3);
  const dance = ({ sprite, wide, high, seed }: { sprite: Sprite; wide: number; high: number; seed: number }, at: number) => sprite.scale.set(wide * (1.02 - 0.12 * Math.sin(at * 11 + seed)), high * flicker(at, seed), 1);

  /** A plate of dark metal with a name cut and gilded in it, which turns to whoever looks. */
  const plate = (of: Landmark, holdings: Holdings, y: number, width = 5.2): Group => {
    const high = width * 0.25;
    const [w, h] = [Math.round(width * 120), Math.round(high * 120)];
    const face = board(holdings, painted(w, h, (ink) => {
      ink.fillStyle = "#17161a";
      ink.fillRect(0, 0, w, h);
      ink.strokeStyle = GILT;
      ink.lineWidth = 7;
      ink.strokeRect(6, 6, w - 12, h - 12);
      ink.lineWidth = 2;
      ink.strokeRect(17, 17, w - 34, h - 34);
      ink.fillStyle = GILT;
      for (const x of [27, w - 27]) for (const y of [27, h - 27]) {
        ink.beginPath();
        ink.arc(x, y, 5, 0, Math.PI * 2);
        ink.fill();
      }
      ink.fillStyle = PARCHMENT;
      set(ink, of.title, { x: 46, y: 20, w: w - 92, h: h - 40 }, [62, 54, 46, 40, 34], FONT);
    }), width, high, new MeshBasicMaterial({ fog: false }));
    const back = solid(holdings.add(new BoxGeometry(width + 0.1, high + 0.1, 0.12)), gilt);
    face.position.z = 0.07;
    const group = new Group();
    group.add(back, face);
    group.position.y = y;
    return group;
  };

  const RAISES: Record<Landmark["form"], (of: Landmark, holdings: Holdings, palette: Palette) => Omit<Raised, "holdings">> = {
    // A stele, with the words cut in its face and letters down its sides.
    sign(of, holdings) {
      const group = new Group();
      const slab = new Group();
      slab.add(box(holdings, 3.5, 4.4, 0.5, obsidian, 0, 2.9), box(holdings, 3.7, 0.14, 0.62, gilt, 0, 5.12), box(holdings, 3.7, 0.14, 0.62, gilt, 0, 0.7));
      const face = board(holdings, painted(448, 560, (ink) => {
        stone(ink, 560, [44, 43, 50], hash(of.id));
        ink.strokeStyle = GILT;
        ink.lineWidth = 5;
        ink.strokeRect(16, 16, 416, 528);
        ink.save();
        runes(ink, 40, 560, hash(of.id), "#ffb84d");
        ink.translate(408, 0);
        runes(ink, 40, 560, hash(of.id) + 1, "#ffb84d");
        ink.restore();
        ink.fillStyle = PARCHMENT;
        set(ink, of.words || of.title, { x: 62, y: 44, w: 324, h: 472 }, [54, 46, 40, 34, 30], FONT);
      }), 3.36, 4.2, new MeshBasicMaterial({ color: "#f3e6d0" }));
      face.position.set(0, 2.9, 0.262);
      slab.add(face);
      group.add(box(holdings, 4.4, 0.35, 1.9, grey, 0, 0.17), box(holdings, 3.8, 0.3, 1.3, grey, 0, 0.5), slab);
      return { group, top: 5.4, faces: [slab] };
    },

    // A lectern of fluted stone with a book open on it.
    house(of, holdings) {
      const group = new Group();
      const drum = kept.once("lectern", () => fluted(0.85, 1.9));
      group.add(solid(kept.once("step", () => new CylinderGeometry(2.3, 2.5, 0.32, 8)), grey, 0, 0.16), solid(kept.once("step2", () => new CylinderGeometry(1.75, 1.9, 0.3, 8)), grey, 0, 0.47), solid(drum, grey, 0, 1.55), solid(kept.once("collar", () => new TorusGeometry(0.86, 0.1, 8, 32)), gilt, 0, 2.45));
      (group.children.at(-1) as Mesh).rotation.x = Math.PI / 2;
      const book = new Group();
      book.add(box(holdings, 3.5, 0.16, 2.3, obsidian, 0, 0), box(holdings, 3.62, 0.08, 2.42, gilt, 0, -0.08));
      const falls = chance(hash(of.id));
      for (const side of [-1, 1]) {
        const leaf = box(holdings, 1.62, 0.2, 2.06, page, side * 0.84, 0.17);
        leaf.rotation.z = side * 0.07;
        book.add(leaf);
        const face = board(holdings, painted(324, 412, (ink) => {
          ink.fillStyle = PARCHMENT;
          ink.fillRect(0, 0, 324, 412);
          ink.fillStyle = "rgba(120,80,30,0.16)";
          ink.fillRect(side < 0 ? 270 : 0, 0, 54, 412);
          ink.fillStyle = "#24140a";
          if (side < 0) {
            set(ink, of.title, { x: 28, y: 40, w: 262, h: 220 }, [46, 38, 32, 28], FONT);
            ink.fillStyle = "#9c3a1d";
            ink.fillRect(100, 284, 124, 4);
            ink.beginPath();
            ink.arc(162, 338, 24, 0, Math.PI * 2);
            ink.fill();
          } else if (of.words !== "" && of.words !== of.title) set(ink, of.words, { x: 34, y: 26, w: 258, h: 360 }, [30, 26, 23], FONT, "left");
          else for (let y = 46; y < 370; y += 26) ink.fillRect(36, y, 150 + falls() * 100, 5);
        }), 1.56, 1.98, new MeshStandardMaterial({ roughness: 0.9, emissive: new Color("#b08a50"), emissiveIntensity: 0.6 }));
        // The page itself is lit, and what is written on it stays dark.
        (face.material as MeshStandardMaterial).emissiveMap = (face.material as MeshStandardMaterial).map;
        face.rotation.x = -Math.PI / 2;
        face.position.set(side * 0.84, 0.29, 0);
        const tilt = new Group();
        tilt.rotation.z = side * 0.07;
        tilt.add(face);
        book.add(tilt);
      }
      book.position.set(0, 2.95, 0.12);
      book.rotation.x = 0.62;
      group.add(solid(kept.once("rest", () => new BoxGeometry(2.1, 0.3, 1.3)), grey, 0, 2.62), book);
      // Candles that were lit for whoever reads.
      const lit = new Group();
      const wicks = [[-2, 0.7, 0.6], [-1.7, 0.45, 1.1], [2, 0.6, 0.7], [1.65, 0.85, 1.05]].map(([x = 0, high = 0, z = 0]) => {
        lit.add(solid(kept.once(`wax${high}`, () => new CylinderGeometry(0.12, 0.14, high, 10)), wax, x, 0.32 + high / 2, z));
        return burns(lit, x, 0.32 + high + 0.17, z, 0.2, 0.46);
      });
      const face = plate(of, holdings, 5.1);
      group.add(lit, face);
      return { group, top: 5.8, faces: [face], moves: (at) => wicks.forEach((wick) => dance(wick, at)) };
    },

    // An altar whose fire says how the control is set.
    bench(of, holdings, palette) {
      const group = new Group();
      group.add(box(holdings, 5, 0.36, 3.6, grey, 0, 0.18), box(holdings, 4.2, 0.34, 2.8, grey, 0, 0.52), box(holdings, 3.4, 1.3, 1.9, obsidian, 0, 1.33), box(holdings, 3.9, 0.26, 2.3, obsidian, 0, 2.1), box(holdings, 3.5, 0.08, 2, gilt, 0, 1.94));
      const sigil = board(holdings, painted(256, 96, (ink) => {
        ink.clearRect(0, 0, 256, 96);
        ink.save();
        ink.translate(256, 0);
        ink.rotate(Math.PI / 2);
        runes(ink, 96, 256, hash(of.id), "#ffcf7a");
        ink.restore();
      }), 2.8, 1.05, new MeshBasicMaterial({ transparent: true, depthWrite: false }));
      sigil.position.set(0, 1.33, 0.965);
      group.add(sigil);
      const dial = of.dial ?? { press: true };
      const isLit = "on" in dial ? dial.on : true;
      const colour = "on" in dial && !dial.on ? palette.theme("gray") : "level" in dial ? "#7fc4ff" : "on" in dial ? "#8ee6a0" : "#ffb347";
      const ember = holdings.add(new MeshStandardMaterial({ color: colour, emissive: new Color(colour), emissiveIntensity: isLit ? 1.1 : 0.05, roughness: 0.4 }));
      const wicks: ReturnType<typeof burns>[] = [];
      if ("level" in dial) {
        // A gem on a rail, as far along as the slider is.
        group.add(box(holdings, 3, 0.1, 0.24, gilt, 0, 2.32));
        const gem = solid(holdings.add(new OctahedronGeometry(0.34)), ember, -1.4 + dial.level * 2.8, 2.62);
        group.add(gem, air(holdings.add(shines(colour, 0.6)), 2.2, 2.2, gem.position.x, 2.62, 0));
      } else {
        group.add(solid(kept.once("bowl", () => new CylinderGeometry(0.72, 0.4, 0.42, 20)), gilt, 0, 2.44), solid(holdings.add(new CylinderGeometry(0.6, 0.6, 0.08, 20)), ember, 0, 2.64));
        if (isLit) {
          const tint = holdings.add(shines(colour, 0.95, flame));
          const sprite = air(tint, 1.1, 1.9, 0, 3.4, 0);
          group.add(sprite, air(holdings.add(shines(colour, 0.45)), 4.4, 4.4, 0, 3.1, 0));
          wicks.push({ sprite, wide: 1.1, high: 1.9, seed: hash(of.id) % 9 });
        }
      }
      const face = plate(of, holdings, 5, 4.6);
      group.add(face);
      return { group, top: 5.7, faces: [face], moves: (at) => wicks.forEach((wick) => dance(wick, at)) };
    },

    // A monolith with a gilded frame, and in it what the item shows.
    frame(of, holdings) {
      const group = new Group();
      group.add(box(holdings, 6.4, 0.4, 2.2, grey, 0, 0.2), box(holdings, 5.8, 0.3, 1.6, grey, 0, 0.55), box(holdings, 5.3, 6.1, 0.7, obsidian, 0, 3.7), box(holdings, 5.5, 0.16, 0.86, gilt, 0, 6.82), box(holdings, 5.5, 0.16, 0.86, gilt, 0, 0.76));
      for (const x of [-2.66, 2.66]) group.add(box(holdings, 0.16, 6.1, 0.86, gilt, x, 3.7));
      const art = (ink: Ink) => {
        stone(ink, 680, [28, 28, 34], hash(of.id));
        ink.strokeStyle = GILT;
        ink.lineWidth = 4;
        ink.strokeRect(20, 20, 560, 640);
        ink.fillStyle = GILT;
        set(ink, of.title, { x: 50, y: 40, w: 500, h: 108 }, [60, 50, 42, 36], FONT);
        ink.fillRect(180, 160, 240, 4);
        hung(ink, of, { x: 56, y: 192, w: 488, h: 430 }, { ink: PARCHMENT, quiet: "#cfae6c", mark: "#e0a640" }, FONT);
      };
      for (const turn of [0, Math.PI]) {
        const face = board(holdings, painted(600, 680, art), 5, 5.66, new MeshBasicMaterial({ color: "#fbf0dc" }));
        face.position.set(0, 3.74, turn === 0 ? 0.36 : -0.36);
        face.rotation.y = turn;
        group.add(face);
      }
      const wicks = [-2.9, 2.9].map((x) => {
        group.add(solid(kept.once("wax0.85", () => new CylinderGeometry(0.12, 0.14, 0.85, 10)), wax, x, 0.82, 0.7));
        return burns(group, x, 1.42, 0.7, 0.24, 0.5);
      });
      return { group, top: 7.1, faces: [], moves: (at) => wicks.forEach((wick) => dance(wick, at)) };
    },

    // A stone of light over a pedestal, within a ring that turns.
    crystal(of, holdings) {
      const group = new Group();
      group.add(solid(kept.once("step", () => new CylinderGeometry(2.3, 2.5, 0.32, 8)), grey, 0, 0.16), solid(kept.once("lectern", () => fluted(0.85, 1.9)), grey, 0, 1.25), solid(kept.once("dish", () => new CylinderGeometry(1.15, 0.8, 0.3, 24)), gilt, 0, 2.3));
      const gem = solid(holdings.add(new OctahedronGeometry(0.85)), holdings.add(new MeshStandardMaterial({ color: "#cfe4ff", emissive: new Color("#5f8fd8"), emissiveIntensity: 1, roughness: 0.15, flatShading: true })), 0, 3.9);
      gem.scale.y = 1.5;
      const ring = solid(holdings.add(new TorusGeometry(1.45, 0.05, 8, 64)), gilt, 0, 3.9);
      const face = plate(of, holdings, 6.3, 4.6);
      group.add(gem, ring, face, air(holdings.add(shines("#7fb0ff", 0.55)), 5.4, 5.4, 0, 3.9, 0));
      return {
        group,
        top: 7,
        faces: [face],
        moves(at) {
          gem.rotation.y = at * 0.4;
          gem.position.y = 3.9 + Math.sin(at * 1.1) * 0.12;
          ring.rotation.set(1.25 + Math.sin(at * 0.5) * 0.25, at * 0.3, 0);
        },
      };
    },

    // What was said, on a tablet that hangs in the air of the nave.
    light(of, holdings) {
      const group = new Group();
      const tablet = new Group();
      const face = board(holdings, painted(480, 260, (ink) => {
        ink.fillStyle = "#2a1f10";
        ink.fillRect(0, 0, 480, 260);
        ink.fillStyle = "rgba(255,190,90,0.13)";
        ink.fillRect(10, 10, 460, 240);
        ink.strokeStyle = GILT;
        ink.lineWidth = 5;
        ink.strokeRect(9, 9, 462, 242);
        ink.fillStyle = "#ffc765";
        set(ink, of.title, { x: 34, y: 26, w: 412, h: 48 }, [40, 34], FONT, "left");
        ink.fillStyle = PARCHMENT;
        set(ink, of.words, { x: 34, y: 82, w: 412, h: 152 }, [34, 30, 26], FONT, "left");
      }), 3.3, 1.79, new MeshBasicMaterial());
      face.position.z = 0.09;
      tablet.add(solid(holdings.add(new BoxGeometry(3.42, 1.9, 0.16)), gilt), face);
      const phase = hash(of.id) % 7;
      tablet.position.y = 2.3;
      group.add(solid(kept.once("foot", () => new CylinderGeometry(0.7, 0.85, 0.24, 8)), grey, 0, 0.12), solid(kept.once("coal", () => new CylinderGeometry(0.42, 0.42, 0.06, 16)), wax, 0, 0.27), air(warm, 4.6, 3.6, 0, 1.5, -0.3), tablet);
      return { group, top: 3.4, heart: 2.3, faces: [tablet], moves: (at) => void (tablet.position.y = 2.3 + Math.sin(at * 1.2 + phase) * 0.1) };
    },
  };

  // ── the hall ─────────────────────────────────────────────────

  function lay(plan: Plan, links: readonly Link[]): void {
    if (hall) {
      scene.remove(hall.group);
      hall.holdings.dispose();
    }
    const holdings = new Holdings();
    const group = new Group();
    hall = { group, holdings };
    fires.length = 1;
    flickers.length = 0;
    const { half } = plan;
    const side = half.x + 5;
    const back = -half.z - 6;
    const falls = chance(4729);

    // The floor goes on into the dark, past the furthest wall there is. Its slabs are the same size however far it goes.
    const paving = Math.max(half.x, half.z) * 2 + 160;
    floor.repeat.setScalar(paving / 10);
    const paved = new Mesh(holdings.add(new PlaneGeometry(paving, paving)), kept.once("paved", () => new MeshStandardMaterial({ map: floor, bumpMap: floor, bumpScale: 2.2, color: "#b3aca4", roughness: 0.62, metalness: 0.12 })));
    paved.rotation.x = -Math.PI / 2;
    paved.receiveShadow = true;
    group.add(paved);

    // Columns down both sides and across the end, joined by pointed arches. Toward whoever comes in they have fallen.
    const bays = Math.max(3, Math.ceil((half.z * 2 + 6) / BAY));
    const across = Math.max(2, Math.round((side * 2) / BAY));
    const wide = (side * 2) / across;
    const spots: { x: number; z: number; high: number }[] = [];
    for (let bay = 0; bay <= bays; bay++) for (const x of [-side, side]) spots.push({ x, z: back + bay * BAY, high: bay < bays - 1 ? TALL : bay === bays - 1 ? TALL * (0.45 + falls() * 0.2) : 1.4 + falls() * 2 });
    for (let nth = 1; nth < across; nth++) spots.push({ x: -side + nth * wide, z: back, high: TALL });
    const column = holdings.add(fluted(0.95, 1));
    const [shafts, feet, heads] = [new InstancedMesh(column, grey, spots.length), new InstancedMesh(holdings.add(new BoxGeometry(2.7, 0.7, 2.7)), grey, spots.length), new InstancedMesh(holdings.add(new CylinderGeometry(1.55, 0.95, 1, 8)), grey, spots.length)];
    const put = new Matrix4();
    spots.forEach(({ x, z, high }, nth) => {
      shafts.setMatrixAt(nth, put.makeScale(1, high, 1).setPosition(x, high / 2, z));
      feet.setMatrixAt(nth, put.makeTranslation(x, 0.35, z));
      heads.setMatrixAt(nth, put.makeScale(1, high === TALL ? 1 : 0.001, 1).setPosition(x, high === TALL ? TALL + 0.2 : 0.3, z));
    });
    for (const made of [shafts, feet, heads]) {
      made.castShadow = made.receiveShadow = true;
      holdings.add(made);
      group.add(made);
    }
    const span = holdings.add(arch(BAY, 4.6, 0.75, 1.3));
    for (let bay = 0; bay < bays - 2; bay++) for (const x of [-side, side]) {
      const made = solid(span, grey, x, TALL + 0.6, back + (bay + 0.5) * BAY);
      made.rotation.y = Math.PI / 2;
      group.add(made);
    }
    const far = holdings.add(arch(wide, 4.6, 0.75, 1.3));
    for (let nth = 0; nth < across; nth++) group.add(solid(far, grey, -side + (nth + 0.5) * wide, TALL + 0.6, back));

    // The end wall, with its great window over the arches and narrow ones beside it.
    const wall = solid(holdings.add(new BoxGeometry(side * 2 + 26, 34, 1.4)), kept.once("wall", () => new MeshStandardMaterial({ map: rough, color: "#5b5964", roughness: 0.95 })), 0, 17, back - 6);
    group.add(wall);
    const across_ = Math.min(9.5, side * 0.62);
    const window = new Mesh(holdings.add(new CircleGeometry(across_, 64)), holdings.add(new MeshBasicMaterial({ map: holdings.add(painted(1024, 1024, rose)), fog: false })));
    window.position.set(0, 6.5 + across_, back - 5.25);
    const rim = solid(holdings.add(new TorusGeometry(across_ + 0.35, 0.5, 10, 64)), grey, 0, 6.5 + across_, back - 5.2);
    group.add(window, rim, air(holdings.add(shines("#6f9be0", 0.34)), across_ * 4.2, across_ * 4.2, 0, 6.5 + across_, back - 4.6));
    const narrow = holdings.add(new MeshBasicMaterial({ map: holdings.add(painted(128, 512, lancet)), transparent: true, fog: false }));
    const pane = holdings.add(new PlaneGeometry(2.3, 9.2));
    for (const x of [-1, 1]) for (const step of [0, 1]) {
      const made = new Mesh(pane, narrow);
      made.position.set(x * (across_ + 3.4 + step * 3.6), 9, back - 5.25);
      group.add(made);
    }

    // The way in: a dark cloth with a gilded edge, up to where the items stand.
    const length = plan.half.z + 12 - Math.min(plan.gate - 3, plan.half.z);
    const cloth = new Mesh(holdings.add(new PlaneGeometry(3.4, length)), holdings.add(new MeshStandardMaterial({ roughness: 0.95, map: holdings.add(painted(128, 256, (ink) => {
      ink.fillStyle = "#5c1a17";
      ink.fillRect(0, 0, 128, 256);
      ink.fillStyle = "#c2923e";
      for (const x of [6, 116]) ink.fillRect(x, 0, 6, 256);
      ink.globalAlpha = 0.5;
      ink.save();
      ink.translate(40, 0);
      runes(ink, 48, 256, 71, "#c2923e");
      ink.restore();
    })) })));
    cloth.rotation.x = -Math.PI / 2;
    cloth.position.set(0, 0.02, plan.gate - 3 + length / 2);
    cloth.receiveShadow = true;
    group.add(cloth);

    // What is joined on the canvas is joined by a line of light in the floor.
    const thread = kept.once("thread", () => new MeshBasicMaterial({ color: "#ffb545", transparent: true, opacity: 0.6, blending: AdditiveBlending, depthWrite: false }));
    for (const { from, to } of links) {
      const [one, other] = [plan.places.get(from), plan.places.get(to)];
      if (!one || !other) continue;
      const [dx, dz] = [other.x - one.x, other.z - one.z];
      const made = new Mesh(holdings.add(new PlaneGeometry(Math.hypot(dx, dz), 0.16)), thread);
      made.rotation.set(-Math.PI / 2, 0, -Math.atan2(dz, dx));
      made.position.set((one.x + other.x) / 2, 0.05, (one.z + other.z) / 2);
      group.add(made);
    }

    // Braziers by the way in, and along the sides.
    const stands = [[-8, plan.gate + 1], [8, plan.gate + 1], [-side + 2.6, back + BAY * 0.5], [side - 2.6, back + BAY * 0.5], [-side + 2.6, back + BAY * 2.5], [side - 2.6, back + BAY * 2.5]] as const;
    stands.forEach(([x, z], nth) => {
      const brazier = new Group();
      brazier.add(solid(kept.once("bowl2", () => new CylinderGeometry(0.95, 0.5, 0.7, 12)), iron, 0, 2.35), solid(kept.once("rim2", () => new CylinderGeometry(1.02, 1.02, 0.12, 12)), gilt, 0, 2.72), solid(kept.once("coal2", () => new CylinderGeometry(0.85, 0.85, 0.1, 12)), wax, 0, 2.76));
      for (let leg = 0; leg < 3; leg++) {
        const turn = (leg * Math.PI * 2) / 3 + 0.5;
        const made = solid(kept.once("leg", () => new CylinderGeometry(0.07, 0.09, 2.5, 8)), iron, Math.sin(turn) * 0.5, 1.15, Math.cos(turn) * 0.5);
        made.rotation.set(Math.cos(turn) * -0.24, 0, Math.sin(turn) * 0.24);
        brazier.add(made);
      }
      brazier.position.set(x, 0, z);
      flickers.push(burns(brazier, 0, 3.75, 0, 1.5, 2.5), burns(brazier, 0.25, 3.45, 0.2, 1, 1.7));
      if (nth < 4) {
        const light = new PointLight("#ff9440", 150, 26, 1.8);
        light.position.set(0, 4, 0);
        brazier.add(light);
        fires.push({ light, full: 150, seed: nth * 2.7 });
      }
      group.add(brazier);
    });
    overhead.position.set(0, 11, Math.min(4, half.z * 0.3));

    // What fell from the roof lies where nobody walks.
    for (let nth = 0; nth < 26; nth++) {
      const made = solid(holdings.once("rubble", () => new BoxGeometry(1, 1, 1)), grey);
      const size = 0.25 + falls() * falls() * 1.5;
      made.scale.set(size * (0.8 + falls()), size * 0.7, size);
      made.position.set((falls() > 0.5 ? 1 : -1) * (side + 0.4 + falls() * 5), size * 0.28, back + falls() * (half.z * 2 + 14));
      made.rotation.set(falls() * 0.5, falls() * 3, falls() * 0.5);
      group.add(made);
    }

    const count = 170;
    const [at, seeds] = [new Float32Array(count * 3), new Float32Array(count * 2)];
    for (let nth = 0; nth < count; nth++) {
      const [x, z] = stands[nth % stands.length] as readonly [number, number];
      at.set([x + (falls() - 0.5) * 7, falls() * 12, z + (falls() - 0.5) * 7], nth * 3);
      seeds.set([falls() * 12, 0.5 + falls()], nth * 2);
    }
    const shape = holdings.add(new BufferGeometry());
    shape.setAttribute("position", new Float32BufferAttribute(at, 3));
    const points = new Points(shape, kept.once("ember", () => new PointsMaterial({ map: glow, color: "#ffb055", size: 0.26, transparent: true, opacity: 0.9, blending: AdditiveBlending, depthWrite: false })));
    embers = { points, ground: 3, seeds };
    group.add(points);
    scene.add(group);

    const reach = Math.max(half.x, half.z) + 12;
    moon.position.set(-reach * 0.9, reach * 1.3, back * 0.7);
    Object.assign(moon.shadow.camera, { left: -reach, right: reach, top: reach, bottom: -reach, near: 1, far: reach * 4 });
    moon.shadow.camera.updateProjectionMatrix();
  }

  return {
    view: { azimuth: 0.2, polar: 1.12 },
    lay,
    key: ({ id, form, title, words, dial, rows, series, picture }, palette) => JSON.stringify([id, form, title, words, dial, dial && "on" in dial && !dial.on ? palette.theme("gray") : "", rows, series, picture?.of]),
    raise(of, palette) {
      const holdings = new Holdings();
      return { ...RAISES[of.form](of, holdings, palette), holdings };
    },

    // Someone who is here in spirit: a cloak of light in their own colour.
    person({ name, colour }: Standing) {
      const holdings = new Holdings();
      const group = new Group();
      const figure = new Group();
      const light = new Color(colour).lerp(new Color("#ffffff"), 0.12);
      const veil = holdings.add(new MeshBasicMaterial({ color: light, transparent: true, opacity: 0.26, blending: AdditiveBlending, depthWrite: false }));
      const core = holdings.add(new MeshBasicMaterial({ color: light, transparent: true, opacity: 0.32, blending: AdditiveBlending, depthWrite: false }));
      const part = (shape: BufferGeometry, material: Material, y: number) => {
        const made = new Mesh(holdings.add(shape), material);
        made.position.y = y;
        figure.add(made);
      };
      part(new CylinderGeometry(0.3, 0.78, 2, 20, 1, true), veil, 1.15);
      part(new CylinderGeometry(0.2, 0.5, 1.8, 16, 1, true), core, 1.1);
      part(new CylinderGeometry(0.02, 0.4, 0.75, 20, 1, true), veil, 2.42);
      part(new OctahedronGeometry(0.24, 2), core, 2.2);
      figure.add(air(holdings.add(shines(`#${light.getHexString()}`, 0.42)), 3.4, 4.2, 0, 1.5, 0));
      const tag = board(holdings, painted(360, 92, (ink) => {
        ink.fillStyle = "rgba(14,13,16,0.86)";
        ink.fillRect(0, 0, 360, 92);
        ink.fillStyle = `#${light.getHexString()}`;
        ink.fillRect(0, 84, 360, 8);
        set(ink, name, { x: 16, y: 8, w: 328, h: 72 }, [48, 40, 34, 28], FONT);
      }), 2.6, 0.66, new MeshBasicMaterial({ transparent: true, fog: false }));
      tag.position.y = 3.35;
      group.add(figure, tag);
      return { group, holdings, top: 3.7, faces: [tag], moves: (at) => void (figure.position.y = 0.14 + Math.sin(at * 1.4 + name.length) * 0.09) };
    },

    moves(at, far) {
      for (const { light, full, seed } of fires) light.intensity = full * (0.8 + 0.2 * flicker(at, seed));
      for (const one of flickers) dance(one, at);
      if (embers) {
        const spots = embers.points.geometry.getAttribute("position");
        for (let nth = 0; nth < spots.count; nth++) spots.setY(nth, embers.ground + ((at * (embers.seeds[nth * 2 + 1] as number) + (embers.seeds[nth * 2] as number)) % 11));
        spots.needsUpdate = true;
      }
      // The night is as deep behind the hall from wherever it is seen.
      fog.density = 0.55 / (far + 24);
    },

    dispose() {
      hall?.holdings.dispose();
      kept.dispose();
    },
  };
}
