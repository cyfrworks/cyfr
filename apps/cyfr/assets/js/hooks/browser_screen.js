// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The screen of Aqua's browser, in its window on a workspace thread's
// canvas (PrismWeb.ShellLive.BrowserLive), and the person's hand on it:
// noVNC draws it and turns their pointer into what the screen takes, over
// this view's own events. The view names the connection the page is on
// (data-screen). A new name is a new stream from its start, so the hook
// begins again with nothing of the one before; no name ends it. The screen's
// size may change under a connection that stands, which noVNC follows.
//
// How large the screen stands here goes as "browser_view" {width, height},
// in CSS pixels: at once when the view first shows it, which is what the
// view asks for the screen with, and again SETTLE_MS after it last changed,
// which the screen takes as it stands.
//
// Bytes come as "browser_screen" {screen, n, bytes}, the connection's nth
// message. What the page says goes as "browser_say" {screen, taken}: how
// many messages it took and, in `typed_secret`, which CyfrWeb.LiveSerializer
// takes out before a log or a report can hold it, the next bytes for the
// screen. Both are gathered into one push each SAY_MS, the first at once.
// At most IN_FLIGHT pushes with bytes are on their way, of at most
// PART_BYTES each, until the view says how many the screen took
// ("browser_taken" {screen, n}).
//
// Keys are taken by a text area over the screen that shows nothing, since
// a canvas is given no composed text, no paste and no phone's keyboard.
// Printable ASCII goes as keys, any other text through the clipboard and
// Control+V: a key the screen's keyboard does not have is not always
// typed right.

export const PART_BYTES = 16384
export const IN_FLIGHT = 4
export const SAY_MS = 33
// How long a changed size has stood before it is said, and the sizes the view
// takes: smaller is no size a screen stands at.
export const SETTLE_MS = 300
const LEAST = 16
const MOST = 4096
const OPEN = ["starting", "showing", "waiting"]
// How long after the person's last press what the browser copied is theirs.
export const COPY_MS = 5000
// ASCII up to this many characters is typed; longer goes as a paste does.
const TYPED_MOST = 64

const KEYS = {backspace: 0xff08, enter: 0xff0d, control: 0xffe3, v: 0x76}
// What stands before the text the text area holds, for a phone's keyboard
// to delete, since one that deletes in an empty field says nothing.
export const PAD = "________"

const LOCKS = ["CapsLock", "NumLock", "ScrollLock"]
const ALTS = ["AltLeft", "AltRight"]
const METAS = ["MetaLeft", "MetaRight"]

const printable = (keysym) => keysym >= 0x20 && keysym <= 0x7e
const ascii = (text) => /^[\x20-\x7e\n]*$/.test(text)
const single = (key) => typeof key === "string" && [...key].length === 1

export function encode(bytes) {
  let text = ""
  for (let i = 0; i < bytes.length; i += 8192) text += String.fromCharCode(...bytes.subarray(i, i + 8192))
  return btoa(text)
}

export function decode(base64) {
  const text = atob(base64)
  const bytes = new Uint8Array(text.length)
  for (let i = 0; i < text.length; i++) bytes[i] = text.charCodeAt(i)
  return bytes
}

// One connection, as noVNC takes one: a WebSocket's members. What comes
// before noVNC listens waits for it.
export class Channel {
  constructor(name, push, env) {
    this.name = name
    this.push = push
    this.env = env
    this.binaryType = "arraybuffer"
    this.protocol = ""
    this.readyState = "open"
    this.onopen = null
    this.onclose = null
    this.onerror = null
    this.onmessage = null
    this.early = []
    this.taken = 0
    this.told = 0
    this.waiting = []
    this.said = 0
    this.through = 0
    this.timer = null
    this.last = -Infinity
  }

  // noVNC's: bytes for the screen. It writes the next into the same buffer.
  send(bytes) {
    this.waiting.push(new Uint8Array(bytes))
    this.schedule()
  }

  close() {
    if (this.readyState === "closed") return
    this.readyState = "closed"
    this.env.clearTimeout(this.timer)
    this.waiting = []
    this.early = []
    this.onclose?.({})
  }

  // Bytes of the screen, handed to noVNC once it listens.
  take(n, base64) {
    this.early.push([n, base64])
    this.deliver()
  }

  deliver() {
    while (this.onmessage && this.early.length > 0 && this.readyState === "open") {
      const [n, base64] = this.early.shift()
      this.onmessage({data: decode(base64).buffer})
      this.taken = n
    }
    this.schedule()
  }

  // The screen took the first n pushes with bytes.
  let(n) {
    this.through = Math.max(this.through, n)
    this.schedule()
  }

  sayable() {
    return this.waiting.length > 0 && this.said - this.through < IN_FLIGHT
  }

  schedule() {
    if (this.timer !== null || this.readyState !== "open") return
    if (!this.sayable() && this.taken === this.told) return
    const wait = this.last + SAY_MS - this.env.now()
    if (wait <= 0) return this.say()
    this.timer = this.env.setTimeout(() => {
      this.timer = null
      this.say()
    }, wait)
  }

  say() {
    this.last = this.env.now()
    const said = {screen: this.name, taken: this.taken}
    this.told = this.taken
    if (this.sayable()) {
      this.said++
      said.typed_secret = {screen: encode(this.part())}
    }
    this.push("browser_say", said)
    this.schedule()
  }

  // The next bytes waiting, as many as one push may carry.
  part() {
    const parts = []
    let size = 0
    while (this.waiting.length > 0 && size < PART_BYTES) {
      const next = this.waiting[0]
      const fits = next.subarray(0, PART_BYTES - size)
      parts.push(fits)
      size += fits.length
      if (fits.length === next.length) this.waiting.shift()
      else this.waiting[0] = next.subarray(fits.length)
    }
    const bytes = new Uint8Array(size)
    let at = 0
    for (const part of parts) {
      bytes.set(part, at)
      at += part.length
    }
    return bytes
  }
}

// What the person types, as the screen's keys and its clipboard.
export class Typing {
  constructor(area, rfb, Keyboard, mac) {
    this.area = area
    this.rfb = rfb
    this.mac = mac
    this.held = new Map()
    this.keyboard = new Keyboard(area)
    this.keyboard.onkeyevent = (keysym, code, down) => this.key(keysym, code, down)
    // Before the keyboard's own listeners, which take every key they see.
    this.listeners = [
      ["keydown", (e) => this.keydown(e)],
      ["input", (e) => this.input(e)],
      ["compositionend", () => this.flush()],
      ["paste", (e) => this.pasted(e)],
      ["copy", (e) => e.preventDefault()],
      ["cut", (e) => e.preventDefault()],
      ["blur", () => this.release()]
    ]
    for (const [name, listen] of this.listeners) area.addEventListener(name, listen)
    this.keyboard.grab()
    this.clear()
  }

  end() {
    this.keyboard.ungrab()
    for (const [name, listen] of this.listeners) this.area.removeEventListener(name, listen)
    this.area.value = ""
  }

  // A printable key goes by what it types and not by where it is, since the
  // screen's keyboard is another one than the person's. A Mac's Command is
  // the screen's Control.
  key(keysym, code, down) {
    if (this.mac && METAS.includes(code)) {
      keysym = KEYS.control
      code = "ControlLeft"
    }
    if (down) this.held.set(code, keysym)
    else this.held.delete(code)
    this.rfb.sendKey(keysym, printable(keysym) ? undefined : code, down)
  }

  release() {
    for (const [code, keysym] of [...this.held]) this.key(keysym, code, false)
  }

  // A key the keyboard is not to have: text on its way to the text area, a
  // lock, which the screen needs none of as each key names what it types,
  // and the press that pastes, which the browser answers with the paste.
  keydown(e) {
    const mine = e.isComposing || e.keyCode === 229 || e.key === "Dead" || LOCKS.includes(e.key)
    const command = e.ctrlKey || e.metaKey
    if (mine || (command && !e.altKey && e.key?.toLowerCase() === "v")) return e.stopImmediatePropagation()
    if (single(e.key) && !ascii(e.key)) {
      e.stopImmediatePropagation()
      e.preventDefault()
      return this.paste(e.key)
    }
    this.clear()
  }

  // What a composition holds is typed as it grows while it is ASCII, as a
  // phone's keyboard composes a word; any other waits until it is chosen.
  input(e) {
    if (e.isComposing && !ascii(this.area.value)) return
    this.flush(e.isComposing)
  }

  // The difference between what the text area held and what it holds.
  flush(composing = false) {
    const before = [...this.known]
    const now = [...this.area.value]
    let same = 0
    while (same < before.length && before[same] === now[same]) same++
    for (let i = same; i < before.length; i++) this.press(KEYS.backspace)
    this.known = this.area.value
    this.type(now.slice(same).join(""))
    if (!composing) this.clear()
  }

  clear() {
    if (this.area.value !== PAD) this.area.value = PAD
    this.area.setSelectionRange(PAD.length, PAD.length)
    this.known = PAD
  }

  pasted(e) {
    e.preventDefault()
    this.paste(e.clipboardData?.getData("text/plain") || "")
  }

  type(text) {
    if (!ascii(text) || text.length > TYPED_MOST) return this.paste(text)
    for (const char of text) this.press(char === "\n" ? KEYS.enter : char.charCodeAt(0))
  }

  press(keysym) {
    this.rfb.sendKey(keysym)
  }

  // Control may be down already, as the person's own Control+V has it. An
  // Alt that made the character would make the paste another press.
  paste(text) {
    if (text === "") return
    for (const code of ALTS) if (this.held.has(code)) this.key(this.held.get(code), code, false)
    this.rfb.clipboardPasteFrom(text)
    const held = [...this.held.values()].includes(KEYS.control)
    if (!held) this.rfb.sendKey(KEYS.control, "ControlLeft", true)
    this.press(KEYS.v)
    if (!held) this.rfb.sendKey(KEYS.control, "ControlLeft", false)
  }
}

export const BrowserScreen = (env) => ({
  mounted() {
    this.channel = null
    this.pressed = -Infinity
    this.keys = false
    this.handleEvent("browser_screen", ({screen, n, bytes}) => {
      if (this.channel?.name === screen) this.channel.take(n, bytes)
    })
    this.handleEvent("browser_taken", ({screen, n}) => {
      if (this.channel?.name === screen) this.channel.let(n)
    })
    this.onClick = (e) => this.click(e)
    this.el.addEventListener("click", this.onClick)
    const screen = this.screen()
    // A press on the screen gives it the keys. A phone's own keyboard comes
    // up only for the Keyboard button.
    this.onPress = () => {
      this.press()
      this.typing?.flush()
      this.area().inputMode = this.keys ? "text" : "none"
      this.area().focus({preventScroll: true})
    }
    screen.addEventListener("pointerdown", this.onPress, true)
    this.onKey = () => this.press()
    screen.addEventListener("keydown", this.onKey, true)
    this.size = null
    this.settling = null
    this.unwatchSize = env.watchSize(screen, () => this.measure())
    this.updated()
  },

  updated() {
    this.measure()
    this.follow()
  },

  destroyed() {
    this.unwatchSize()
    env.clearTimeout(this.settling)
    this.el.removeEventListener("click", this.onClick)
    this.end()
  },

  screen() {
    return this.el.querySelector("[data-browser-screen]")
  },

  area() {
    return this.el.querySelector("textarea")
  },

  // Says how large the screen stands here.
  measure() {
    env.clearTimeout(this.settling)
    if (!OPEN.includes(this.el.dataset.stream)) return (this.size = null)
    const {clientWidth: width, clientHeight: height} = this.screen()
    const size = `${width} ${height}`
    if (Math.min(width, height) < LEAST || size === this.size) return
    const say = () => {
      this.size = size
      this.pushEvent("browser_view", {width: Math.min(width, MOST), height: Math.min(height, MOST)})
    }
    if (this.size === null) say()
    else this.settling = env.setTimeout(say, SETTLE_MS)
  },

  // The page stands on the connection the view names, and on no other.
  follow() {
    const name = this.el.dataset.screen || null
    if (name === (this.channel?.name ?? null)) return
    this.end()
    if (name) this.begin(name)
  },

  async begin(name) {
    const channel = new Channel(name, (event, payload) => this.pushEvent(event, payload), env)
    this.channel = channel
    let novnc
    try {
      novnc = await env.load(this.el.dataset.client)
    } catch {
      if (this.channel === channel) this.failed(name)
      return
    }
    if (this.channel !== channel) return
    const rfb = new novnc.RFB(this.screen(), channel)
    this.rfb = rfb
    rfb.scaleViewport = true
    rfb.focusOnClick = false
    rfb.background = "transparent"
    rfb.addEventListener("clipboard", (e) => this.copied(e.detail.text))
    // noVNC ended it: what came was no screen.
    rfb.addEventListener("disconnect", () => {
      if (this.channel === channel) this.failed(name)
    })
    this.typing = new Typing(this.area(), rfb, novnc.Keyboard, env.mac())
    channel.deliver()
  },

  failed(name) {
    this.pushEvent("browser_failed", {screen: name})
  },

  end() {
    const {channel, rfb, typing} = this
    this.channel = this.rfb = this.typing = null
    typing?.end()
    rfb?.disconnect()
    channel?.close()
    this.said("")
  },

  // What was said of the press before goes with the next.
  press() {
    this.pressed = env.now()
    this.said("")
  },

  click(e) {
    const button = e.target.closest?.("[data-browser-act]")
    if (!button) return
    this.press()
    if (button.dataset.browserAct === "keyboard") this.keyboard()
    if (button.dataset.browserAct === "paste") this.pasteHere()
  },

  // Focused again, so a phone reads how the text area takes its keys now.
  keyboard() {
    this.keys = !this.keys
    const area = this.area()
    area.blur()
    area.inputMode = this.keys ? "text" : "none"
    area.focus({preventScroll: true})
  },

  // The keys go to Aqua's browser again after it, not to the button.
  async pasteHere() {
    const typing = this.typing
    this.area().focus({preventScroll: true})
    try {
      const text = await env.readText()
      if (typing && this.typing === typing) typing.paste(text)
    } catch {
      this.said("This browser did not let the page read what you copied.")
    }
  },

  // What Aqua's browser copied is the person's when they pressed just now:
  // no page there writes to their clipboard by itself.
  async copied(text) {
    if (env.now() - this.pressed > COPY_MS) return
    try {
      await env.writeText(text)
    } catch {
      this.said("This browser did not let the page copy that.")
    }
  },

  said(words) {
    const line = this.el.querySelector("[data-browser-said]")
    if (line) line.textContent = words
  }
})

export default BrowserScreen({
  load: (address) => import(address),
  now: () => performance.now(),
  setTimeout: (fn, ms) => window.setTimeout(fn, ms),
  clearTimeout: (timer) => window.clearTimeout(timer),
  watchSize: (el, changed) => {
    const observer = new ResizeObserver(changed)
    observer.observe(el)
    return () => observer.disconnect()
  },
  mac: () => /mac|iphone|ipad|ipod/i.test(navigator.platform),
  readText: () => navigator.clipboard.readText(),
  writeText: (text) => navigator.clipboard.writeText(text)
})
