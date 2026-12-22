"use strict"
// The card beside the update's control, as cyfr says it (internal/desktop/
// update.go): a line, the question, a command to run in a terminal, a restart
// still wanted, or what failed. Every press is a navigation to an address main
// alone answers (states.js ACTS): the page starts nothing itself.
//
// The page's one read token, from the address main loaded, kept for this view
// alone; main says in the fragment what the rail is drawn as and whether the
// page beside it shows light or dark, as it tells the rail.
const heard = (hash) => {
  const asked = new URLSearchParams(hash.slice(1))
  if (asked.get("read")) sessionStorage.setItem("read", asked.get("read"))
  if (asked.has("as")) document.documentElement.dataset.as = asked.get("as")
  if (asked.has("scheme")) document.documentElement.dataset.scheme = asked.get("scheme")
  history.replaceState(null, "", "/update/")
}
heard(location.hash)
const $ = (id) => document.getElementById(id)
// How long a line stands before it leaves by itself.
const LINE_MS = 6000
let leaving = 0
const press = (address) => location.assign(address)
// Main lays the view out at the card's own height, beside the control where
// the rail draws one and beside the person's initial where not. A question
// and a command were asked for, so they take the keyboard.
let laid = ""
function size() {
  if (!shown) return
  const {control, card} = shown
  const asked = card.kind === "question" || card.kind === "terminal"
  const at = "/update/size?height=" + Math.ceil($("card").getBoundingClientRect().height + 20) + "&at=" + (control ? "control" : "person") + "&keys=" + (asked ? 1 : 0)
  if (at !== laid) press(laid = at)
}
let shown = null
function show(r) {
  const c = r.card
  shown = c ? r : null
  $("card").hidden = !c
  clearTimeout(leaving)
  if (!c) return
  const question = c.kind === "question"
  const leaves = c.kind === "line" && !c.stays
  $("card").className = c.kind + (leaves || question ? "" : " closes")
  $("title").hidden = !c.title
  $("title").textContent = c.title || ""
  $("says").replaceChildren(...c.says.map((said) => {
    const p = document.createElement("p")
    p.textContent = said
    return p
  }))
  $("command").hidden = $("copy").hidden = !c.command
  $("command").textContent = c.command || ""
  $("copy").textContent = "Copy"
  $("yes").hidden = !(question || c.step)
  $("yes").textContent = question ? "Update" : c.kind === "restart" ? "Restart" : "Try again"
  $("yes").href = question ? "/update/start?offer=" + c.offer : "/update/press?step=" + c.step
  $("no").hidden = !question
  $("close").hidden = leaves || question
  $("more").hidden = !c.details
  $("details").textContent = c.details || ""
  open(false)
  if (question) $("no").focus()
  else if (c.command) $("copy").focus()
  if (leaves) leaving = setTimeout(() => press("/update/close"), LINE_MS)
  size()
}
function open(whole) {
  $("details").hidden = !whole
  $("more").setAttribute("aria-expanded", String(whole))
}
$("more").addEventListener("click", () => {
  open($("details").hidden)
  size()
})
$("copy").addEventListener("click", () => navigator.clipboard.writeText($("command").textContent).then(
  () => { $("copy").textContent = "Copied" }, () => { $("copy").textContent = "Select it to copy" }))
addEventListener("resize", size)
document.addEventListener("keydown", (e) => { if (e.key === "Escape") press("/update/close") })
async function watch() {
  for (let seen = 0;;) {
    try {
      const r = await fetch("/update/read", {method: "POST", headers: {"Content-Type": "application/json"}, body: JSON.stringify({token: sessionStorage.getItem("read"), seen})})
      if (r.status === 503) return
      if (!r.ok) throw new Error(String(r.status))
      const text = await r.text()
      if (text) {
        const answer = JSON.parse(text)
        seen = answer.seq
        show(answer)
      }
    } catch {
      await new Promise((r) => setTimeout(r, 2000))
    }
  }
}
addEventListener("hashchange", (e) => { heard(new URL(e.newURL).hash) })
watch()
