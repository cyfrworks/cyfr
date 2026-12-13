// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {describe, test} from "node:test"

import * as geometry from "../../js/aqua_panel/geometry.js"
import {postureFor as canvasPosture} from "../../js/canvas/geometry.js"

const {afloat, area, postureFor, pulled, settled, sheet} = geometry

describe("the area", () => {
  test("is the viewport under the top bar", () => {
    assert.deepEqual(area(1280, 800, 48), {x: 0, y: 48, w: 1280, h: 752})
  })

  test("a size or top that is not a number counts as nothing", () => {
    assert.deepEqual(area(undefined, NaN, "48"), {x: 0, y: 0, w: 0, h: 0})
    assert.deepEqual(area(1280, 800), {x: 0, y: 0, w: 1280, h: 800})
  })
})

describe("the posture", () => {
  test("is the canvas's: hand under 1024 CSS pixels, where the panel is the sheet, and docked from 1024", () => {
    assert.equal(postureFor, canvasPosture)
    assert.equal(postureFor(320), "hand")
    assert.equal(postureFor(1023), "hand")
    assert.equal(postureFor(1024), "desk")
  })
})

describe("on the desk", () => {
  test("nothing places the panel: no kept placement, opening point, drag or resize", () => {
    for (const name of ["SIZE", "MIN", "GAP", "parseKept", "clamp", "initial", "opened", "moved", "resized", "shown"]) {
      assert.equal(geometry[name], undefined, name)
    }
  })
})

describe("the sheet in the hand", () => {
  const HAND = area(390, 844, 48)

  test("rests at three-quarters of the area from the bottom, and full is the whole area", () => {
    assert.deepEqual(sheet("rest", HAND), {x: 0, y: 844 - 597, w: 390, h: 597})
    assert.deepEqual(sheet("full", HAND), HAND)
  })

  test("follows its handle, between nothing and the area", () => {
    assert.equal(pulled("rest", 100, HAND).h, 497)
    assert.equal(pulled("rest", -5000, HAND).h, 796)
    assert.equal(pulled("full", 5000, HAND).h, 0)
  })

  test("settles full past halfway up, closed under half the area, at rest between", () => {
    assert.equal(settled("rest", -120, HAND), "full")
    assert.equal(settled("rest", -50, HAND), "rest")
    assert.equal(settled("rest", 150, HAND), "rest")
    assert.equal(settled("rest", 220, HAND), "closed")
    assert.equal(settled("full", 120, HAND), "rest")
    assert.equal(settled("full", 500, HAND), "closed")
  })
})

describe("where the closed panel's lines float in the hand", () => {
  const HAND = area(390, 844, 48)

  test("the sheet at rest raised to stand on the shelf", () => {
    assert.deepEqual(afloat(HAND, 792), {x: 0, y: 792 - 597, w: 390, h: 597})
    // With no shelf, on the area's foot, as the sheet rests.
    assert.deepEqual(afloat(HAND), sheet("rest", HAND))
    // A shelf standing higher than the sheet is tall leaves it the room above.
    assert.deepEqual(afloat(HAND, 300), {x: 0, y: 48, w: 390, h: 252})
  })
})
