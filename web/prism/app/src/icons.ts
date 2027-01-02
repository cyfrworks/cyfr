// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The page's own drawings: its round-stroke symbols and the bubbles of a
// reply that is on its way. Their colours follow the theme.

import { drawing, shape } from "../../shared/src/aqua.ts";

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
  down: "M6.4 9.6L12 15.2L17.6 9.6",
  dots: "M6 12H6.01M12 12H12.01M18 12H18.01",
  close: "M6.5 6.7L17.5 17.5M17.4 6.6L6.6 17.4",
  pin: "M8.3 5H17C18.7 5 19.9 6.1 19.9 7.7V16.4C19.9 18 18.8 19 17.2 19H6.9C5.2 19 4.1 18 4.1 16.4V7.6C4.1 6.5 4.6 5.7 5.5 5.3M9.6 8.2V15.9",
  appearance: "M13.5 13.8L19.5 5.3C19.9 4.6 19.1 3.9 18.5 4.4L10.6 11.2M13.5 13.8C12.9 12.6 11.9 11.6 10.6 11.2C8.4 11.6 7.9 13.4 7.7 15C7.5 16.7 6.6 17.8 4.6 18.2C6.5 20 9.7 20.2 11.7 18.6C13.2 17.4 13.9 15.6 13.5 13.8",
  key: "M10 11.7C8.5 11 6.8 11.3 5.6 12.5C4 14.1 4 16.6 5.5 18.2C7.1 19.8 9.7 19.9 11.3 18.3C12.8 16.8 12.9 14.5 11.7 12.8L19.3 4.9M16.2 8L18.7 10.3",
  link: "M10.2 13.6C11.6 15.3 13.9 15.4 15.5 13.9L18.5 10.9C20 9.4 20 7.1 18.6 5.7C17.2 4.3 14.9 4.3 13.4 5.8L12.1 7.1M13.9 10.5C12.5 8.7 10.2 8.6 8.6 10.1L5.6 13.1C4.1 14.6 4.1 16.9 5.5 18.3C6.9 19.7 9.2 19.7 10.7 18.2L11.9 17",
  device: "M9.6 3.8H15.2C16.5 3.8 17.3 4.6 17.3 5.9V18.1C17.3 19.4 16.5 20.2 15.2 20.2H8.8C7.5 20.2 6.7 19.4 6.7 18.1V5.9C6.7 5.1 7 4.5 7.5 4.2M10.9 17.2H13.1",
  plug: "M9.2 3.9V7.9M14.8 3.9V7.9M9.5 8.1H17.5V11.5C17.5 14.6 15.2 16.8 12 16.8C8.8 16.8 6.5 14.6 6.5 11.5V8.2M12 17V20.4",
  terminal: "M6.4 5.2H17.6C18.9 5.2 19.8 6.1 19.8 7.4V16.6C19.8 17.9 18.9 18.8 17.6 18.8H6.2C5 18.8 4.2 18 4.2 16.8V7.2C4.2 6.4 4.6 5.8 5.2 5.5M7.9 9.6L10.4 11.9L8 14.3M12.4 14.4H15.9",
  right: "M9.5 5.7L15.8 12L9.4 18.3",
  drop: "M12 4.3C10.2 7 6.7 10.6 6.7 14.2C6.7 17.3 9 19.6 12 19.6C15 19.6 17.3 17.3 17.3 14.2C17.3 11.6 15.4 8.9 13.6 6.4M9.7 14.7C9.9 15.9 10.7 16.7 11.9 16.9",
} as const;

export type SymbolName = keyof typeof PATHS;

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

/** The bubbles that say a reply is on its way: the far one rises and pops, and another takes its place. */
export function bubbles(): SVGSVGElement {
  const svg = drawing("-10 -14 20 24", "bubbles");
  // Each moves from its own place, so the place is that of what it is in.
  const at = (x: number, y: number, inside: SVGElement) => {
    const placed = shape("g", { transform: `translate(${x} ${y})` });
    placed.append(inside);
    return placed;
  };
  svg.append(
    at(-2, 4, shape("circle", { r: "3.85", fill: "none", stroke: "currentColor", "stroke-width": "1.9" })),
    at(4.6, -2.2, shape("circle", { class: "bubble-near", r: "2.2", fill: "currentColor" })),
    at(0.9, -6.6, shape("circle", { class: "bubble-far", r: "1.5", fill: "currentColor" })),
    at(2.1, -13.6, shape("path", { class: "bubble-pops", d: "M-.33 -1.87L-.59 -3.35M1.65 -.95L2.94 -1.7M-1.87 -.33L-3.35 -.59", fill: "none", stroke: "currentColor", "stroke-width": "1.3", "stroke-linecap": "round" })),
  );
  return svg;
}
