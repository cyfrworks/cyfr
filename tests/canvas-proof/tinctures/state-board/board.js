// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The canvas proof's state board, an ordinary HTML page served as its
// version's own files and framed by the shell as a thread's canvas;
// `window.cyfr` is the SDK the controller put first in its head.
//
// It keeps one value in its thread's state, the key `spot`: where a marker
// stands, a number. Move puts the next place on the revision the page
// holds, or on 0 when the key stands nowhere, a create; Clear removes the
// key on the revision it holds; and Wave tells the thread's other
// screens a value no one keeps. What the page holds and hears is drawn as
// data attributes the proof reads: `#spot` carries the value and its
// revision (`none` once removed or never kept) and, in `data-picture`,
// whether what it draws is a whole picture the stream handed it
// (`whole` from its `snapshot` until a `resync`, `pending` before), with
// `data-pictures` counting the pictures it took and `data-picture-revision`
// the revision its `snapshot` named (`none` before one); `#heard` one item per
// tell heard, `#waved` the last wave this page told, and `#said` the
// last put's answer, with the revision it names: a put saved is saved at a
// revision no other put's answer names.

const KEY = "spot"
const root = document.getElementById("root")
root.innerHTML = `
  <h1>state board</h1>
  <p id="spot" data-value="none" data-revision="0" data-picture="pending" data-pictures="0" data-picture-revision="none">nothing kept</p>
  <p>
    <button id="move" type="button">Move</button>
    <button id="clear" type="button">Clear</button>
    <button id="wave" type="button">Wave</button>
  </p>
  <p id="said" data-outcome="" data-revision=""></p>
  <p id="waved" data-wave=""></p>
  <ul id="heard"></ul>
`
const spotEl = document.getElementById("spot")
const saidEl = document.getElementById("said")
const wavedEl = document.getElementById("waved")
const heardEl = document.getElementById("heard")

// The key as this page holds it: its value (null when it stands nowhere)
// and the revision it was last heard at; a put of a key standing nowhere
// is a create, on base 0.
let held = { value: null, revision: 0 }

function draw() {
  const kept = held.value !== null
  spotEl.dataset.value = kept ? String(held.value) : "none"
  spotEl.dataset.revision = String(held.revision)
  spotEl.textContent = kept ? `the marker stands at ${held.value}` : "nothing kept"
}

function said(answer) {
  saidEl.dataset.outcome = answer && answer.outcome ? answer.outcome : "none"
  saidEl.dataset.revision = answer && Number.isInteger(answer.revision) ? String(answer.revision) : ""
  saidEl.textContent = JSON.stringify(answer)
  // A stale put names the key as it stands: the page holds that and draws it.
  if (answer && answer.outcome === "refused" && answer.reason === "stale" && Number.isInteger(answer.revision)) {
    held = { value: "value" in answer ? answer.value : null, revision: answer.revision }
    draw()
  }
  if (answer && answer.outcome === "saved" && Number.isInteger(answer.revision)) {
    held = { ...held, revision: Math.max(held.revision, answer.revision) }
    draw()
  }
}

function onState(event) {
  if (event.event === "resync") {
    held = { value: null, revision: 0 }
    spotEl.dataset.picture = "pending"
    spotEl.dataset.pictureRevision = "none"
  }
  if (event.event === "snapshot") {
    spotEl.dataset.picture = "whole"
    spotEl.dataset.pictureRevision = Number.isInteger(event.revision) ? String(event.revision) : "none"
    spotEl.dataset.pictures = String(Number(spotEl.dataset.pictures) + 1)
  }
  const item = event.data
  if (event.event !== "frame.state" || !item || item.key !== KEY) return draw()
  held = { value: item.kind === "removed" ? null : item.value, revision: item.revision }
  draw()
}

function onTold(event) {
  if (event.event !== "told" || !event.data) return
  const li = document.createElement("li")
  li.dataset.wave = event.data.value && typeof event.data.value.wave === "string" ? event.data.value.wave : ""
  li.dataset.from = typeof event.data.from === "string" ? event.data.from : ""
  li.textContent = `a wave ${li.dataset.wave}`
  heardEl.appendChild(li)
}

document.getElementById("move").addEventListener("click", () => {
  const next = held.value === null ? 1 : Number(held.value) + 1
  const base = held.value === null ? 0 : held.revision
  held = { value: next, revision: held.revision }
  draw()
  cyfr.put(KEY, next, { base }).then(said, (error) => said({ outcome: "error", error: String(error) }))
})

document.getElementById("clear").addEventListener("click", () => {
  const base = held.revision
  held = { value: null, revision: base }
  draw()
  cyfr.put(KEY, null, { base }).then(said, (error) => said({ outcome: "error", error: String(error) }))
})

document.getElementById("wave").addEventListener("click", () => {
  const wave = Math.random().toString(36).slice(2, 12)
  wavedEl.dataset.wave = wave
  wavedEl.textContent = `waved ${wave}`
  cyfr.tell({ wave })
})

// Both streams open before the page says it is ready, so a put or a tell
// goes over a socket already bound to this frame.
Promise.all([
  cyfr.stream("frame.state", null, onState),
  cyfr.stream("frame.told", null, onTold),
]).then(
  () => {
    root.dataset.ready = "true"
    cyfr.ready()
  },
  (error) => {
    root.dataset.ready = "failed"
    saidEl.textContent = `a stream did not open: ${String(error)}`
    cyfr.ready()
  }
)
draw()
