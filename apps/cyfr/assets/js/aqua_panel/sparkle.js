// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The one clock of the gold stars on the threads' icons and the doors'
// (PrismWeb.Drawings.sparkle/1, css/sparkle.css): whatever waits, one star
// moves at a time. A star that a patch brought moves once at once
// (`data-moves="arrive"`); after that the next star in sight takes its turn
// every GAP_MS ("turn"), so four that wait move no more than one. A star
// there at the first paint brings no arrival. A door's star speaks for the
// threads behind it, so it holds still while any thread's own star is in
// sight. Nothing moves, and no timer runs, with no star in sight, in a
// hidden page, or with reduced motion asked for: the star then stands
// still, which its drawing is without `data-moves`.

const STAR = "[data-sparkle]"
const DOORS = "#aqua-strip-foot"

export const GAP_MS = 8000
// How long a movement takes, after which the star is still again.
export const MOVES_MS = {arrive: 1540, turn: 3080}

export function sparkles(root) {
  const calm = window.matchMedia("(prefers-reduced-motion: reduce)")
  const seen = new Set()
  let known = new Set(stars())
  let moving = null
  let still = null
  let clock = null
  let turn = 0

  const sight = new IntersectionObserver((entries) => {
    for (const {target, isIntersecting} of entries) isIntersecting ? seen.add(target) : seen.delete(target)
    look()
  })
  for (const star of known) sight.observe(star)

  function stars() {
    return Array.from(root.querySelectorAll(STAR))
  }

  function settle() {
    clearTimeout(still)
    if (moving) moving.removeAttribute("data-moves")
    moving = null
  }

  function play(star, how) {
    settle()
    if (calm.matches || document.hidden) return
    moving = star
    star.setAttribute("data-moves", how)
    still = setTimeout(settle, MOVES_MS[how])
  }

  function inSight() {
    const shown = stars().filter((star) => seen.has(star))
    const threads = shown.filter((star) => !star.closest(DOORS))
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

  // Runs the clock while there is a star to move, and stops it otherwise.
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
    // After a patch: the stars it brought and those it took.
    updated() {
      const now = stars()
      const come = now.filter((star) => !known.has(star))
      for (const star of known) {
        if (now.includes(star)) continue
        sight.unobserve(star)
        seen.delete(star)
        if (star === moving) settle()
      }
      known = new Set(now)
      for (const star of come) sight.observe(star)
      const first = come.find((star) => !star.closest(DOORS)) || come[0]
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
