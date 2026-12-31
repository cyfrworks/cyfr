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

/** Aqua's face, as a symbol among others, or by the class it is to have. */
export function aquaFace(look = "glyph"): SVGSVGElement {
  const svg = drawing("36 30 122 122", `${look} aqua-face`);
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
