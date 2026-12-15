// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The shipped weather tincture's own script over a page of its ids, its one
// reagent's answers the test's: what it heads a result with, and what it
// says of a town the service does not know.

import {describe, test} from "node:test"
import assert from "node:assert/strict"
import vm from "node:vm"
import {readFileSync} from "node:fs"

const VERSION = new URL("../../../../../seed/entries/local/t/weather-lookup/0.5.0/", import.meta.url)
const SCRIPT = readFileSync(new URL("app.js", VERSION), "utf8")
const IDS = [...readFileSync(new URL("index.html", VERSION), "utf8").matchAll(/ id="([^"]+)"/g)].map(([, id]) => id)

// The page, with `answer` as what r:local.http's api#fetch answers.
function page(answer) {
  const elements = new Map(IDS.map((id) => [id, element()]))
  const calls = []
  vm.runInNewContext(SCRIPT, {
    document: {getElementById: (id) => elements.get(id) ?? null},
    cyfr: {
      ready() {},
      invoke: (...args) => {
        calls.push(args)
        return Promise.resolve(answer)
      }
    },
    atob,
    TextDecoder,
    Uint8Array
  })
  const el = (id) => elements.get(id)
  return {
    calls,
    text: (id) => el(id).textContent,
    shown: (id) => !el(id).classes.has("hidden"),
    async search(city) {
      el("city-input").value = city
      el("search-btn").press()
      await new Promise((resolve) => setImmediate(resolve))
    }
  }
}

function element() {
  const classes = new Set()
  const label = {textContent: ""}
  let pressed = () => {}
  return {
    textContent: "",
    value: "",
    disabled: false,
    classes,
    classList: {add: (name) => classes.add(name), remove: (name) => classes.delete(name)},
    querySelector: () => label,
    addEventListener(event, handler) {
      if (event === "click") pressed = handler
    },
    press: () => pressed(),
    focus() {}
  }
}

const base64 = (text) => Buffer.from(text, "utf8").toString("base64")
const forecast = (area, country) => ({
  ok: {
    status: 200,
    truncated: false,
    body: base64(
      JSON.stringify({
        current_condition: [{weatherDesc: [{value: "Haze"}], temp_C: "26", temp_F: "79"}],
        nearest_area: country ? [{areaName: [{value: area}], country: [{value: country}]}] : []
      })
    )
  }
})

describe("the heading", () => {
  test("is the place the weather is of, and what was typed is beside it", async () => {
    const weather = page(forecast("Lome", "Togo"))
    await weather.search("Rome")
    assert.equal(weather.calls[0][2].url, "https://wttr.in/Rome?format=j1")
    assert.ok(weather.shown("weather-card"))
    assert.equal(weather.text("city-name"), "Lome, Togo")
    assert.equal(weather.text("country-name"), "You typed “Rome”")
  })

  test("stands alone when the place is the one typed, with or without its country", async () => {
    const weather = page(forecast("Rome", "Italy"))
    for (const typed of ["Rome", "rome, italy"]) {
      await weather.search(typed)
      assert.equal(weather.text("city-name"), "Rome, Italy")
      assert.equal(weather.text("country-name"), "", typed)
    }
  })

  test("is what the answer does name when it names no town, what was typed beside it", async () => {
    const weather = page(forecast("", "Togo"))
    await weather.search("Rome")
    assert.equal(weather.text("city-name"), "Togo")
    assert.equal(weather.text("country-name"), "You typed “Rome”")
  })

  test("is what was typed when the service names no place", async () => {
    const weather = page(forecast())
    await weather.search("Rome")
    assert.equal(weather.text("city-name"), "Rome")
    assert.equal(weather.text("country-name"), "")
  })
})

describe("a town the service does not know", () => {
  test("is told as that, the service answering it with status 500", async () => {
    const weather = page({
      ok: {status: 500, truncated: false, body: base64("location not found: upstream error: opencage: invalid response\n")}
    })
    await weather.search("Zzqqxx")
    assert.ok(weather.shown("error-state"))
    assert.equal(weather.text("error-msg"), '🌍 Could not find weather for "Zzqqxx". Check the spelling and try again.')
  })

  test("is not said of any other failure of the service", async () => {
    const weather = page({ok: {status: 500, truncated: false, body: base64("upstream timed out\n")}})
    await weather.search("Rome")
    assert.equal(weather.text("error-msg"), "HTTP 500: Could not fetch weather data.")
  })
})
