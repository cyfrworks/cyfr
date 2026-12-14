// The shipped vault page: every living entry by name, kind and status,
// whether a consent binds it and when it last changed, from `vault.status`,
// which never answers a value. An entry is added by asking CYFR for it
// (`cyfr.credential(name)`): the person types the value into CYFR's own
// prompt, it goes to the vault, and this page learns only whether an
// entry was saved. Entries are changed and removed on CYFR's Vault page,
// since a frame may make no vault change itself.
// Every text the page shows is set as text.

const cyfr = window.cyfr
const nameInput = document.getElementById("add-name")
const addButton = document.getElementById("add-button")
const refreshButton = document.getElementById("refresh-button")
const body = document.getElementById("entries-body")
const empty = document.getElementById("entries-empty")
const status = document.getElementById("status")

const state = {entries: [], busy: false}

// A read that is refused is tried again, the wait doubling from a second
// to ten: a window hidden behind another is refused until it is shown
// again (its frame is suspended), and it gives no sign when it is, so the
// next try after that reads and clears what the refusal said.
const RETRY_FIRST_MS = 1000
const RETRY_MOST_MS = 10000
const retry = {timer: null, wait: RETRY_FIRST_MS}

function say(text) {
  status.textContent = text || ""
}

function el(tag, className, text) {
  const node = document.createElement(tag)
  if (className) node.className = className
  if (text !== undefined && text !== null) node.textContent = String(text)
  return node
}

function changed(at) {
  if (typeof at !== "string") return "—"
  const date = new Date(at)
  return Number.isNaN(date.getTime()) ? "—" : date.toLocaleString()
}

// ---- reading -------------------------------------------------------------

async function load() {
  clearTimeout(retry.timer)
  retry.timer = null
  try {
    const answer = await cyfr.action("vault.status", {})
    state.entries = Array.isArray(answer && answer.entries) ? answer.entries : []
    render()
    retry.wait = RETRY_FIRST_MS
    return true
  } catch (error) {
    say(`The vault could not be read: ${error.message}`)
    retry.timer = setTimeout(async () => {
      if (await load()) say("")
    }, retry.wait)
    retry.wait = Math.min(retry.wait * 2, RETRY_MOST_MS)
    return false
  }
}

// ---- adding --------------------------------------------------------------

async function add() {
  const name = nameInput.value.trim()
  if (name === "") {
    say("Name the entry first.")
    nameInput.focus()
    return
  }
  if (state.busy) return
  state.busy = true
  addButton.disabled = true

  try {
    const {saved} = await cyfr.credential(name)
    if (saved) {
      nameInput.value = ""
      await load()
      say(`Saved ${name}.`)
    } else {
      say(`Nothing was saved for ${name}.`)
    }
  } catch (error) {
    say(`CYFR could not ask for ${name}: ${error.message}`)
  } finally {
    state.busy = false
    addButton.disabled = false
    nameInput.focus()
  }
}

// ---- drawing -------------------------------------------------------------

function row(entry) {
  const tr = el("tr")
  tr.dataset.entry = entry.name

  const name = el("th", "name", entry.name)
  name.scope = "row"
  tr.append(name)
  tr.append(el("td", null, entry.kind))
  tr.append(el("td", null, entry.status))
  tr.append(el("td", null, entry.bound ? "Yes" : "No"))
  tr.append(el("td", null, changed(entry.updated_at)))
  return tr
}

function render() {
  body.replaceChildren(...state.entries.map(row))
  empty.textContent = state.entries.length === 0 ? "No entries yet." : ""
}

// ---- wiring --------------------------------------------------------------

addButton.addEventListener("click", add)
nameInput.addEventListener("keydown", (event) => {
  if (event.key === "Enter") {
    event.preventDefault()
    add()
  }
})
refreshButton.addEventListener("click", async () => {
  if (await load()) say("Read again.")
})

if (cyfr) {
  cyfr.ready()
  load()
} else {
  say("This page runs inside CYFR.")
}
