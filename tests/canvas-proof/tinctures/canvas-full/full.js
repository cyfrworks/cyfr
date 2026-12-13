// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
// The full-frame tincture, an app: it says it is ready and marks its page
// drawn. It asks the person to rename a schedule of theirs
// (`cyfr.request`) from a button the person clicks, and from another on
// the press's pointerdown, before its click, where the `card_double_click`
// step places it. `window.__app` takes the schedule, the name asked for
// and the schedule's definition as read, which the update carries, places
// that button, and reads each request's id and decision, in the order they
// were asked.
const actions = document.createElement("p")
actions.innerHTML =
  '<button id="request" type="button">Request rename</button>' +
  '<button id="request-down" type="button" style="display:none">Request on press</button>'
document.querySelector("main").appendChild(actions)

let target = null
const decisions = []
function requestNow() {
  if (target === null || !window.cyfr) return
  const asked = window.cyfr.request("schedule.update", {
    schedule_id: target.id,
    name: target.name,
    definition: target.definition,
  })
  const entry = { requested: null, decision: null }
  decisions.push(entry)
  asked.requested.then((id) => {
    entry.requested = id
  })
  asked.then((decision) => {
    entry.decision = decision
  })
}
document.getElementById("request").addEventListener("click", () => requestNow())
document.getElementById("request-down").addEventListener("pointerdown", () => requestNow())

window.__app = Object.freeze({
  target: (id, name, definition) => {
    target = { id, name, definition }
  },
  decisions: () => decisions.map((d) => ({ requested: d.requested, decision: d.decision })),
  // Places the request-on-press button over the viewport point (x, y) of
  // this frame.
  placeRequestDown: (x, y) => {
    const el = document.getElementById("request-down")
    el.style.cssText = `display:block;position:fixed;left:${x - 80}px;top:${y - 30}px;width:160px;height:60px;z-index:9`
    return true
  },
})

if (window.cyfr) window.cyfr.ready()
document.body.dataset.drawn = "yes"
