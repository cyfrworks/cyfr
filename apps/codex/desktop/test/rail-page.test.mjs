// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {test} from "node:test"
import vm from "node:vm"

// The rail's own script (internal/desktop/assets/rail.js), run against
// stand-ins for its page: the elements it reads by id, and its list's
// reads, each answer in turn, then the cyfr that served it gone (503).
const asset = (name) => readFileSync(new URL(`../../internal/desktop/assets/${name}`, import.meta.url), "utf8")
const script = asset("rail.js")
const page = asset("rail.html")
const style = asset("rail.css")

// An element, found within another by its class alone, as the script does.
function element(tag) {
  const listeners = {}
  const e = {tag, hidden: false, textContent: "", className: "", title: "", value: "", style: {setProperty() {}}, dataset: {}, attributes: {}, children: [], parentElement: null,
    setAttribute(k, v) { e.attributes[k] = v },
    append(...c) { for (const one of c) { one.parentElement = e; e.children.push(one) } },
    replaceChildren(...c) { e.children = []; e.append(...c) },
    replaceWith(other) {
      const {children} = e.parentElement
      children[children.indexOf(e)] = other
      other.parentElement = e.parentElement
    },
    querySelectorAll: (selector) => e.children.flatMap((c) => [...(`.${c.className.split(" ")[0]}` === selector ? [c] : []), ...c.querySelectorAll(selector)]),
    querySelector: (selector) => e.querySelectorAll(selector)[0] ?? null,
    addEventListener(type, f) { (listeners[type] ??= []).push(f) },
    fire(type, over = {}) {
      const event = {prevented: false, preventDefault() { this.prevented = true }, stopPropagation() { this.stopped = true }, ...over}
      for (const f of listeners[type] ?? []) f(event)
      return event
    },
    focus() { e.focused = true }, select() { e.selected = true }}
  return e
}

// The rail shown with each of `answers` in turn, loaded with the read token
// `token`, told whether somebody is `signed` in, and drawn `as` main says.
// `answer` gives it another once it has drawn those, `rename` is main's change
// of its address, `went` is where its presses navigate, `reads` counts its
// reads of the list and `asked` is what each asked. Each of `controls` is in
// turn the answer to a read of the update's control under that token.
async function rail(answers, {token = "r", signed = true, as = "list", controls = []} = {}) {
  const ids = {cyfrs: element("ul"), said: element("p"), update: element("p"), updates: element("span"), account: element("a")}
  const initial = element("span")
  initial.className = "initial"
  ids.account.append(initial)
  for (const id of ["who", "signout"]) ids[id] = element(id === "who" ? "span" : "a")
  const went = []
  const onWindow = {}
  let more = null, reads = 0
  const location = {hash: "#read=" + token + (signed ? "" : "&signed=out") + "&as=" + as, assign: (to) => went.push(to)}
  const root = {dataset: {}}
  const kept = {}
  const left = [...answers]
  const asked = []
  const readings = controls.map((control, i) => ({control, seq: i + 1}))
  const fetch = async (to, {body}) => {
    if (to === "/update/read") {
      const answer = JSON.parse(body).token === token ? readings.shift() : undefined
      return answer ? {status: 200, ok: true, text: async () => JSON.stringify(answer)} : {status: 503, ok: false}
    }
    asked.push(JSON.parse(body))
    reads++
    if (!left.length) await new Promise((resolve) => { more = resolve })
    const answer = left.shift()
    return answer ? {status: 200, ok: true, text: async () => JSON.stringify(answer)} : {status: 503, ok: false}
  }
  vm.runInNewContext(script, {
    location, history: {replaceState() { location.hash = "" }}, addEventListener: (type, f) => { onWindow[type] = f },
    sessionStorage: {setItem(k, v) { kept[k] = v }, getItem: (k) => kept[k] ?? null}, URL, URLSearchParams, JSON, String, Promise, setTimeout, clearTimeout, fetch,
    document: {getElementById: (id) => ids[id], createElement: element, documentElement: root}
  })
  const settled = () => new Promise((resolve) => setImmediate(resolve))
  await settled()
  const labelOf = (a) => a.children[1]
  const changed = (hash) => onWindow.hashchange({newURL: "http://127.0.0.1:7340/rail/" + hash})
  return {ids, went, kept, reads: () => reads, asked: () => asked, as: () => root.dataset.as, scheme: () => root.dataset.scheme,
    // main's change of the address's fragment alone.
    fragment(hash) {
      location.hash = hash
      changed(hash)
    },
    // main's changes of the fragment, each heard once the last has landed.
    fragments(...hashes) {
      location.hash = hashes.at(-1)
      for (const hash of hashes) changed(hash)
    },
    // Each row as it reads: its tile, the name under it, its title and what
    // it says to a screen reader.
    rows: () => ids.cyfrs.children.map((li) => li.children[0]).map((a) => ({tile: a.children[0].textContent,
      name: labelOf(a).textContent, title: a.title, label: a.attributes["aria-label"]})),
    row: (address) => ids.cyfrs.querySelectorAll(".cyfr").find((a) => a.dataset.cyfr === address),
    async answer(one) {
      left.push(one)
      more()
      await settled()
    },
    rename(address) {
      location.hash = "#rename=" + encodeURIComponent(address)
      changed(location.hash)
    }}
}

const BOX = {cyfr: "http://127.0.0.1:7340", box: true, name: "cyfr"}
const ANA = {cyfr: "https://cyfr.example.com", name: "Ana's CYFR"}
const WORK = {cyfr: "https://work.example.org", name: "Work"}

test("the list offers Connect under the CYFRs, and Set up never", () => {
  assert.doesNotMatch(page, /id="setup"|rail\/setup/, "no Set up")
  assert.match(page, /<a class="way" id="connect" href="\/rail\/connect" aria-label="Connect to CYFR Server" title="Connect to CYFR Server">/,
    "+ under the CYFRs, named as the Connect page is")
})

// The update's control, above the person's initial and on the foot, is drawn
// as cyfr says it stands, signed in or not: its press names the step it is
// drawn for, one at work turns and takes no press, and with nothing to update
// the list shows none while the foot, which has no menu, offers the look.
test("the update's control is drawn as cyfr says, each step its own press, and none at work", async () => {
  const drawn = async (control, signed) => {
    const {ids} = await rail(signed ? [{cyfrs: [ANA], account: "@ana", seq: 1}] : [], {signed, controls: [control]})
    const of = (holder) => {
      const a = holder.children[0]
      return a && [a.tag, a.href, a.children.at(-1).textContent, a.title, a.className]
    }
    return [ids.update.hidden, of(ids.update), of(ids.updates)]
  }
  const app = {step: "app", label: "Update app", title: "Update the app to 0.0.2"}
  for (const signed of [true, false]) {
    const press = ["a", "/rail/update?step=app", "Update app", "Update the app to 0.0.2", "control"]
    assert.deepEqual(await drawn(app, signed), [false, press, press])
    const stack = ["a", "/rail/update?step=stack", "Update CYFR", "Update CYFR to 0.0.2", "control"]
    assert.deepEqual(await drawn({step: "stack", label: "Update CYFR", title: "Update CYFR to 0.0.2"}, signed), [false, stack, stack])
    for (const label of ["Downloading", "Restarting", "Updating"]) {
      const busy = ["span", undefined, label, "", "control busy"]
      assert.deepEqual(await drawn({step: "app", label, busy: true}, signed), [false, busy, busy], `${label} takes no press`)
    }
    const failed = ["a", "/rail/update?step=app", "Not updated", "", "control failed"]
    assert.deepEqual(await drawn({step: "app", label: "Not updated", failed: true}, signed), [false, failed, failed])
    assert.deepEqual(await drawn(undefined, signed), [true, undefined, ["a", "/rail/update?step=check", "Check for updates", "", "control"]])
  }
})

// The person signed in is the one thing that says whose CYFRs these are, the
// page having no heading of its own: at the list's foot, last, a round icon
// of one letter whose menu main draws (states.js account), and on the foot
// beside Sign out. With nobody named, as on a box, neither shows; with
// nobody signed in the rail is told so, reads no list, and its foot holds an update's control alone.
test("the person signed in is the list's last, one letter whose menu main draws, and the foot's, with Sign out; signed out, the foot holds an update's control alone", async () => {
  const signed = await rail([{cyfrs: [ANA], account: "@ana", seq: 1}])
  const {account, who, signout} = signed.ids
  const shown = () => [account.hidden, account.children[0].textContent, account.href, account.title, account.attributes["aria-label"], who.hidden,
    who.textContent, signout.hidden]
  assert.deepEqual(shown(), [false, "A", "/rail/account?name=%40ana", "Signed in as @ana", "@ana, menu", false, "@ana", false])
  await signed.answer({cyfrs: [ANA], account: "@ëmile-zola", seq: 2})
  assert.deepEqual(shown().slice(1, 3), ["Ë", "/rail/account?name=" + encodeURIComponent("@ëmile-zola")])
  for (const cyfrs of [[ANA], [BOX]]) {
    const {ids} = await rail([{cyfrs, seq: 1}])
    assert.deepEqual([ids.account.hidden, ids.who.hidden, ids.signout.hidden], [true, true, true], JSON.stringify(cyfrs))
  }
  const out = await rail([], {signed: false})
  assert.deepEqual([out.reads(), out.ids.account.hidden, out.ids.who.hidden, out.ids.signout.hidden, out.ids.updates.children.length], [0, true, true, true, 1],
    "signed out: no read of the list, an update's control alone")
  assert.match(page, /<a class="person" id="account" hidden><span class="initial" aria-hidden="true"><\/span><\/a>\n<\/nav>/, "last, and none before the first read")
  assert.match(page, /<footer id="foot"><span id="who" hidden><\/span><a href="\/rail\/signout" id="signout" hidden>Sign out<\/a><span id="updates" aria-live="polite"><\/span><\/footer>/)
  assert.doesNotMatch(page, /<h\d|class="mark"/, "no heading")
  assert.match(style, /#who\{min-width:0;overflow:hidden;text-overflow:ellipsis\}/, "a long @name ends in an ellipsis on the foot")
  assert.match(style, /#foot a\{[^}]*flex:none/, "and Sign out and an update keep their whole width")
})

// main tells the rail it shows, by a change of its fragment alone, that
// somebody signed in or out, with the read token, which may be the same: the
// rail is drawn anew, and reads the list only while somebody is.
test("the rail already shown reads the list as somebody signs in, under the token main gives, and as they sign out is drawn anew and reads none", async () => {
  for (const token of ["t2", "r"]) {
    const out = await rail([{cyfrs: [ANA], account: "@ana", seq: 1}], {signed: false})
    assert.equal(out.reads(), 0, "signed out: no list read")
    out.fragment("#read=" + token)
    await new Promise((resolve) => setImmediate(resolve))
    assert.deepEqual([out.kept, out.reads(), out.rows().map((r) => r.name), out.ids.who.textContent], [{read: token}, 2, [ANA.name], "@ana"],
      "signed in: read under it, the one the rail keeps, and the list drawn")
    out.fragment("#read=" + token + "&signed=out")
    assert.deepEqual([out.kept, out.rows(), out.ids.who.hidden, out.ids.signout.hidden], [{read: token}, [], true, true], "signed out: drawn anew")
    out.fragment("#rename=x")
    assert.deepEqual(out.kept, {read: token}, "a rename is no token")
  }
})

// The token is the same from one sign-in to the next: an answer asked for
// before main said they signed out is drawn no more, whether somebody signed in again
// by the time it comes or nobody did, and the rail reads anew from the first.
test("an answer asked for before a sign-out is drawn no more, whoever signed in since", async () => {
  const BEA = {cyfr: "https://bea.example.net", name: "Bea's CYFR"}
  const again = await rail([{cyfrs: [ANA], account: "@ana", seq: 1}], {token: "t"})
  again.fragment("#read=t&signed=out")
  again.fragment("#read=t")
  await again.answer({cyfrs: [ANA, WORK], account: "@ana", seq: 2})
  assert.deepEqual([again.rows(), again.ids.who.textContent], [[], ""], "signed in again: the answer asked for before is not drawn")
  assert.equal(again.asked().at(-1).seen, 0, "and the rail reads anew")
  await again.answer({cyfrs: [BEA], account: "@bea", seq: 4})
  assert.deepEqual([again.rows().map((r) => r.name), again.ids.who.textContent], [[BEA.name], "@bea"])
  const nobody = await rail([{cyfrs: [ANA], account: "@ana", seq: 1}], {token: "t"})
  nobody.fragment("#read=t&signed=out")
  const reads = nobody.reads()
  await nobody.answer({cyfrs: [ANA], account: "@ana", seq: 2})
  assert.deepEqual([nobody.rows(), nobody.ids.who.hidden, nobody.reads()], [[], true, reads], "nobody signed in: not drawn, and nothing read")
})

// main says whether it draws the rail as the list or as the foot, with each
// address it loads and as that changes: the page never guesses it from its
// shape. Each change of the fragment is read from its own navigation, so a
// token main gave is kept when another change lands before the page hears it;
// main gives the token again with each such change, which changes nothing
// where the page holds it already.
test("the rail is drawn as main says, the list or the foot, never as its shape suggests", async () => {
  const out = await rail([{cyfrs: [ANA], account: "@ana", seq: 1}], {signed: false, as: "foot"})
  assert.equal(out.as(), "foot", "as its first address says")
  out.fragments("#read=t&as=foot", "#as=list")
  assert.deepEqual([out.kept.read, out.as()], ["t", "list"], "the token of the first change, kept, and drawn as the second says")
  out.fragment("#as=foot")
  assert.deepEqual([out.as(), out.kept.read], ["foot", "t"], "a change of what it is drawn as alone keeps the token")
  await new Promise((resolve) => setImmediate(resolve))
  const [reads, rows] = [out.reads(), out.rows()]
  out.fragment("#read=t&as=list")
  await new Promise((resolve) => setImmediate(resolve))
  assert.deepEqual([out.as(), out.kept.read, out.reads(), out.rows()], ["list", "t", reads, rows],
    "the token it holds, given again with what it is drawn as, draws nothing anew and reads nothing more")
  // Light or dark, as the page beside it shows: told the same way.
  assert.equal(out.scheme(), undefined, "told nothing, it is as the system is")
  out.fragment("#as=list&scheme=light")
  assert.deepEqual([out.as(), out.scheme()], ["list", "light"])
  out.fragment("#as=list&scheme=system")
  assert.equal(out.scheme(), "system")
  assert.match(asset("tokens.css"), /html\[data-scheme=light\]\{color-scheme:light\}\s*html\[data-scheme=dark\]\{color-scheme:dark\}/)
  assert.doesNotMatch(style, /@media[^{]*(aspect-ratio|width|height)/, "no rule from its shape")
  assert.match(style, /\[data-as=foot\] nav\{display:none\}/)
})

// No name breaks over two lines in the list: each keeps one line, cut short
// with an ellipsis, its whole name in its row's title and label.
test("a name in the list keeps one line", async () => {
  const long = {cyfr: "https://a-very-long-address.example.com", name: "a-very-long-address.example.com"}
  const {rows} = await rail([{cyfrs: [long], seq: 1}])
  assert.deepEqual(rows()[0], {tile: "AV", name: long.name, title: long.cyfr, label: long.name + ", " + long.cyfr})
  assert.match(asset("rail.css"), /\.name\{[^}]*white-space:nowrap[^}]*text-overflow:ellipsis/)
})

// What each CYFR is called is cyfr's to say (internal/desktop rail.go
// railNow), so the page shows the name it answers; every row's title stays
// its address, which a screen reader hears beside the name.
test("each CYFR reads the name cyfr answers for it, with its address beside it", async () => {
  const local = "http://h-xeypbemm44chehc5.localhost:4000"
  const {rows} = await rail([{seq: 1, cyfrs: [
    {cyfr: local, name: "cyfr"},
    {cyfr: "https://cyfr.example.com", name: "cyfr.example.com"},
    {cyfr: "https://home.example.com", name: "moonmoon · home"},
    {cyfr: "https://ada.example.net", name: "ada-lovelace"}
  ]}])
  assert.deepEqual(rows(), [
    {tile: "C", name: "cyfr", title: local, label: "cyfr, " + local},
    {tile: "CE", name: "cyfr.example.com", title: "https://cyfr.example.com", label: "cyfr.example.com, https://cyfr.example.com"},
    {tile: "MH", name: "moonmoon · home", title: "https://home.example.com", label: "moonmoon · home, https://home.example.com"},
    {tile: "AL", name: "ada-lovelace", title: "https://ada.example.net", label: "ada-lovelace, https://ada.example.net"}
  ])
})

// An apostrophe ends no word: a name's letters are its words'.
test("a tile's letters skip an apostrophe within a word", async () => {
  const {rows} = await rail([{seq: 1, cyfrs: [
    {cyfr: "http://h-aaaaaaaaaaaaaaaa.localhost:4000", name: "Hana's bakery"},
    {cyfr: "http://h-bbbbbbbbbbbbbbbb.localhost:4000", name: "Iris\u2019s place"},
    {cyfr: "http://h-cccccccccccccccc.localhost:4000", name: "O'Brien"}
  ]}])
  assert.deepEqual(rows().map((r) => r.tile), ["HB", "IP", "O"])
})

// A tile's letters are whole characters: a name that begins outside the
// basic plane shows that letter, never half of its pair.
test("a tile's letters are whole characters, also outside the basic plane", async () => {
  const {rows} = await rail([{seq: 1, cyfrs: [
    {cyfr: "http://h-aaaaaaaaaaaaaaaa.localhost:4000", name: "\u{20BB7}野"},
    {cyfr: "http://h-bbbbbbbbbbbbbbbb.localhost:4000", name: "\u{1D400}da-\u{1D401}ob"}
  ]}])
  assert.deepEqual(rows().map((r) => r.tile), ["\u{20BB7}", "\u{1D400}\u{1D401}"])
})

test("a row's menu is asked of main under that CYFR's address and the name its row shows", async () => {
  const {row, went} = await rail([{cyfrs: [ANA, WORK], seq: 1}])
  row(WORK.cyfr).fire("contextmenu")
  assert.deepEqual(went, ["/rail/menu?cyfr=" + encodeURIComponent(WORK.cyfr) + "&name=" + encodeURIComponent(WORK.name)])
})

// The field a row takes a name in, where main asked for one (#rename).
async function renaming(address = ANA.cyfr) {
  const shown = await rail([{cyfrs: [ANA, WORK], seq: 1}])
  shown.rename(address)
  const field = shown.row(address)?.children[1]
  return {...shown, field}
}

test("a row main asks to rename takes the name in its own place: Return gives it to main, under that CYFR's address", async () => {
  const {field, went, rows, row} = await renaming()
  assert.deepEqual([field.tag, field.value, field.maxLength, field.attributes["aria-label"]], ["input", ANA.name, 40, "Name for " + ANA.cyfr])
  assert.ok(field.focused && field.selected, "ready to type over")
  assert.equal(row(WORK.cyfr).children[1].tag, "span", "no other row does")
  field.value = "  Ana & Bo's office  "
  assert.ok(field.fire("keydown", {key: "o"}).stopped, "a key typed is the field's, not the row's")
  assert.deepEqual(went, [])
  field.fire("keydown", {key: "Enter"})
  assert.deepEqual(went, ["/rail/name?cyfr=" + encodeURIComponent(ANA.cyfr) + "&name=" + encodeURIComponent("Ana & Bo's office")])
  field.fire("keydown", {key: "Enter"})
  field.fire("blur")
  assert.equal(went.length, 1, "once")
  assert.equal(rows()[0].name, ANA.name, "the row is drawn again, as cyfr last answered it")
})

test("a name left by Escape, by leaving the field, empty or unchanged goes nowhere, and the row is drawn again", async () => {
  for (const [why, value, end] of [["Escape", "Other", (f) => f.fire("keydown", {key: "Escape"})], ["left", "Other", (f) => f.fire("blur")],
    ["empty", "   ", (f) => f.fire("keydown", {key: "Enter"})], ["unchanged", ANA.name, (f) => f.fire("keydown", {key: "Enter"})]]) {
    const {field, went, rows} = await renaming()
    field.value = value
    end(field)
    assert.deepEqual([went, rows()[0].name], [[], ANA.name], why)
  }
  const {row, went, rename} = await renaming("https://gone.example")
  assert.equal(row(ANA.cyfr).children[1].tag, "span", "a CYFR the list does not hold renames none")
  rename(WORK.cyfr)
  assert.equal(row(WORK.cyfr).children[1].tag, "input", "asked again, for one it holds")
  assert.deepEqual(went, [])
})

test("a list read while a row takes a name leaves the field as it is, and is drawn once the name ends", async () => {
  const {field, rows, row, answer, went} = await renaming()
  field.value = "Typing"
  await answer({cyfrs: [{...ANA, name: "Renamed elsewhere"}, WORK], seq: 2})
  assert.equal(row(ANA.cyfr).children[1], field, "the field stands")
  assert.equal(field.value, "Typing")
  field.fire("keydown", {key: "Escape"})
  assert.deepEqual([rows()[0].name, went], ["Renamed elsewhere", []])
})
