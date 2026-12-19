// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The one clock of the marks on the threads' icons and the doors'
// (PrismWeb.Sparkle.sparkle/1, css/sparkle.css): whatever waits, one mark
// moves at a time. A mark that a patch brought moves once at once
// (`data-moves="arrive"`); after that the next mark in sight takes its turn
// every GAP_MS ("turn"), so four that wait move no more than one. A mark
// there at the first paint brings no arrival. A door's mark speaks for the
// threads behind it, so it holds still while any thread's own mark is in
// sight. A mark out of sight does not move, one that leaves it on its turn
// included. Nothing moves, and no timer runs, with no mark in sight, in a
// hidden page, or with reduced motion asked for: the mark then stands
// still, which its drawing is without `data-moves`.

const MARK = "[data-sparkle]"
const DOORS = "#aqua-strip-foot"

export const GAP_MS = 8000
// How long a movement takes, after which the mark is still again.
export const MOVES_MS = {arrive: 1540, turn: 3080}

export function sparkles(root) {
  const calm = window.matchMedia("(prefers-reduced-motion: reduce)")
  const seen = new Set()
  let known = new Set(marks())
  let moving = null
  let still = null
  let clock = null
  let turn = 0

  const sight = new IntersectionObserver((entries) => {
    for (const {target, isIntersecting} of entries) {
      if (isIntersecting) seen.add(target)
      else seen.delete(target)
      // Scrolled away in the middle of its turn, its turn is over.
      if (!isIntersecting && target === moving) settle()
    }
    look()
  })
  for (const mark of known) sight.observe(mark)

  function marks() {
    return Array.from(root.querySelectorAll(MARK))
  }

  function settle() {
    clearTimeout(still)
    if (moving) moving.removeAttribute("data-moves")
    moving = null
  }

  function play(mark, how) {
    settle()
    if (calm.matches || document.hidden) return
    moving = mark
    mark.setAttribute("data-moves", how)
    still = setTimeout(settle, MOVES_MS[how])
  }

  function inSight() {
    const shown = marks().filter((mark) => seen.has(mark))
    const threads = shown.filter((mark) => !mark.closest(DOORS))
    return threads.length ? threads : shown
  }

  function wait(ms) {
    clearTimeout(clock)
    clock = setTimeout(next, ms)
  }

  function next() {
    const shown = inSight()
    clock = null
    if (!shown.length) return
    play(shown[turn++ % shown.length], "turn")
    wait(GAP_MS)
  }

  // Runs the clock while there is a mark to move, and stops it otherwise.
  function look() {
    if (!calm.matches && !document.hidden && inSight().length) {
      if (clock === null) wait(GAP_MS)
      return
    }
    clearTimeout(clock)
    clock = null
    settle()
  }

  document.addEventListener("visibilitychange", look)
  calm.addEventListener("change", look)

  return {
    // After a patch: the marks it brought and those it took.
    updated() {
      const now = marks()
      const come = now.filter((mark) => !known.has(mark))
      for (const mark of known) {
        if (now.includes(mark)) continue
        sight.unobserve(mark)
        seen.delete(mark)
        if (mark === moving) settle()
      }
      known = new Set(now)
      for (const mark of come) sight.observe(mark)
      const first = come.find((mark) => !mark.closest(DOORS)) || come[0]
      if (first && first.getClientRects().length) {
        play(first, "arrive")
        wait(GAP_MS)
      }
    },

    destroyed() {
      clearTimeout(clock)
      settle()
      sight.disconnect()
      document.removeEventListener("visibilitychange", look)
      calm.removeEventListener("change", look)
    }
  }
}
