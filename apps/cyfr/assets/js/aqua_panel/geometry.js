// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The Aqua panel's pure placement in the hand: how high it stands as a
// sheet, how a pull on its handle moves it, and where its lines float while
// it is closed. On the desk the panel and its lines are docked at the
// screen's right edge by aqua_panel.css alone, so nothing here places them
// there. Every rectangle is `{x, y, w, h}` in CSS pixels of the viewport.
// Nothing here reads or writes the DOM, so Node tests it as it is.

import {postureFor} from "../canvas/geometry.js"

export {postureFor}

// The sheet's heights in the hand, as shares of the area: where it rests
// when it opens and where a pull up takes it.
export const SHEET = Object.freeze({rest: 0.75, full: 1})

// What the sheet may cover: the viewport `width` by `height` below `top`,
// the bottom of the top bar, so the bar stays reachable.
export function area(width, height, top = 0) {
  const across = finite(width)
  const down = finite(height)
  const below = Math.min(down, finite(top))
  return {x: 0, y: below, w: across, h: down - below}
}

// The sheet in the hand at `level` (rest or full): the area's width, from
// the bottom up.
export function sheet(level, space) {
  return sheetOf(Math.round(space.h * (SHEET[level] ?? SHEET.rest)), space)
}

// The sheet at `level` while its handle is pulled down by `dy` (up when
// negative), between nothing and the area's height.
export function pulled(level, dy, space) {
  return sheetOf(bound(sheet(level, space).h - dy, 0, space.h), space)
}

// Where a pull of `dy` from `level` settles: `full` past halfway between
// rest and full, `closed` under half the area's height, `rest` between.
export function settled(level, dy, space) {
  const h = pulled(level, dy, space).h
  if (h >= space.h * ((SHEET.rest + SHEET.full) / 2)) return "full"
  if (h < space.h / 2) return "closed"
  return "rest"
}

// Where the closed panel's lines float in the hand: the sheet at rest, its
// foot raised to `foot`, the top of the bar along the screen's bottom, or
// the area's foot with no bar.
export function afloat(space, foot = space.y + space.h) {
  const bottom = Math.max(space.y, Math.min(space.y + space.h, Math.round(foot)))
  const h = Math.min(sheet("rest", space).h, bottom - space.y)
  return {x: space.x, y: bottom - h, w: space.w, h}
}

function sheetOf(h, space) {
  return {x: space.x, y: space.y + space.h - h, w: space.w, h}
}

function bound(value, low, high) {
  return Math.round(Math.max(low, Math.min(high, value)))
}

function finite(value) {
  return typeof value === "number" && Number.isFinite(value) ? Math.max(0, value) : 0
}
