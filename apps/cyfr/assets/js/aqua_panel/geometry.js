// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The Aqua panel's pure placement: where it opens, how a drag moves it and
// a resize sizes it inside the area it may cover, how high it stands as a
// sheet in the hand, and where its lines float while it is closed. Every
// rectangle is `{x, y, w, h}` in CSS pixels of the viewport. Nothing here
// reads or writes the DOM, so Node tests it as it is.

import {postureFor} from "../canvas/geometry.js"

export {postureFor}

// The panel's size when it opens with nothing kept, and the smallest a
// resize leaves it. An area smaller than the minimum gives the panel the
// whole area instead.
export const SIZE = Object.freeze({w: 380, h: 520})
export const MIN = Object.freeze({w: 300, h: 360})

// How far the panel opens above its button.
export const GAP = 8

// The sheet's heights in the hand, as shares of the area: where it rests
// when it opens, half the screen so the page beside it stays in sight, and
// where a pull up takes it.
export const SHEET = Object.freeze({rest: 0.5, full: 1})

// The least the sheet rests at, in pixels: the panel's header and composer
// (192 on a 320 by 480 phone) and a message list of 96 below them, so the
// newest post shows whole where half the area is shorter. An area shorter
// than this is covered whole. aqua_panel.css's phone rule says the same
// (18rem).
export const REST_FLOOR = 288

// What the panel may cover: the viewport `width` by `height` below `top`,
// the bottom of the top bar, so the bar stays reachable.
export function area(width, height, top = 0) {
  const across = finite(width)
  const down = finite(height)
  const below = Math.min(down, finite(top))
  return {x: 0, y: below, w: across, h: down - below}
}

// A placement as the server keeps it (`data-x`, `data-y`, `data-w`,
// `data-h`, decimal text), or null when any side is missing, not a whole
// number, or smaller than the minimum, so the panel opens where it would
// with nothing kept.
export function parseKept({x, y, w, h} = {}) {
  const rect = {x: whole(x), y: whole(y), w: whole(w), h: whole(h)}
  if (Object.values(rect).some((side) => side === null)) return null
  if (rect.w < MIN.w || rect.h < MIN.h) return null
  return rect
}

// `rect` fitted into `space`: its own size where it fits, capped at the
// space and never below the minimum (or the whole space, when that is
// smaller), moved into view. It never grows.
export function clamp(rect, space) {
  const w = bound(rect.w, Math.min(MIN.w, space.w), space.w)
  const h = bound(rect.h, Math.min(MIN.h, space.h), space.h)
  return {
    x: bound(rect.x, space.x, space.x + space.w - w),
    y: bound(rect.y, space.y, space.y + space.h - h),
    w,
    h
  }
}

// Where the panel opens with nothing kept: its default size, its right
// edge on the button's and its bottom GAP above the button's top. With no
// button, the area's bottom right corner.
export function initial(button, space) {
  const right = button ? button.right : space.x + space.w - GAP
  const bottom = button ? button.top - GAP : space.y + space.h - GAP
  return clamp({x: right - SIZE.w, y: bottom - SIZE.h, w: SIZE.w, h: SIZE.h}, space)
}

// Where the panel opens: the kept placement brought inside the area, or
// the initial one.
export function opened(kept, button, space) {
  return kept ? clamp(kept, space) : initial(button, space)
}

// `rect` dragged by `dx`, `dy`, kept inside the area.
export function moved(rect, dx, dy, space) {
  return clamp({...rect, x: rect.x + dx, y: rect.y + dy}, space)
}

// `rect` resized from `edge` (n, s, e, w, ne, nw, se or sw) by `dx`, `dy`.
// The opposite edges stay where they are; a side stops at the minimum and
// at the area's edge, so a resize below the minimum is refused.
export function resized(rect, edge, dx, dy, space) {
  const start = clamp(rect, space)
  const minW = Math.min(MIN.w, space.w)
  const minH = Math.min(MIN.h, space.h)
  let {x, y, w, h} = start
  const right = x + w
  const bottom = y + h

  if (edge.includes("e")) w = bound(w + dx, minW, space.x + space.w - x)
  if (edge.includes("w")) {
    x = bound(x + dx, space.x, right - minW)
    w = right - x
  }
  if (edge.includes("s")) h = bound(h + dy, minH, space.y + space.h - y)
  if (edge.includes("n")) {
    y = bound(y + dy, space.y, bottom - minH)
    h = bottom - y
  }
  return {x, y, w, h}
}

// The sheet in the hand at `level` (rest or full): the area's width, from
// the bottom up. At rest, half the area but never under REST_FLOOR, and
// never over the area.
export function sheet(level, space) {
  if (level === "full") return sheetOf(Math.round(space.h * SHEET.full), space)
  return sheetOf(Math.min(space.h, Math.max(REST_FLOOR, Math.round(space.h * SHEET.rest))), space)
}

// The sheet at `level` while its handle is pulled down by `dy` (up when
// negative), between nothing and the area's height.
export function pulled(level, dy, space) {
  return sheetOf(bound(sheet(level, space).h - dy, 0, space.h), space)
}

// Where a pull of `dy` from `level` settles: `full` past halfway between
// rest and full, `closed` under half the rest height, `rest` between.
export function settled(level, dy, space) {
  const h = pulled(level, dy, space).h
  const rest = sheet("rest", space).h
  if (h >= (rest + space.h * SHEET.full) / 2) return "full"
  if (h < rest / 2) return "closed"
  return "rest"
}

// The rectangle the panel is drawn in: a sheet at `level` in the hand,
// `rect` brought inside the area on the desk.
export function shown({rect, level}, posture, space) {
  return posture === "hand" ? sheet(level, space) : clamp(rect, space)
}

// Where the closed panel's lines float: on the desk where the panel opens
// (`opened`); in the hand the sheet at rest, its foot raised to `foot`,
// the top of the bar along the screen's bottom, or the area's foot with
// no bar.
export function afloat(posture, kept, button, space, foot = space.y + space.h) {
  if (posture !== "hand") return opened(kept, button, space)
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

function whole(text) {
  if (typeof text !== "string" || !/^-?[0-9]{1,6}$/.test(text)) return null
  return Number.parseInt(text, 10)
}
