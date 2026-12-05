// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {afterEach, beforeEach, describe, test} from "node:test"

import ShellPage, {desktopKey, focusOf, shellKeyOf, threadOf} from "../../js/hooks/shell_page.js"

const ORIGIN = "https://cyfr.example"
let windowListeners
function at(href) {
  windowListeners = {}
  globalThis.window = {
    location: {origin: ORIGIN, href: ORIGIN + href},
    addEventListener: (type, fn) => (windowListeners[type] = fn),
    removeEventListener: (type, fn) => {
      if (windowListeners[type] === fn) delete windowListeners[type]
    }
  }
}
beforeEach(() => at("/a/@alice"))
afterEach(() => delete globalThis.window)

// The hook as LiveView mounts it: the shell's pushes it handles, the
// events it pushes (`page_shown` apart, which `shown` reads), and the page
// moves it asks for.
function mount() {
  const handlers = {}
  const pushed = []
  const moves = []
  const patches = []
  const replies = []
  const hook = Object.create(ShellPage)
  Object.assign(hook, {
    el: {},
    handleEvent: (event, fn) => (handlers[event] = fn),
    pushEvent: (event, payload, onReply) => {
      if (event === "page_shown") return shown.push(payload)
      pushed.push({event, payload})
      if (onReply) replies.push(onReply)
    },
    js: () => ({
      navigate: (to, opts) => moves.push(opts && opts.replace ? {to, replace: true} : to),
      patch: (to, opts) => patches.push({to, opts})
    })
  })
  const shown = []
  hook.mounted()
  return {hook, handlers, pushed, moves, shown, patches, replies}
}

describe("the shell's navigate", () => {
  test("moves the page to the Dashboard page the shell names", () => {
    const {handlers, moves} = mount()
    handlers.navigate({to: "/a/@alice/schedules"})
    assert.deepEqual(moves, ["/a/@alice/schedules"])
  })

  // The shell names the address of the thread it now shows, in place of
  // the one before it in the history.
  test("moves the page to the address of the thread shown, in the current address's place", () => {
    const {handlers, moves} = mount()
    handlers.navigate({to: "/a/@alice/workspace/thr_01", replace: true})
    assert.deepEqual(moves, [{to: "/a/@alice/workspace/thr_01", replace: true}])
  })

  test("moves nowhere for an address off this origin or of another shape", () => {
    const {handlers, moves} = mount()
    handlers.navigate({to: "https://example.com/a"})
    handlers.navigate({to: "//example.com/a"})
    handlers.navigate({to: 42})
    handlers.navigate({})
    assert.deepEqual(moves, [])
  })
})

// A document whose `createElement` hands out anchors that record their
// clicks, for the shell's download.
function withAnchors(run) {
  const anchors = []
  globalThis.document = {
    createElement: (tag) => {
      const anchor = {tag, clicks: 0, click() { this.clicks++ }}
      anchors.push(anchor)
      return anchor
    }
  }
  try {
    run(anchors)
  } finally {
    delete globalThis.document
  }
}

describe("the shell's download", () => {
  test("fetches a file's address through an anchor marked download, the page moving nowhere", () => {
    withAnchors((anchors) => {
      const {handlers, moves, patches} = mount()
      handlers.download({url: "/a/@alice/attachments/msg_01/report.pdf"})
      assert.deepEqual(
        anchors.map(({tag, href, download, clicks}) => ({tag, href, download, clicks})),
        [{tag: "a", href: "/a/@alice/attachments/msg_01/report.pdf", download: "", clicks: 1}]
      )
      assert.deepEqual([moves, patches], [[], []])
    })
  })

  test("fetches nothing for an address off this origin or of another shape", () => {
    withAnchors((anchors) => {
      const {handlers} = mount()
      handlers.download({url: "https://example.com/file"})
      handlers.download({url: "//example.com/file"})
      handlers.download({url: 42})
      handlers.download({})
      assert.deepEqual(anchors, [])
    })
  })
})

describe("a desktop address naming a tincture", () => {
  test("is handed to the shell when the hook mounts on it", () => {
    at("/a/@alice?publisher=local&tincture_name=palette-app")
    const {pushed} = mount()
    assert.deepEqual(pushed, [{event: "focus_named", payload: {publisher: "local", name: "palette-app"}}])
  })

  test("is handed to the shell when the page moves to it", () => {
    const {pushed} = mount()
    assert.deepEqual(pushed, [])
    windowListeners["phx:page-loading-stop"]({detail: {kind: "redirect", to: ORIGIN + "/?publisher=local&tincture_name=w"}})
    assert.deepEqual(pushed, [{event: "focus_named", payload: {publisher: "local", name: "w"}}])
  })

  // The named address is used once: the shell's answer names the desktop's
  // plain address, which replaces it, so a reconnect or Back opens nothing.
  test("is replaced by the desktop's plain address the shell answers with", () => {
    at("/a/@alice?publisher=local&tincture_name=palette-app")
    const {replies, patches} = mount()
    assert.deepEqual(patches, [])
    assert.equal(replies.length, 1)
    replies[0]({desktop: "/a/@alice"})
    assert.deepEqual(patches, [{to: "/a/@alice", opts: {replace: true}}])
  })

  // A LiveView that joins again after a reconnect replays its first join's
  // stop, with the address that join was at.
  test("is not handed to the shell again when a rejoin replays the first join's address", () => {
    at("/a/@alice")
    const {pushed} = mount()
    windowListeners["phx:page-loading-stop"]({
      detail: {kind: "initial", to: ORIGIN + "/a/@alice?publisher=local&tincture_name=palette-app"}
    })
    assert.deepEqual(pushed, [])
  })

  test("moves nowhere on an answer that names no address of this origin", () => {
    at("/a/@alice?publisher=local&tincture_name=palette-app")
    const {replies, patches} = mount()
    replies[0]({desktop: "//example.com/"})
    replies[0]({})
    assert.deepEqual(patches, [])
  })

  test("is no longer heard once the hook is gone", () => {
    const {hook} = mount()
    hook.destroyed()
    assert.equal(windowListeners["phx:page-loading-stop"], undefined)
  })
})

// The canvases are picked on Aqua's page: `canvases` is no key of the
// shell's.
describe("an address of the shell naming canvases", () => {
  test("hands the shell nothing when the hook mounts on it, or when the page moves to it", () => {
    at("/a/@alice/?shell=canvases")
    const {pushed} = mount()
    windowListeners["phx:page-loading-stop"]({detail: {kind: "patch", to: ORIGIN + "/a/@alice/?shell=canvases"}})
    assert.deepEqual(pushed, [])
  })
})

describe("a desktop address naming the person's threads", () => {
  test("is handed to the shell as its key, with the thread it names", () => {
    at("/a/@alice/?shell=threads&ref=thread_1")
    const {pushed} = mount()
    assert.deepEqual(pushed, [{event: "shell_key", payload: {key: "threads", ref: "thread_1"}}])
  })

  test("is handed to the shell without a ref when it names none, and when the page moves to it", () => {
    const {pushed} = mount()
    windowListeners["phx:page-loading-stop"]({detail: {kind: "patch", to: ORIGIN + "/?shell=threads"}})
    assert.deepEqual(pushed, [{event: "shell_key", payload: {key: "threads"}}])
  })
})

describe("a workspace thread's address", () => {
  // The address the shell begins at names the screen's first thread: at
  // the hook's mount and at the shell's rejoin, no move, so the shell keeps
  // no thread it came from. A page's join is no beginning of the shell's.
  test("is handed to the shell as its first thread when the hook mounts on it", () => {
    at("/a/@alice/workspace/thr_01")
    const {pushed} = mount()
    assert.deepEqual(pushed, [{event: "switch_canvas", payload: {canvas: "thr_01", first: true}}])
  })

  test("is handed to the shell as its first thread when the shell joins again", () => {
    at("/a/@alice/workspace/thr_03")
    const {hook, pushed} = mount()
    pushed.length = 0
    hook.reconnected()
    assert.deepEqual(pushed, [{event: "switch_canvas", payload: {canvas: "thr_03", first: true}}])
  })

  // One navigation from the daily thread's address to a workspace
  // thread's: the move's stop, then the new page's join's stop, at the
  // address it moved to.
  test("is a move, never the shell's first, at both stops of a navigation to it", () => {
    const {pushed} = mount()
    windowListeners["phx:page-loading-stop"]({detail: {kind: "redirect", to: ORIGIN + "/a/@alice/workspace/thr_02"}})
    window.location.href = ORIGIN + "/a/@alice/workspace/thr_02"
    windowListeners["phx:page-loading-stop"]({detail: {kind: "initial", to: ORIGIN + "/a/@alice/workspace/thr_02"}})
    assert.deepEqual(pushed, [
      {event: "switch_canvas", payload: {canvas: "thr_02"}},
      {event: "switch_canvas", payload: {canvas: "thr_02"}}
    ])
  })

  test("is handed to the shell when the page moves to it", () => {
    const {pushed} = mount()
    windowListeners["phx:page-loading-stop"]({detail: {kind: "patch", to: ORIGIN + "/a/@alice/workspace/thr_02"}})
    assert.deepEqual(pushed, [{event: "switch_canvas", payload: {canvas: "thr_02"}}])
  })
})

describe("threadOf", () => {
  test("reads the thread a workspace thread's address names, decoded", () => {
    assert.equal(threadOf("/a/@alice/workspace/thr_01", ORIGIN), "thr_01")
    assert.equal(threadOf("/a/@alice/workspace/thr_01/", ORIGIN), "thr_01")
    assert.equal(threadOf("/a/@alice/workspace/thr%2001", ORIGIN), "thr 01")
  })

  test("names none on any other address, another origin's or one that does not decode", () => {
    for (const href of [
      "/",
      "/a/@alice",
      "/a/@alice/workspace",
      "/a/@alice/workspace/thr_01/more",
      "/workspace/thr_01",
      "https://other.example/a/@alice/workspace/thr_01",
      "/a/@alice/workspace/%E0%A4%A"
    ]) {
      assert.equal(threadOf(href, ORIGIN), null, href)
    }
  })
})

describe("shellKeyOf", () => {
  test("reads the threads key on the shell's addresses alone", () => {
    for (const path of ["/", "/a", "/a/@alice", "/a/@alice/"]) {
      assert.equal(shellKeyOf(path + "?shell=threads", ORIGIN), "threads", path)
    }
    assert.equal(shellKeyOf("/a/@alice/compendium?shell=threads", ORIGIN), null)
    assert.equal(shellKeyOf("https://other.example/?shell=threads", ORIGIN), null)
  })

  test("names no other key", () => {
    for (const key of ["canvases", "desktops", "aqua", "chat", "schedules", ""]) {
      assert.equal(shellKeyOf("/?shell=" + key, ORIGIN), null, key)
    }
    assert.equal(shellKeyOf("/", ORIGIN), null)
  })
})

describe("focusOf", () => {
  test("reads the desktop's addresses alone", () => {
    for (const path of ["/", "/a", "/a/@alice", "/a/@alice/"]) {
      assert.deepEqual(focusOf(path + "?publisher=p&tincture_name=n", ORIGIN), {publisher: "p", name: "n"}, path)
    }
    assert.equal(focusOf("/a/@alice/compendium?publisher=p&tincture_name=n", ORIGIN), null)
    assert.equal(focusOf("https://other.example/?publisher=p&tincture_name=n", ORIGIN), null)
  })

  test("needs both names", () => {
    assert.equal(focusOf("/?publisher=p", ORIGIN), null)
    assert.equal(focusOf("/?tincture_name=n", ORIGIN), null)
  })
})

// An element at `path`, a list of the selectors it sits inside.
const el = (inside = [], extra = {}) => ({
  closest: (selector) => (selector.split(",").map((s) => s.trim()).some((s) => inside.includes(s)) ? {} : null),
  ...extra
})

describe("the desktop's keys", () => {
  test("an arrow, Enter or Escape typed on the desktop is the shell's keynav", () => {
    const {pushed} = mount()
    windowListeners.keydown({key: "Enter", target: el()})
    windowListeners.keydown({key: "ArrowLeft", target: el()})
    windowListeners.keydown({key: "a", target: el()})
    assert.deepEqual(pushed, [
      {event: "keynav", payload: {key: "Enter"}},
      {event: "keynav", payload: {key: "ArrowLeft"}}
    ])
  })

  test("a key typed in a field or over the canvas stays there", () => {
    for (const inside of [["input"], ["textarea"], ["#page-layer"], ["#chat-sheet"], ["#aqua-panel-sheet"], ["#shell-large-view"], ["dialog[open]"]]) {
      assert.equal(desktopKey({key: "Enter", target: el(inside)}), false, inside[0])
    }
    assert.equal(desktopKey({key: "Enter", target: el([], {isContentEditable: true})}), false)
  })

  // Sol's probe (#3433): Enter on a shelf control activates that control
  // alone; reaching the picker too, it would launch a tincture behind it.
  test("Enter on a shelf control is not also the picker keynav", () => {
    assert.equal(desktopKey({key: "Enter", target: el([])}), true)
    for (const control of ["button", "a[href]"]) {
      assert.equal(desktopKey({key: "Enter", target: el([control, "#shelf-end"])}), false, control)
    }
  })

  test("a key with a modifier held is not the picker's", () => {
    for (const mod of ["ctrlKey", "altKey", "metaKey"]) {
      assert.equal(desktopKey({key: "ArrowLeft", [mod]: true, target: el()}), false, mod)
    }
  })

  test("is no longer heard once the hook is gone", () => {
    const {hook} = mount()
    hook.destroyed()
    assert.equal(windowListeners.keydown, undefined)
  })
})

describe("a Dashboard page over the desktop", () => {
  test("is told to the shell when the hook mounts, and on each move that changes it", () => {
    at("/a/@alice/settings")
    const {shown} = mount()
    assert.deepEqual(shown, [{desktop: false}])

    windowListeners["phx:page-loading-stop"]({detail: {kind: "redirect", to: ORIGIN + "/a/@alice/vault"}})
    assert.deepEqual(shown, [{desktop: false}], "a move between two pages changes nothing")

    windowListeners["phx:page-loading-stop"]({detail: {kind: "redirect", to: ORIGIN + "/a/@alice"}})
    assert.deepEqual(shown, [{desktop: false}, {desktop: true}])
  })

  test("a workspace thread's address is its canvas, no page", () => {
    at("/a/@alice/workspace/thr_01")
    assert.deepEqual(mount().shown, [{desktop: true}])
  })

  test("the desktop's own addresses are no page", () => {
    for (const path of ["/", "/a", "/a/@alice", "/a/@alice/?publisher=p&tincture_name=n"]) {
      at(path)
      assert.deepEqual(mount().shown, [{desktop: true}], path)
    }
  })
})
