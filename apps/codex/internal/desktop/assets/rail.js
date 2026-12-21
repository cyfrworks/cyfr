"use strict"
// The rail is the list of CYFRs at the window's left, or the foot under the
// page, as main lays its view out and says in the address's fragment (as):
// the page never guesses it from its shape. The foot is the person's name,
// Sign out and the update's control, or, with nobody signed in, the control
// alone.
// Main says there too whether the page beside it shows light or dark
// (scheme), which the rail then shows with it; told `system`, it is as the
// system is (tokens.css).
//
// The rail's one read token, from the address main loaded, kept for this
// view alone: the address keeps no copy of it. With nobody signed in main
// loads it with none, and it reads no list. The update's control it reads by
// a token main gives it for that, signed in or not (update).
const drawnAs = (asked) => {
  if (asked.has("as")) document.documentElement.dataset.as = asked.get("as")
  if (asked.has("scheme")) document.documentElement.dataset.scheme = asked.get("scheme")
}
const fragment = new URLSearchParams(location.hash.slice(1))
drawnAs(fragment)
if (fragment.has("read")) sessionStorage.setItem("read", fragment.get("read"))
history.replaceState(null, "", "/rail/")
let token = sessionStorage.getItem("read") || ""
const keepUpdate = (asked) => { if (asked.get("update")) sessionStorage.setItem("update", asked.get("update")) }
keepUpdate(fragment)
const list = document.getElementById("cyfrs")
const said = document.getElementById("said")
// A press is a navigation to an address main alone answers: the rail
// changes nothing itself.
const menuOf = (c) => location.assign("/rail/menu?cyfr=" + encodeURIComponent(c.cyfr) + "&name=" + encodeURIComponent(c.name))
// The hue a CYFR's tile takes, from its whole address: two CYFRs whose
// names begin alike are still told apart.
function hue(address) {
  let h = 0
  for (const c of address) h = (h * 31 + c.codePointAt(0)) >>> 0
  return h % 360
}
// A tile's initials: the first letters of its name's first two
// words, or of its one word, each a whole character, never half of a
// surrogate pair. An apostrophe ends no word: "Hana's bakery" is HB.
function initials(name) {
  const words = name.replace(/['\u2019\u02BC]/g, "").split(/[^\p{L}\p{N}]+/u).filter(Boolean)
  const first = (word) => [...word][0]
  return (words.length > 1 ? first(words[0]) + first(words[1]) : first(words[0] ?? "?")).toUpperCase()
}
// This box, the box's own CYFR, first on a box's screen: pressed, it opens
// whatever its folder names now (the chooser asks cyfr), or shows it where
// it is the one open. It has no menu: it is never forgotten.
function boxRow(c) {
  const li = document.createElement("li")
  const a = document.createElement("a")
  a.className = "way box"
  a.href = c.open && c.cyfr ? "/rail/select?cyfr=" + encodeURIComponent(c.cyfr) : "/rail/box"
  a.title = c.cyfr ? "This box, " + c.cyfr : "This box"
  a.setAttribute("aria-label", a.title)
  if (c.open) a.setAttribute("aria-current", "page")
  const tile = document.createElement("span")
  tile.className = "tile"
  tile.setAttribute("aria-hidden", "true")
  tile.innerHTML = '<svg viewBox="0 0 24 24" width="22" height="22"><rect x="4" y="6" width="16" height="12" rx="2" fill="none" stroke="currentColor" stroke-width="1.6"/><path d="M8 21h8" fill="none" stroke="currentColor" stroke-width="1.6"/></svg>'
  const label = document.createElement("span")
  label.className = "name"
  label.textContent = "This box"
  a.append(tile, label)
  a.addEventListener("contextmenu", (e) => e.preventDefault())
  li.append(a)
  return li
}
function row(c, quiet) {
  const li = document.createElement("li")
  const a = document.createElement("a")
  a.className = "cyfr"
  a.dataset.cyfr = c.cyfr
  a.href = "/rail/select?cyfr=" + encodeURIComponent(c.cyfr)
  a.title = c.cyfr
  a.setAttribute("aria-label", c.name + ", " + c.cyfr)
  if (c.open) a.setAttribute("aria-current", "page")
  a.style.setProperty("--hue", String(hue(c.cyfr)))
  const tile = document.createElement("span")
  tile.className = "tile"
  tile.setAttribute("aria-hidden", "true")
  tile.textContent = initials(c.name)
  const label = document.createElement("span")
  label.className = "name"
  label.textContent = c.name
  a.append(tile, label)
  // Its menu, which main draws: the context key, Shift+F10 or Delete,
  // a press held on a touch screen, or the pointer's other button.
  // On a box it offers none while the box is locked, nor for the CYFR open
  // (quiet): cyfr forgets neither then. The CYFR open is forgotten from
  // This box.
  const menu = (e) => { e.preventDefault(); if (!quiet) menuOf(c) }
  a.addEventListener("contextmenu", menu)
  a.addEventListener("keydown", (e) => {
    if (e.key === "ContextMenu" || e.key === "Delete" || (e.key === "F10" && e.shiftKey)) menu(e)
  })
  let held = 0
  a.addEventListener("touchstart", () => { held = setTimeout(() => { held = -1; if (!quiet) menuOf(c) }, 550) }, {passive: true})
  const release = (e) => { if (held === -1) e.preventDefault(); clearTimeout(held); held = 0 }
  a.addEventListener("touchend", release)
  a.addEventListener("touchmove", () => { clearTimeout(held); held = 0 }, {passive: true})
  li.append(a)
  return li
}
// A row taking the person's own name for its CYFR, which main asked for from
// its menu (the address's rename): Return gives it to main, and Escape or
// leaving it changes nothing. The list is drawn again once it ends.
let naming = false, latest = null
function rename(address) {
  const a = [...list.querySelectorAll(".cyfr")].find((r) => r.dataset.cyfr === address)
  const c = latest?.cyfrs.find((c) => c.cyfr === address)
  if (!a || !c || naming) return
  naming = true
  const field = document.createElement("input")
  field.value = c.name
  field.maxLength = 40
  field.setAttribute("aria-label", "Name for " + address)
  const end = (name) => {
    if (!naming) return
    naming = false
    if (name && name !== c.name) location.assign("/rail/name?cyfr=" + encodeURIComponent(address) + "&name=" + encodeURIComponent(name))
    show(latest)
  }
  field.addEventListener("keydown", (e) => {
    e.stopPropagation()
    if (e.key === "Enter") end(field.value.trim())
    if (e.key === "Escape") end("")
  })
  field.addEventListener("click", (e) => e.preventDefault())
  field.addEventListener("blur", () => end(""))
  a.querySelector(".name").replaceWith(field)
  field.focus()
  field.select()
}
// main's change of the address's fragment alone, each read from its own
// navigation's address, which a later one does not change: what the rail is
// drawn as, a row to rename, or the read token, which main gives the rail
// already shown as somebody signs in, and takes away as they sign out: the
// rail is drawn anew, takes no answer asked for before (signedIn), and reads
// as it says. The token it holds already, which main gives with each change
// of what the rail is drawn as, changes nothing.
let signedIn = 0
addEventListener("hashchange", (e) => {
  const asked = new URLSearchParams(new URL(e.newURL).hash.slice(1))
  history.replaceState(null, "", "/rail/")
  drawnAs(asked)
  keepUpdate(asked)
  watchUpdate()
  if (asked.has("read") && asked.get("read") !== token) {
    token = asked.get("read")
    sessionStorage.setItem("read", token)
    signedIn++
    show({cyfrs: []})
    begin()
    return
  }
  if (asked.get("rename")) rename(asked.get("rename"))
})
function show(answer) {
  latest = answer
  if (naming) return
  const box = answer.cyfrs.filter((c) => c.box)
  const cyfrs = answer.cyfrs.filter((c) => !c.box)
  list.replaceChildren(...box.map(boxRow), ...cyfrs.map((c) => row(c, box.length > 0 && (!!answer.locked || !!c.open))))
  // The person signed in, at the list's foot, whose menu main draws, and on
  // the foot: a box's screen has none.
  const who = answer.account || ""
  const account = document.getElementById("account")
  account.hidden = !who
  account.href = who ? "/rail/account?name=" + encodeURIComponent(who) : ""
  account.title = who ? "Signed in as " + who : ""
  account.setAttribute("aria-label", who ? who + ", menu" : "")
  account.querySelector(".initial").textContent = who ? [...who.replace(/^@/, "")][0].toUpperCase() : ""
  document.getElementById("who").textContent = who
  document.getElementById("who").hidden = document.getElementById("signout").hidden = !who
  said.textContent = answer.error || ""
}
// The list's reads, one at a time, while the rail holds a token: an answer
// asked for before main last gave or took the token is drawn no more, the
// token being the same from one sign-in to the next.
let watching = false
async function watch() {
  let seen = 0, under = -1
  while (token) {
    if (under !== signedIn) [seen, under] = [0, signedIn]
    try {
      const r = await fetch("/rail/list", {method: "POST", headers: {"Content-Type": "application/json"}, body: JSON.stringify({token, seen})})
      if (r.status === 503) break
      if (!r.ok) throw new Error(String(r.status))
      const text = await r.text()
      if (text && under === signedIn) {
        const answer = JSON.parse(text)
        seen = answer.seq
        show(answer)
      }
    } catch {
      said.textContent = "The list could not be read."
      await new Promise((r) => setTimeout(r, 2000))
    }
  }
  watching = false
}
function begin() {
  if (token && !watching) {
    watching = true
    watch()
  }
}
// The update's control, above the person's initial and on the foot, as cyfr
// says it stands (internal/desktop/update.go): a press names the step it is
// drawn for, one busy takes none, and the foot, which has no menu, offers the
// look for a newer release where there is nothing to update.
const ARROW = '<svg viewBox="0 0 24 24" width="20" height="20"><path d="M12 19V6M6.5 11.5 12 6l5.5 5.5" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"/></svg>'
const BANG = '<svg viewBox="0 0 24 24" width="20" height="20"><path d="M12 6v7.5M12 17.6v.1" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round"/></svg>'
const SPIN = '<span class="spin" aria-hidden="true"></span>'
function control(c, tiled) {
  const a = document.createElement(c.busy ? "span" : "a")
  a.className = "control" + (c.busy ? " busy" : c.failed ? " failed" : "")
  if (!c.busy) a.href = "/rail/update?step=" + c.step
  if (c.title) a.title = c.title
  const label = document.createElement("span")
  label.className = "name"
  label.textContent = c.label
  const mark = document.createElement("span")
  if (tiled) {
    mark.className = "tile"
    mark.setAttribute("aria-hidden", "true")
    mark.innerHTML = c.busy ? SPIN : c.failed ? BANG : ARROW
  } else if (c.busy) mark.className = "spin"
  a.append(...(tiled || c.busy ? [mark] : []), label)
  return a
}
function showUpdate(c) {
  const above = document.getElementById("update")
  above.hidden = !c
  above.replaceChildren(...(c ? [control(c, true)] : []))
  document.getElementById("updates").replaceChildren(control(c || {step: "check", label: "Check for updates"}, false))
}
let reading = false
async function watchUpdate() {
  if (reading) return
  reading = true
  for (let seen = 0; sessionStorage.getItem("update");) {
    try {
      const r = await fetch("/update/read", {method: "POST", headers: {"Content-Type": "application/json"}, body: JSON.stringify({token: sessionStorage.getItem("update"), seen})})
      if (r.status === 503) break
      if (!r.ok) throw new Error(String(r.status))
      const text = await r.text()
      if (text) {
        const answer = JSON.parse(text)
        seen = answer.seq
        showUpdate(answer.control)
      }
    } catch {
      await new Promise((r) => setTimeout(r, 2000))
    }
  }
  reading = false
}
show({cyfrs: []})
showUpdate(null)
begin()
watchUpdate()
