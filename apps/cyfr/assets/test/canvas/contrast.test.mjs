// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a person reads on the four shipped canvases, measured: each text on
// the ground it stands on, 4.5 to 1 or better, and each mark, 3 to 1 or
// better (WCAG 2.1), in light and in dark. The grounds are the stylesheet's
// own rules, laid over one another as the page lays them: a ground that lets
// some of the one under it through is mixed with it, and what a rule does not
// say it takes from the one around it. No rule fades what it holds, so what
// is measured here is what is drawn.

import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {describe, test} from "node:test"

const ENTRIES = new URL("../../../../../seed/entries/local/t/", import.meta.url)

const read = (at) => readFileSync(new URL(at, ENTRIES), "utf8")

// The rules outside any @media, in order: `{selectors, says}`.
function rules(css) {
  const out = []
  let depth = 0
  let from = 0
  let head = ""
  const body = css.replace(/\/\*[\s\S]*?\*\//g, "")
  for (let at = 0; at < body.length; at++) {
    if (body[at] === "{") {
      if (depth++ === 0) [head, from] = [body.slice(from, at).trim(), at + 1]
    } else if (body[at] === "}" && --depth === 0) {
      if (!head.startsWith("@")) {
        const says = {}
        for (const [, name, value] of body.slice(from, at).matchAll(/([\w-]+)\s*:\s*([^;]+)/g)) says[name] = value.replace("!important", "").trim()
        out.push({selectors: head.split(/,(?![^(]*\))/).map((s) => s.trim().replace(/\s+/g, " ")), says})
      }
      from = at + 1
    }
  }
  return out
}

const split = (inside) => inside.split(/,(?![^(]*\))/).map((part) => part.trim())
const mix = (over, under, share) => over.map((v, i) => v * share + under[i] * (1 - share))

// A colour as `[r, g, b, alpha]`, `side` 0 in light and 1 in dark.
function colour(value, roles, side) {
  if (value === "none" || value === "transparent") return [0, 0, 0, 0]
  const role = value.match(/^var\((--[\w-]+)\)$/)
  if (role) {
    assert.ok(roles[role[1]], role[1])
    return colour(roles[role[1]], roles, side)
  }
  const pair = value.match(/^light-dark\((.*)\)$/)
  if (pair) return colour(split(pair[1])[side], roles, side)
  const hex = value.match(/^#([0-9a-f]{6})$/)
  if (hex) return [0, 2, 4].map((i) => parseInt(hex[1].slice(i, i + 2), 16)).concat(1)
  const rgb = value.match(/^rgb\((\d+) (\d+) (\d+)(?: \/ ([\d.]+))?\)$/)
  if (rgb) return [+rgb[1], +rgb[2], +rgb[3], rgb[4] ? +rgb[4] : 1]
  const mixed = value.match(/^color-mix\(in srgb, (.*)\)$/)
  assert.ok(mixed, `a colour this test cannot read: ${value}`)
  const [first, second] = split(mixed[1])
  const [, name, percent] = first.match(/^(.*) (\d+)%$/)
  const [a, b, share] = [colour(name, roles, side), colour(second, roles, side), percent / 100]
  const alpha = a[3] * share + b[3] * (1 - share)
  return [0, 1, 2].map((i) => (a[i] * a[3] * share + b[i] * b[3] * (1 - share)) / (alpha || 1)).concat(alpha)
}

const luminance = (c) => {
  const [r, g, b] = c.map((v) => ((v /= 255) <= 0.03928 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4))
  return 0.2126 * r + 0.7152 * g + 0.0722 * b
}
const ratio = (a, b) => {
  const [hi, lo] = [luminance(a), luminance(b)].sort((x, y) => y - x)
  return (hi + 0.05) / (lo + 0.05)
}

function sheet(css) {
  const all = rules(css)
  const roles = all.find((rule) => rule.selectors.includes(":root")).says
  // What the rules of one element say, the later over the earlier.
  const said = (selectors, side, name) => {
    let value = null
    for (const selector of selectors) assert.ok(all.some((rule) => rule.selectors.includes(selector)), `no rule for ${selector}`)
    for (const rule of all) if (rule.selectors.some((s) => selectors.includes(s)) && rule.says[name]) value = rule.says[name]
    return value && colour(value, roles, side)
  }
  // From the page inward, each element by the selectors that are its own:
  // the ground the last one stands on and is, and the ink it takes.
  return {
    all,
    roles,
    drawn(chain, side, page = "var(--base)") {
      let ground = colour(page, roles, side)
      let under = ground
      let ink = colour("var(--t1)", roles, side)
      for (const selectors of chain) {
        under = ground
        const own = said(selectors, side, "background")
        if (own) ground = mix(own, ground, own[3])
        ink = said(selectors, side, "color") ?? ink
      }
      return {ground: ground.slice(0, 3), under: under.slice(0, 3), ink: mix(ink, ground, ink[3]).slice(0, 3)}
    }
  }
}

const SIDES = [[0, "light"], [1, "dark"]]
const HINT = ["::placeholder"]
// Each canvas: what is read, named, as the elements it stands in from the
// page inward; and its marks, whose own ground is what is seen.
const CANVASES = {
  "canvas/0.15.1": {
    text: {
      "a section's heading": [[".card"], [".card h2"]],
      "a note": [[".card"], [".note"]],
      "a card's words": [[".item"], [".item .text"]],
      "a finished card's title": [[".fold"], [".item"], [".items.closed .title"]],
      "a finished card's words": [[".fold"], [".item"], [".item .text"]],
      "what it became": [[".fold"], [".item"], [".mark"]],
      "Needs you": [[".item.waits"], [".mark", ".mark.waits"]],
      "a question's hint": [[".item.waits"], [".answer-form textarea"], HINT],
      "Send": [[".item.waits"], [".chip", "button.chip", "button.chip.main"]],
      "Send on its way": [[".item.waits"], [".chip", "button.chip", "button.chip.main", 'button.chip[aria-disabled="true"]']],
      "a choice": [[".item.waits"], [".chip", "button.chip", "button.chip.choice"]],
      "a choice picked": [[".item.waits"], [".chip", "button.chip", "button.chip.choice", "button.chip.choice.picked"]],
      "Edit": [[".item"], [".chip", "button.chip", "button.chip.quiet"]],
      "a refusal": [[".card"], [".refusal"]],
      "why": [[".card"], [".reason", ".reason.bad"]]
    },
    marks: {
      "a run that ran to its end": [[".card"], [".strip i"]],
      "a run that failed": [[".card"], [".strip i", ".strip i.bad"]],
      "a run that was stopped": [[".card"], [".strip i", ".strip i.warn"]],
      "a run under way": [[".card"], [".strip i", ".strip i.run"]],
      "a status": [[".card"], [".dot"]]
    }
  },
  "kanban/1.4.1": {
    text: {
      "a card's words": [[".item"], [".item .text"]],
      "a finished card's title": [[".item"], [".closed .item .title"]],
      "what it became": [[".item"], [".mark"]],
      "Needs you": [[".item", ".item.waits"], [".mark", ".mark.waits"]],
      "a question's hint": [[".item"], [".answer-form textarea"], HINT],
      "Send": [[".item"], [".chip", ".chip.action"]],
      "Send on its way": [[".item"], [".chip", ".chip.action", 'button.chip.action[aria-disabled="true"]']],
      "a choice": [[".item"], [".chip", ".chip.action", '.chip.action[aria-pressed="false"]']],
      "a choice not picked": [[".item"], [".chip", "span.chip"]],
      "why": [[".item"], [".reason", ".reason.bad"]]
    },
    marks: {}
  },
  "overview/2.0.1": {
    text: {
      "Needs you": [[".sec"], [".tag", ".tag.waits"]],
      "a section that waits": [[".sec"], [".sec.waiting .sh"]],
      "a question's hint": [[".sec"], [".waitrow input"], HINT],
      "Send": [[".sec"], [".btn", ".btn.primary"]],
      "Send on its way": [[".sec"], [".btn", ".btn.primary", '.btn[aria-disabled="true"]']],
      "a choice": [[".sec"], [".btn", ".btn.choice"]],
      "a choice picked": [[".sec"], [".btn", ".btn.choice", ".btn.choice.picked"]],
      "when": [[".sec"], [".crew .st"]],
      "a member at work": [[".sec"], [".crew.at_work .st"]],
      "the finished titles": [[".sec"], [".fold .titles"]]
    },
    marks: {}
  },
  "village/1.4.1": {
    text: {
      "a refusal over the sky": [[".hud .refusal"]],
      "a label": [[".lab"]],
      "Needs you, a label": [[".lab", ".lab.waits"]],
      "Needs you, a card": [[".pop"], [".pop .m .mark", ".pop .m .mark.waits"]],
      "a question's hint": [[".pop"], [".pop input"], HINT],
      "Send": [[".pop"], [".btn", ".btn.primary"]],
      "Send on its way": [[".pop"], [".btn", ".btn.primary", '.btn[aria-disabled="true"]']],
      "when": [[".pop"], [".pop .inside .when"]],
      "why": [[".pop"], [".reason"]]
    },
    marks: {}
  }
}

for (const [at, {text, marks}] of Object.entries(CANVASES)) {
  describe(at, () => {
    const css = sheet(read(`${at}/src/index.css`))

    test("every text is read on its ground, in light and in dark", () => {
      for (const [name, chain] of Object.entries(text)) {
        for (const [side, mode] of SIDES) {
          const {ink, ground} = css.drawn(chain, side)
          const is = ratio(ink, ground)
          assert.ok(is >= 4.5, `${name}, ${mode}: ${is.toFixed(2)}`)
        }
      }
    })

    test("every mark is seen on its ground, in light and in dark", () => {
      for (const [name, chain] of Object.entries(marks)) {
        for (const [side, mode] of SIDES) {
          const {ground, under} = css.drawn(chain, side)
          const is = ratio(ground, under)
          assert.ok(is >= 3, `${name}, ${mode}: ${is.toFixed(2)}`)
        }
      }
    })

    test("each ink is read on each of the family's grounds", () => {
      for (const ink of ["t1", "t2", "t3", "accent", "ok", "bad", "warn", "info", "wait"]) {
        for (const ground of ["base", "raised", "overlay"]) {
          for (const [side, mode] of SIDES) {
            const is = ratio(...[ink, ground].map((role) => colour(`var(--${role})`, css.roles, side).slice(0, 3)))
            assert.ok(is >= 4.5, `${ink} on ${ground}, ${mode}: ${is.toFixed(2)}`)
          }
        }
      }
    })

    test("nothing is faded, so a word is as strong as its ink", () => {
      for (const {selectors, says} of css.all) assert.ok(says.opacity === undefined || says.opacity === "1", selectors.join(", "))
    })

    test("what waits is the frame's pair, its words on its tint, and never a ground of the words' own colour", () => {
      const frame = sheetRoles(readFileSync(new URL("../../css/app.css", import.meta.url), "utf8"))
      assert.equal(css.roles["--wait"], frame["--color-magic"])
      assert.equal(css.roles["--wait-ground"], frame["--color-wait-surface"])
      const waits = css.all.filter(({says}) => /var\(--wait(-ground)?\)/.test(says.background ?? ""))
      assert.ok(waits.length >= 1)
      for (const {selectors, says} of waits) {
        assert.equal(says.background, "var(--wait-ground)", selectors.join(", "))
        assert.equal(says.color, "var(--wait)", selectors.join(", "))
      }
    })
  })
}

function sheetRoles(css) {
  const [, block] = css.match(/@theme\s*\{([^}]*)\}/)
  return Object.fromEntries([...block.matchAll(/(--[\w-]+):\s*([^;]+);/g)].map(([, name, value]) => [name, value]))
}

describe("the village's picture", () => {
  const css = sheet(read("village/1.4.1/src/index.css"))
  const role = (name, side) => colour(`var(--${name})`, css.roles, side).slice(0, 3)

  test("what is written straight on the sky is read on every part of it the words stand on", () => {
    // The heading's corner: the sky's upper half, above the hills.
    for (const ink of ["hud", "hud-2", "hud-link"]) {
      for (const band of [1, 2, 3]) {
        for (const [side, mode] of SIDES) {
          const is = ratio(role(ink, side), role(`v-sky-${band}`, side))
          assert.ok(is >= 4.5, `${ink} on sky ${band}, ${mode}: ${is.toFixed(2)}`)
        }
      }
    }
  })

  test("the key at its foot is read on the grass, and each of its colours has an edge that is seen there", () => {
    const edge = css.all.find(({selectors}) => selectors.includes(".strip .k i")).says["box-shadow"]
    assert.equal(edge, "0 0 0 1px var(--strip-ink)")
    for (const [side, mode] of SIDES) {
      const scrim = colour("var(--scrim)", css.roles, side)
      for (const grass of ["v-grass", "v-grain-dark", "v-grain-light"]) {
        const ground = mix(scrim, role(grass, side), scrim[3]).slice(0, 3)
        for (const ink of ["strip-ink", "strip-strong"]) {
          const is = ratio(role(ink, side), ground)
          assert.ok(is >= 4.5, `${ink} on ${grass}, ${mode}: ${is.toFixed(2)}`)
        }
      }
    }
  })
})

describe("the previews", () => {
  // Dark pictures: each word on the nearest filled shape drawn under it.
  for (const at of ["canvas/0.15.1", "kanban/1.4.1", "overview/2.0.1"]) {
    test(`${at}: what waits is in purple, and a word on a filled shape is read`, () => {
      const svg = read(`${at}/public/media/preview-1.svg`)
      const {roles} = sheet(read(`${at}/src/index.css`))
      const [words, ground] = ["--wait", "--wait-ground"].map((name) => split(roles[name].slice(11, -1))[1])
      const shapes = [...svg.matchAll(/<rect x="([\d.]+)" y="([\d.]+)" width="([\d.]+)" height="([\d.]+)"[^>]*? fill="(#[0-9a-f]{6})"(?! fill-opacity)/g)]
      let pills = 0
      for (const [, tag, said] of svg.matchAll(/<text ([^>]*)>([^<]+)/g)) {
        const of = (name) => tag.match(new RegExp(`(?:^| )${name}="([^"]+)"`))?.[1]
        const [x, y, fill] = [+of("x"), +of("y"), of("fill")]
        if (/^needs you$/i.test(said.trim())) {
          assert.equal(fill, words, said)
          pills++
        }
        const under = shapes.filter(([, sx, sy, w, h]) => x >= +sx && x <= +sx + +w && y >= +sy && y <= +sy + +h).at(-1)
        if (!fill || !under) continue
        if (/^needs you$/i.test(said.trim()) && +under[4] <= 48) assert.equal(under[5], ground, said)
        const is = ratio(...[fill, under[5]].map((c) => colour(c, roles, 1).slice(0, 3)))
        assert.ok(is >= 4.5, `${said} on ${under[5]}: ${is.toFixed(2)}`)
      }
      if (at !== "kanban/1.4.1") assert.ok(pills >= 1)
    })
  }
})
