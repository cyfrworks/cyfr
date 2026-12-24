// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

/**
 * Walkthrough hook: the browser half of a walkthrough's card
 * (`PrismWeb.SystemLayer.Walkthrough`), on the component's root, which
 * names the step's place (`data-place`, and for a page its address,
 * `data-page`), its turns (`data-turns`, each with its `target` and, from
 * the second on, `when`), what the card stays off beside the target
 * (`data-keep`) and how many moves a press has made (`data-moves`).
 *
 * The step is at the last of its turns whose `when` is on the page: the
 * words of that turn alone are shown, and at the last of several the step
 * is done (`data-met`).
 *
 * While a step shows, every animation frame measures the target and writes
 * where the ring and the card stand, so both follow a page that scrolls,
 * resizes or is drawn again. The card stands beside the target and never
 * over it; only a target that leaves no room beside it, the canvas or a
 * long list, has the card in the corner at its foot (`cardPlace`). A page
 * of Settings then ends above the card (`--walkthrough-foot`), so each row
 * of the list can be read and pressed, the ring open where the page cuts the
 * target (`data-cut`), which goes on there; beside its target the card gives
 * the page as much more to scroll (`--walkthrough-room`).
 *
 * A step a press came to is gone to, by the presses the pages have: a
 * page of Settings is opened; Settings is closed for anything else, and
 * the hand's screen turned to the strip or the canvas, or the panel to
 * today's messages. A part of a page the address names is opened by it. Each is the event the person's own press sends, and no
 * more. A step the page opens on goes nowhere. A target that is not on the screen
 * (its page closed, another thread shown, scrolled away) is said by
 * `data-away` and to the server (`away`), and "Take me there" goes the same way. One that is only
 * being drawn again, or on its way after a press, is waited for first. The
 * offer nobody has answered (`data-offer`) follows nobody: it is drawn only
 * where what it points at is.
 *
 * Escape leaves the walkthrough while the card has the focus and is
 * nothing to it elsewhere. A step a press came to has the focus on its
 * main button; the card a page opens with takes it only where nothing has.
 */

import {postureFor} from "../canvas/geometry.js"
import {settingsOpen, visible} from "../hooks/cover.js"

const SETTINGS = "#settings-overlay"
const STRIP = "#aqua-strip"
const PANEL = "#aqua-panel-root"
const LIST = "#settings-list"

// The ring's distance from what it is round, the card's from the ring, and
// each one's from the screen's edge.
const RING = 5
const GAP = 14
const EDGE = 16
// How much of a target has to be in sight for the ring to stand round it.
const SEEN = 24

// How long a target that is gone is waited for, as a page is drawn again
// and after a press that goes to it.
export const LOST_MS = 600
export const GOING_MS = 8000
// How long a target newly pointed at is kept in sight while the page it is
// on still draws itself, unless the person moves the page first.
export const REVEAL_MS = 3000
// What the hook alone writes, of the step it is at: the server's drawing of
// the same step again, at any of its answers, leaves these as they are, so
// the card and its way there never go until the next frame. Another step's
// drawing takes them off (`beforeUpdate`).
const OWN = {
  "#walkthrough": ["data-away", "data-met"],
  "#walkthrough-ring": ["style", "data-cut"],
  "#walkthrough-card": ["style"],
  "#walkthrough-tip": ["style", "data-side"]
}
const MOVES = ["wheel", "touchstart", "pointerdown", "keydown"]

const box = (left, top, right, bottom) => ({left, top, right, bottom, width: right - left, height: bottom - top})
const both = (a, b) => box(Math.min(a.left, b.left), Math.min(a.top, b.top), Math.max(a.right, b.right), Math.max(a.bottom, b.bottom))
const cut = (a, b) => box(Math.max(a.left, b.left), Math.max(a.top, b.top), Math.min(a.right, b.right), Math.min(a.bottom, b.bottom))

/**
 * Where a card of `width` by `height` stands for the `ring`, in the `view`
 * it has (what the screen shows, above the dock): `{left, top, side, tip}`,
 * `side` the side of the ring it is at and `tip` where along that edge its
 * tip points, both absent for a card in the corner. `keep` is the box the
 * card stays off, the ring and what is beside it: with something of it
 * between the card and the ring, `tip` is null, since a tip there would point
 * at that; `clear` one it keeps off
 * at the ring's left (the strip, or Settings' list). In the hand it is above or
 * below only. With no ring, or no room on any side, the corner, on the
 * screen whole: where Settings' list is all there is, over it.
 */
export function cardPlace({ring, keep = ring, width, height, view, clear = null, hand = false}) {
  const after = Math.min((clear?.right ?? 0) + GAP, view.right - EDGE - width)
  const corner = {left: Math.max(view.left + EDGE, after), top: view.bottom - EDGE - height}
  if (!ring) return corner

  const within = (at, size, from, to) => Math.min(Math.max(at, from + EDGE), to - EDGE - size)
  const beside = within(ring.top, height, view.top, view.bottom)
  const along = within(ring.left, width, view.left, view.right)
  const pointed = (middle, start, size) => Math.min(Math.max(middle - start - 7, 20), size - 34)
  const down = pointed((ring.top + ring.bottom) / 2, beside, height)
  const across = pointed((ring.left + Math.min(ring.right, ring.left + width)) / 2, along, width)

  const sides = [
    {side: "right", left: Math.max(keep.right, clear?.right ?? 0) + GAP, top: beside, tip: keep.right > ring.right ? null : down},
    {side: "left", left: keep.left - GAP - width, top: beside, tip: keep.left < ring.left ? null : down},
    {side: "below", left: along, top: keep.bottom + GAP, tip: keep.bottom > ring.bottom ? null : across},
    {side: "above", left: along, top: keep.top - GAP - height, tip: keep.top < ring.top ? null : across}
  ]
  const fits = ({left, top}) =>
    left >= view.left + 8 && top >= view.top + 8 && left + width <= view.right - 8 && top + height <= view.bottom - 8
  return sides.slice(hand ? 2 : 0).find(fits) || corner
}

const find = (selector) => document.querySelector(selector)
// The step the server drew in `root`, by its count, and whether it is the offer.
const stepOf = (root) => `${root.querySelector(".walkthrough-count")?.textContent} ${root.dataset.offer !== undefined}`
const shows = (el) => el !== null && visible(el)

// What the screen shows of itself, above the keyboard a phone raised.
function screenBox() {
  const seen = window.visualViewport
  return seen
    ? box(seen.offsetLeft, seen.offsetTop, seen.offsetLeft + seen.width, seen.offsetTop + seen.height)
    : box(0, 0, window.innerWidth, window.innerHeight)
}

// What scrolls `el`, or null.
function scroller(el) {
  for (let up = el.parentElement; up; up = up.parentElement) {
    if (/auto|scroll/.test(getComputedStyle(up).overflowY)) return up
  }
  return null
}

const Walkthrough = {
  mounted() {
    this.moves = this.el.dataset.moves
    this.onKey = (event) => {
      if (event.key !== "Escape" || event.defaultPrevented || event.isComposing) return
      event.preventDefault()
      this.pushEventTo(this.el, "leave", {})
    }
    this.onClick = (event) => {
      if (event.target?.closest?.('[data-test="walkthrough-go"]')) this.go()
    }
    this.onMove = () => { this.revealing = 0 }
    for (const type of MOVES) window.addEventListener(type, this.onMove, {capture: true, passive: true})
    this.el.addEventListener("keydown", this.onKey)
    this.el.addEventListener("click", this.onClick)
    this.show()
  },

  beforeUpdate(next) {
    if (stepOf(next) === stepOf(this.el)) return
    for (const [part, names] of Object.entries(OWN)) {
      for (const name of names) find(part)?.removeAttribute(name)
    }
  },

  updated() {
    // A view that joined again counts from none: no press, so no move.
    const moved = Number(this.el.dataset.moves) > Number(this.moves || 0)
    this.moves = this.el.dataset.moves
    this.show()
    if (moved) this.go()
  },

  destroyed() {
    cancelAnimationFrame(this.frame)
    for (const type of MOVES) window.removeEventListener(type, this.onMove, {capture: true})
    this.room(0)
  },

  card() {
    return this.el.querySelector("#walkthrough-card")
  },

  // Begins and ends with the card.
  show() {
    const on = this.card() !== null
    if (on && !this.frame) {
      this.until = performance.now() + GOING_MS
      this.focusing = "card"
      for (const [part, names] of Object.entries(OWN)) this.js().ignoreAttributes(find(part), names)
      const each = () => {
        this.frame = requestAnimationFrame(each)
        this.follow()
      }
      this.frame = requestAnimationFrame(each)
    } else if (!on && this.frame) {
      cancelAnimationFrame(this.frame)
      this.frame = null
      this.seen = null
      this.going = null
      this.room(0)
    }
  },

  // To the step's place, step by step as each has happened (`follow`).
  go() {
    this.until = performance.now() + GOING_MS
    this.going = {}
    this.seen = null
    this.focusing = "button"
  },

  // One thing at a time: a page's address; Settings closed; then, under no
  // page, the hand's screen, and the panel on today's thread. The panel moves
  // the focus as it turns, so the card waits for its answer before its own.
  travel() {
    const {place, page} = this.el.dataset
    const once = (name, act) => {
      if (this.going[name]) return
      this.going[name] = true
      act()
    }
    if (place === "page") {
      const to = new URL(page, window.location.origin)
      if (window.location.pathname !== to.pathname) once("page", () => this.js().navigate(page))
      else {
        // On the page already, the part the address names is opened by it.
        if (to.hash && !this.going.page) {
          window.history.replaceState(window.history.state, "", to.hash)
          window.dispatchEvent(new Event("hashchange"))
        }
        this.going = null
      }
    } else if (settingsOpen()) {
      once("close", () => this.pushEventTo("#shell-page", "show_canvas", {}))
    } else if (place === "messages" || this.hand()) {
      const asked = {messages: ["today", {}], strip: ["strip", {}], canvas: ["side", {side: "canvas"}]}[place]
      const going = this.going
      once("turn", () => this.pushEventTo(PANEL, ...asked, () => {
        if (this.going === going) this.going = null
      }))
    } else this.going = null
  },

  hand() {
    return postureFor(window.innerWidth) === "hand"
  },

  // The turn the step is at, its words shown and no other's.
  turn() {
    const turns = JSON.parse(this.el.dataset.turns)
    const at = turns.findLastIndex(({when}) => !when || find(when))
    for (const words of this.el.querySelectorAll("[data-turn]")) {
      const other = words.dataset.turn !== String(at)
      if (words.hidden !== other) words.hidden = other
    }
    this.flag("met", at > 0 && at === turns.length - 1)
    return turns[at]
  },

  // What the turn points at, or null: under Settings nothing but a part of
  // it is before the person.
  target({target}) {
    const el = find(target)
    return shows(el) && (!settingsOpen() || el.closest(SETTINGS)) ? el : null
  },

  follow() {
    const card = this.card()
    if (!card) return
    if (this.going) this.travel()
    const turn = this.turn()
    const hand = this.hand()
    const over = settingsOpen()
    const view = screenBox()
    // The dock, where it is before the person: over Settings while it waits.
    const dock = find(over ? "#canvas-dock[data-canvas-waits]" : "#canvas-dock")
    const target = this.target(turn)
    const now = performance.now()
    // Where the ring is drawn, and where it would be were the page not ended
    // above the card: the card is placed by that one, so its place never
    // turns on the room it took.
    let ring = null
    let whole = null
    let open = false
    let keep

    if (target) {
      const within = scroller(target)
      const frame = within?.getBoundingClientRect()
      const seen = within ? cut(view, frame) : view
      const uncut = within ? cut(view, box(frame.left, frame.top, frame.right, frame.bottom + (this.foot || 0))) : view
      if (this.seen !== turn.target) {
        this.seen = turn.target
        this.revealing = now + REVEAL_MS
      }
      if (now < this.revealing) this.reveal(target, within, seen)
      const at = target.getBoundingClientRect()
      const shown = cut(at, seen)
      if (shown.height >= Math.min(SEEN, at.height) && shown.width > 0) {
        const round = box(at.left - RING, at.top - RING, at.right + RING, at.bottom + RING)
        const inner = box(view.left + 3, view.top + 3, view.right - 3, view.bottom - 3)
        ring = cut(cut(round, seen), inner)
        whole = cut(cut(round, uncut), inner)
        open = within !== null && at.bottom > seen.bottom
        keep = JSON.parse(this.el.dataset.keep).map(find).filter(shows).reduce((all, el) => both(all, el.getBoundingClientRect()), whole)
      }
    }

    if (ring) this.until = now + LOST_MS
    const offer = this.el.dataset.offer !== undefined
    const away = !ring && !offer && now > this.until
    if (away && this.el.dataset.away === undefined) this.pushEventTo(this.el, "away", {})
    this.flag("away", away)
    // Measured with the way there it now shows, or no longer does.
    const {width, height} = card.getBoundingClientRect()

    const drawn = this.el.querySelector("#walkthrough-ring")
    this.draw(drawn, ring && {left: ring.left, top: ring.top, width: ring.width, height: ring.height})
    if (open !== (drawn.dataset.cut !== undefined)) open ? (drawn.dataset.cut = "true") : delete drawn.dataset.cut
    const side = over ? find(LIST) : hand ? null : find(STRIP)
    const floor = shows(dock) ? Math.min(view.bottom, dock.getBoundingClientRect().top + 8) : view.bottom
    const place = cardPlace({
      ring: whole, keep, width, height, hand,
      view: box(view.left, view.top, view.right, floor),
      clear: shows(side) ? side.getBoundingClientRect() : null
    })
    const shown = ring !== null || !offer
    this.draw(card, shown ? {left: place.left, top: place.top} : null)
    const tip = this.el.querySelector("#walkthrough-tip")
    const points = typeof place.tip === "number" ? place.side : undefined
    if (tip.dataset.side !== points) points ? (tip.dataset.side = points) : delete tip.dataset.side
    const tall = points === "right" || points === "left"
    this.write(tip, "top", tall ? `${Math.round(place.tip)}px` : "")
    this.write(tip, "left", points && !tall ? `${Math.round(place.tip)}px` : "")
    this.room(over && shown ? Math.ceil(height + EDGE + GAP) : 0, !place.side)
    if (now > this.until) this.going = null
    if (shown && !this.going && (ring || now > this.until || this.focusing === "card")) this.focus(card)
  },

  // Brought in sight as it comes to be pointed at: the strip's and the
  // canvas's always are. Its scroller's own top padding is room kept for
  // what stands over the page's top (Settings' close), which the ring is
  // kept clear of. One too tall to be seen whole stays where it begins in the
  // upper half of what is seen: moved further, it would cut what stands
  // over it and show no more of itself worth that. One that stands so at its
  // page's top is seen there, under the page's title.
  reveal(el, within, seen) {
    if (!within) return
    const at = el.getBoundingClientRect()
    const kept = parseFloat(getComputedStyle(within).paddingTop) || 0
    const room = Math.max(24, kept)
    const tall = at.height > seen.height - room - RING
    const stands = (top) =>
      top >= seen.top + Math.max(RING, kept) &&
      (tall ? top < seen.top + seen.height / 2 : top + at.height <= seen.bottom - RING)
    const fromTop = at.top + within.scrollTop
    if (stands(fromTop)) within.scrollTop = 0
    else if (!stands(at.top)) within.scrollTop = fromTop - seen.top - room
  },

  focus(card) {
    const how = this.focusing
    if (!how || document.querySelector("dialog:modal")) return
    this.focusing = null
    const at = document.activeElement
    if (how === "card" && at && at !== document.body) return
    const button = ["walkthrough-go", "walkthrough-next"].map((name) => card.querySelector(`[data-test="${name}"]`)).find(shows)
    ;(how === "card" ? card : button || card).focus({preventScroll: true})
  },

  draw(el, at) {
    this.write(el, "visibility", at ? "visible" : "hidden")
    for (const [name, value] of Object.entries(at || {})) this.write(el, name, `${Math.round(value)}px`)
  },

  write(el, name, value) {
    if (el.style[name] !== value) el.style[name] = value
  },

  flag(name, on) {
    if (on !== (this.el.dataset[name] !== undefined)) on ? (this.el.dataset[name] = "true") : delete this.el.dataset[name]
  },

  // What the page of Settings gives the card: `foot`, off its end, or more to
  // scroll. Either way it scrolls as far, so a change of one to the other
  // moves nothing on it.
  room(px, foot = false) {
    this.foot = foot ? px : 0
    const style = document.documentElement.style
    for (const [name, given] of [["--walkthrough-foot", foot], ["--walkthrough-room", !foot]]) {
      const value = given && px ? `${px}px` : ""
      if (style.getPropertyValue(name) !== value) style.setProperty(name, value)
    }
  }
}

export default Walkthrough
