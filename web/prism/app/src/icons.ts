// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// PrismWeb.Drawings' round-stroke symbols, Aqua face, and working flask.
// The artwork is fixed. Its colors follow the surrounding theme.

const SVG = "http://www.w3.org/2000/svg";

const PATHS = {
  threads: "M6.2 15.6C4.8 14.4 4 12.9 4 11.2C4 7.3 7.4 4.6 12 4.5C16.7 4.4 20.1 7.2 20 11.2C19.9 15.2 16.4 17.8 12.2 17.8C11.2 17.8 10.3 17.7 9.5 17.5L5.7 19.5M8.7 11.3H8.71M12 11.3H12.01M15.3 11.3H15.31",
  entries: "M5 4.8H9.5V19.2H5ZM9.7 7.2H13.7V19.2H9.7M14.3 8.3L17.8 7.2L20.6 18L17 19.2L15 12M5.2 8.5H9.2",
  automation: "M12 7.5L9 5.8C8 5.2 7 5.9 7 7V17C7 18.1 8 18.7 9 18.1L17.5 13.2C18.4 12.6 18.4 11.4 17.5 10.9L14.5 9",
  files: "M7.2 19H17.8C19.1 19 19.9 18.2 19.9 17V9.8C19.9 8.6 19.1 7.8 17.9 7.8H12.5L10.7 5.5C10.5 5.2 10.1 5 9.7 5H6.2C4.9 5 4.1 5.8 4.1 7V17C4.1 17.7 4.4 18.3 4.9 18.6",
  settings: "M4.5 7.6H10.9M15.5 7.4H19.5M4.5 16.5H8.3M12.9 16.5H19.5M15.2 7.5A2.1 2.1 0 1 1 13.9 5.55M12.6 16.5A2.1 2.1 0 1 1 11.3 14.55",
  waiting: "M7.6 4.9H17.6C19 4.9 19.9 5.8 19.9 7.2V14.6M6.4 8.4H14.2C15.6 8.4 16.5 9.3 16.5 10.7V16.9C16.5 18.3 15.6 19.2 14.2 19.2H6.4C5 19.2 4.1 18.3 4.1 16.9V10.7C4.1 9.6 4.6 8.8 5.5 8.5",
  security: "M9.6 5.4L12 4.4L18.6 7V11.6C18.6 15.5 16.1 18.4 12 19.8C7.9 18.4 5.4 15.5 5.4 11.6V7.1M9.1 11.9L11.3 14L15 9.8",
  homes: "M4.4 11.4L10.6 5.7C11.5 4.9 12.5 4.9 13.4 5.7L19.6 11.4M6.6 12.2V17C6.6 18.3 7.4 19.1 8.7 19.1H15.4C16.7 19.1 17.4 18.3 17.4 17V12.3M10.2 18.9V14.8H13.8V18.9",
  list: "M9 4.5H17C18 4.5 18.6 5.1 18.6 6V19.5H7.7C6.3 19.5 5.4 18.7 5.4 17.4V6.6C5.4 5.5 6 4.8 6.8 4.6M5.6 17C5.8 16.1 6.5 15.6 7.6 15.6H18.4",
  today: "M8.7 4.9C4.8 6.3 3.3 10.2 4.5 13.9C5.7 17.7 9.5 20 13.3 19.3C17.2 18.6 20 15.2 19.9 11.5C19.7 7.4 16.2 4.1 12 4.2M12.1 8.2V12.4L14.9 14.2",
  shared: "M11 11.2C10.5 11.6 9.8 11.8 9.1 11.8C7.2 11.8 5.9 10.4 5.9 8.5C5.9 6.6 7.2 5.2 9.1 5.2C11 5.2 12.3 6.6 12.3 8.5M3.5 18.8C3.7 16 6 14.3 9.1 14.3C12.2 14.3 14.5 16 14.7 18.8M15.2 5.5C16.9 5.6 18.1 6.9 18.1 8.6C18.1 10.2 17 11.5 15.5 11.7M17.2 14.5C19.1 15.1 20.4 16.6 20.6 18.8",
  person: "M12 11.8C10.1 11.8 8.8 10.4 8.8 8.5C8.8 6.6 10.1 5.2 12 5.2C13.9 5.2 15.2 6.6 15.2 8.5C15.2 10.4 13.9 11.8 12 11.8M6.4 18.8C6.6 16 8.9 14.3 12 14.3C15.1 14.3 17.4 16 17.6 18.8",
  plus: "M12 5.2V18.9M5.1 12.1H18.9",
  stored: "M4.6 5.4H19.4V8.6H4.6ZM5.9 8.8V17C5.9 18.2 6.7 19 7.9 19H16.1C17.3 19 18.1 18.2 18.1 17V8.8M10 12.4H14",
  undo: "M8.6 5.8L4.6 9.9L8.4 13.9M5 9.9C8 9.7 11 9.8 14 9.8C17.3 9.8 19.4 11.8 19.4 14.6C19.4 17.4 17.3 19.3 14.2 19.3C12.4 19.3 10.6 19.3 8.9 19.2",
  attach: "M18.9 11.3L12.3 17.9C10.4 19.8 7.6 19.9 5.9 18.2C4.2 16.5 4.3 13.8 6.2 11.9L12.8 5.3C14.1 4 16 3.9 17.2 5.1C18.4 6.3 18.3 8.2 17 9.5L10.6 15.8C9.9 16.5 9 16.5 8.5 16C8 15.5 8 14.6 8.7 13.9L13.8 8.9",
  canvas: "M14 5L19 7.7V16.1L12 20.1L5 16.1V7.7L12 3.9M5.3 8L12 11.8L18.7 8M12 12V19.8",
  dots: "M6 12H6.01M12 12H12.01M18 12H18.01",
  close: "M6.5 6.7L17.5 17.5M17.4 6.6L6.6 17.4",
  pin: "M8.3 5H17C18.7 5 19.9 6.1 19.9 7.7V16.4C19.9 18 18.8 19 17.2 19H6.9C5.2 19 4.1 18 4.1 16.4V7.6C4.1 6.5 4.6 5.7 5.5 5.3M9.6 8.2V15.9",
} as const;

export type SymbolName = keyof typeof PATHS;

function shape<Tag extends keyof SVGElementTagNameMap>(tag: Tag, attributes: Record<string, string>): SVGElementTagNameMap[Tag] {
  const element = document.createElementNS(SVG, tag);
  for (const [name, value] of Object.entries(attributes)) element.setAttribute(name, value);
  return element;
}

function drawing(viewBox: string, className: string): SVGSVGElement {
  return shape("svg", { viewBox, class: className, "aria-hidden": "true", focusable: "false" });
}

export function symbol(name: SymbolName): SVGSVGElement {
  const svg = drawing("0 0 24 24", "glyph");
  svg.setAttribute("fill", "none");
  svg.setAttribute("stroke", "currentColor");
  svg.setAttribute("stroke-width", name === "dots" ? "2.8" : "1.8");
  svg.setAttribute("stroke-linecap", "round");
  svg.setAttribute("stroke-linejoin", "round");
  svg.append(shape("path", { d: PATHS[name] }));
  return svg;
}

/** Aqua's face, with the same grid and paths as PrismWeb.Drawings' aqua-face. */
export function aquaFace(): SVGSVGElement {
  const svg = drawing("36 30 122 122", "glyph aqua-face");
  const hat = shape("g", { transform: "translate(-19 -5.5) scale(1.08)" });
  hat.append(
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
  );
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

/** The brewing flask of the thread on screen. Its clip lives inside the drawing. */
export function brew(): SVGSVGElement {
  const svg = drawing("0 0 22 22", "brew");
  const clip = shape("clipPath", { id: "brew-in" });
  clip.append(shape("path", { d: "M8.8 5V10C8.8 10.9 4.7 16.9 3.9 18.3C3.1 19.7 3.8 20.8 5.4 20.8H16.6C18.2 20.8 18.9 19.7 18.1 18.3C17.3 16.9 13.2 10.9 13.2 10V5Z" }));

  const filled = shape("g", { "clip-path": "url(#brew-in)" });
  filled.append(shape("path", {
    class: "brew-liquid",
    d: "M-8 15.1C-2 14.5 5 15.5 11 15.1S24 14.6 30 15.1V32H-8Z",
    fill: "var(--liquid-1)",
  }));
  const glass = shape("g", { class: "brew-glass" });
  glass.append(filled, shape("path", {
    d: "M8.8 6.2V10C8.8 10.9 4.7 16.9 3.9 18.3C3.1 19.7 3.8 20.8 5.4 20.8H16.6C18.2 20.8 18.9 19.7 18.1 18.3C17.3 16.9 13.2 10.9 13.2 10V6.2M7.2 6H14.8",
    fill: "none",
    stroke: "var(--water-line)",
    "stroke-width": "1.8",
    "stroke-linecap": "round",
    "stroke-linejoin": "round",
  }));
  svg.append(
    clip,
    shape("circle", { cx: "10.3", cy: "2.6", r: "1.35", fill: "var(--water-line)" }),
    shape("circle", { cx: "12.2", cy: "-.3", r: "1", fill: "var(--water-line)" }),
    glass,
  );
  return svg;
}
