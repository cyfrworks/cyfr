// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {describe, test} from "node:test"

import * as geometry from "../../js/aqua_panel/geometry.js"
import {postureFor as canvasPosture} from "../../js/canvas/geometry.js"

const {postureFor} = geometry

describe("the posture", () => {
  test("is the canvas's: hand under 1024 CSS pixels, where the panel covers the page, and desk from 1024", () => {
    assert.equal(postureFor, canvasPosture)
    assert.equal(postureFor(320), "hand")
    assert.equal(postureFor(1023), "hand")
    assert.equal(postureFor(1024), "desk")
  })
})

describe("the panel's place", () => {
  test("is the stylesheet's alone: nothing here places, pulls or sizes it", () => {
    assert.deepEqual(Object.keys(geometry), ["postureFor"])
  })
})
