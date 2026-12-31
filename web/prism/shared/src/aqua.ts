// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Aqua as it is drawn, on the kernel's pages and on the application's alike,
// and what every drawing of theirs is made with. Its colours are roles of the
// page it stands on. This folder is the one place both read from. It imports
// nothing.

const SVG = "http://www.w3.org/2000/svg";

/** One element of a drawing, with its attributes. */
export function shape<Tag extends keyof SVGElementTagNameMap>(tag: Tag, attributes: Record<string, string>): SVGElementTagNameMap[Tag] {
  const element = document.createElementNS(SVG, tag);
  for (const [name, value] of Object.entries(attributes)) element.setAttribute(name, value);
  return element;
}

/** A drawing that says nothing to a screen reader: what it stands beside says it. */
export function drawing(viewBox: string, className: string): SVGSVGElement {
  return shape("svg", { viewBox, class: className, "aria-hidden": "true", focusable: "false" });
}

/** Aqua's hat, as it sits on the whole of it. */
const itsHat = (): SVGElement[] => [
  shape("path", {
    d: "M106.3 52.6C110.5 56.5 115.5 58.6 119.8 58.7C123.6 50.6 131 44.6 141.5 44C150.5 43.6 155 48.2 154.4 53.6C153.9 58 151.6 60 149.6 59.3C147.6 58.6 147.5 55.2 145.6 55C143.6 54.9 143 58 142.2 62C141.3 66 140 68.7 138 70.5C141.8 74 145 78 147 81.6C144.5 82.7 140.5 82 136.5 80.2C130.5 76.6 123.5 73.8 116 71.7C109.8 69.3 106.9 62 106.3 52.6Z",
    fill: "var(--hat)",
    stroke: "var(--hat-line)",
    "stroke-width": "4",
    "stroke-linejoin": "round",
  }),
  shape("path", {
    d: "M119.8 58.7C127 61 133 65 138 70.5",
    fill: "none",
    stroke: "var(--hat-line)",
    "stroke-width": "5.6",
    "stroke-linecap": "round",
  }),
];

/** Aqua's face, as a symbol among others, or by the class it is to have. */
export function aquaFace(look = "glyph"): SVGSVGElement {
  const svg = drawing("36 30 122 122", `${look} aqua-face`);
  const hat = shape("g", { transform: "translate(-19 -5.5) scale(1.08)" });
  hat.append(...itsHat());
  svg.append(
    shape("path", {
      d: "M44 152C41 132 44 112 51 94C55 84.5 58 75 61.5 66.5C58.5 60.5 60.2 54.8 64.8 54.6C68.6 54.5 70.5 58 71.5 62C80 59.5 88 58.3 97 58.3C107 58.3 118 59.5 127 63C135 73 138.5 83 142.5 94C150 112 153 132 150 152Z",
      fill: "var(--cap-fur)",
      stroke: "var(--cap-line)",
      "stroke-width": "6.5",
      "stroke-linejoin": "round",
    }),
    shape("circle", { cx: "70", cy: "90", r: "5", fill: "var(--cap-line)" }),
    shape("circle", { cx: "124.5", cy: "90", r: "5", fill: "var(--cap-line)" }),
    shape("path", {
      d: "M84 97C91 92.5 103.5 92.5 110.5 97C114.5 104 115.5 113 113.5 121C110 131 104 134.5 97.2 134.5C90.5 134.5 84.5 131 81 121C79 113 80 104 84 97Z",
      fill: "var(--cap-snout)",
    }),
    shape("path", {
      d: "M97.25 106V121M91.5 127L97.25 121.3L103 127",
      fill: "none",
      stroke: "var(--cap-line)",
      "stroke-width": "5",
      "stroke-linecap": "round",
      "stroke-linejoin": "round",
    }),
    hat,
  );
  return svg;
}

const ROUND = { fill: "none", "stroke-linecap": "round", "stroke-linejoin": "round" };
/** Lines of one colour and one width. */
const lines = (stroke: string, width: string, ...paths: string[]) => shape("path", { ...ROUND, d: paths.join(""), stroke, "stroke-width": width });
const group = (transform: string, ...parts: SVGElement[]) => {
  const made = shape("g", { transform });
  made.append(...parts);
  return made;
};

/** Aqua down to the water, or to the edge that it looks over. */
function capybara(isAsleep: boolean): SVGElement[] {
  const line = "var(--cap-line)";
  return [
    shape("path", {
      d: "M36 200C33 188 33.6 172 37.5 157C41 143.5 47 131.5 50.5 121C45.5 113 46.5 102 51 92.5C55 84.5 58 75 61.5 66.5C58.5 60.5 60.2 55.8 64.3 55.6C67.6 55.5 70 58.5 71 62.5C80 59.5 88 58.3 97 58.3C107 58.3 118 59.5 127 63C135 73 138.5 83 142.5 92.5C147 102 148 113 143.5 121C147 131.5 153 143.5 156.5 157C160.4 172 161 188 158 200Z",
      fill: "var(--cap-fur)",
    }),
    lines(line, "4.2",
      "M36 200C33 188 33.6 172 37.5 157C41 143.5 47 131.5 50.5 121",
      "M158 200C161 188 160.4 172 156.5 157C153 143.5 147 131.5 143.5 121",
      "M57.5 127.5C46 119.5 45.5 104 51 92.5C55 84.5 58 75 61.5 66.5C58.5 60.5 60.2 55.8 64.3 55.6C67.6 55.5 70 58.5 71 62.5C78 60 84 58.9 90 58.6",
      "M136.5 127.5C148 119.5 148 104 142.5 92.5C139 84.5 137 80 135 74",
      "M103.5 58.6L109 59.2M93.7 56.2L95.3 59.6M100.6 56.2L98.9 59.6",
    ),
    lines(line, "3", "M65.3 63.5L67 66.2"),
    ...(isAsleep
      ? [lines(line, "2.6", "M64.4 87.6C66.5 90.2 70.7 90.2 72.8 87.6", "M121.7 87.6C123.8 90.2 128 90.2 130.1 87.6")]
      : ["68.6", "125.9"].map((cx) => shape("circle", { cx, cy: "87.3", r: "2.5", fill: line }))),
    shape("path", {
      d: "M87.5 95C93 91.8 101.5 91.8 107 95C110.2 100.5 111.3 107 110 113C108.5 119 106.3 123.5 103.5 125.8C99.5 128 95 128 91 125.8C88.2 123.5 86 119 84.5 113C83.2 107 84.3 100.5 87.5 95Z",
      fill: "var(--cap-snout)",
    }),
    lines(line, "2.7", "M89.3 98.8L89 96.6L92.8 98.9M105.2 98.8L105.5 96.6L101.7 98.9", "M97.25 99.6V119.2", "M93.8 122.6L97.25 119.3L100.7 122.6"),
    ...itsHat(),
  ];
}

/** One of the yuzu that float in the water, at the place and as large as `transform` says. */
const yuzu = (transform: string) => {
  const line = "var(--yuzu-line)";
  const fruit = group("translate(-12 -13)",
    shape("path", { d: "M12 5.8C17 5.3 20.6 8.7 20.5 13.2C20.4 17.8 16.8 21 12 21C7.2 21 3.6 17.9 3.5 13.3C3.4 8.8 7 5.3 12 5.8Z", fill: "var(--yuzu)", stroke: line, "stroke-width": "1.7" }),
    lines(line, "1.7", "M12.2 6C12 4.8 12.2 4 12.9 3.2"),
    shape("path", { d: "M13.2 4.3C14.8 2.3 17.5 2 19.3 3.1C18 5 15.3 5.5 13.2 4.3Z", fill: "var(--leaf)", stroke: line, "stroke-width": "1.5", "stroke-linejoin": "round" }),
  );
  return group(transform, fruit);
};

/** How long one wave is, and how many there are beyond the left edge: the water goes on under the words, however wide the page is. */
const WAVE = 208;
const BEYOND = 12;
const surface = `M${-12 - BEYOND * WAVE} 356${Array.from({ length: BEYOND }, (_, nth) => {
  const at = -12 - (BEYOND - nth) * WAVE;
  return `C${at + 52} 356 ${at + 52} 344 ${at + 104} 344S${at + 156} 356 ${at + WAVE} 356`;
}).join("")}C40 356 40 344 92 344S144 356 196 356S248 344 300 344S352 356 404 356S456 344 508 344S560 356 612 356`;

/** Aqua asleep in its bath, with three yuzu. */
export function bath(): SVGSVGElement {
  const svg = drawing("0 0 1112 560", "bath");
  const water = "var(--water-line)";
  const faint = (opacity: string, line: SVGElement) => {
    line.setAttribute("opacity", opacity);
    return line;
  };
  svg.append(
    faint("0.55", lines("var(--steam)", "4", "M596 300C578 280 612 264 596 240C584 222 606 208 600 190", "M624 250C612 236 634 226 624 210", "M966 306C948 286 982 270 966 246C954 228 976 214 970 196", "M996 256C984 242 1006 232 996 216")),
    group("translate(562 78) scale(2.16)", ...capybara(true)),
    shape("path", { d: `${surface}S664 344 716 344S768 356 820 356S872 344 924 344S976 356 1028 356S1080 344 1130 344V570H${-12 - BEYOND * WAVE}Z`, fill: "var(--water)" }),
    // The surface is broken where Aqua lies in it.
    lines(water, "4", `${surface}C630 356 643 354 655 351.5`, "M889 345.6C900 344.6 911 344 924 344C976 344 976 356 1028 356S1080 344 1130 344"),
    faint("0.75", lines(water, "4", "M640 384C700 398 850 398 906 384", "M672 408C730 418 820 418 872 408")),
    faint("0.55", lines(water, "4", "M120 420C150 428 190 428 214 420", "M392 462C430 472 480 472 512 462", "M964 440C990 447 1030 447 1052 440", "M236 506C262 513 300 513 322 506", "M780 500C820 509 880 509 914 500")),
    yuzu("translate(470 352) rotate(-12) scale(2.1)"),
    yuzu("translate(1030 366) rotate(14) scale(2.5)"),
    yuzu("translate(300 400) rotate(8) scale(2.3)"),
    lines(water, "4", "M436 374C452 382 488 382 504 374", "M990 394C1008 403 1052 403 1070 394", "M262 426C280 434 320 434 338 426"),
  );
  return svg;
}

/** Aqua's head behind the top edge of what it asks. It stands beside nothing that is signed for, and is never one of the crew's: a face of theirs could be made to look like it. */
export function peek(): SVGSVGElement {
  const svg = drawing("42 37 116 71", "peek");
  const head = shape("g", {});
  head.append(...capybara(false), shape("rect", { x: "47", y: "105.4", width: "100", height: "3", fill: "var(--cap-line)", opacity: "0.3" }));
  svg.append(head);
  return svg;
}
