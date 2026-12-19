// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The setup proof in the installed app (../app.sh): the app signed in by an
// account made in it, then its own setup of CYFR on this computer, from no
// Docker to Prism, driven from inside its main process
// (tests/desktop-proof/lib.js). Everything is real: Docker,
// sg, Compose, the CYFR set up and the app, which sets CYFR up in the
// folder the run seeded (inputs.folder), named to it by CYFR_FOLDER in its
// environment (app.sh launch), as CYFR's one folder.
import electron from "electron"
import {createHash} from "node:crypto"
import {existsSync, readFileSync, rmSync, writeFileSync} from "node:fs"
import path from "node:path"

import * as lib from "../../desktop-proof/lib.js"
import {signInPage, signedIn, unlock} from "../../desktop-proof/account.js"

const {FIXTURE, inputs, row, judged, waitFor, js, submit, contentAt, atBootstrap, atDevice, atHome} = lib
const FOLDER = inputs.folder
const NAME = "desk-setup"
// Where the first launch's six words wait for the next ones: the app's own
// user's file in the proof's container, out of what the run keeps.
const WORDS = path.join(electron.app.getPath("home"), "proof-words")
const unlocked = () => unlock(readFileSync(WORDS, "utf8"))
// The device's pages the app went to since `from`: the ones that ask for
// something. A CYFR opened by the app's key shows none.
const askedSince = (from) => lib.history.slice(from).filter((url) => atDevice(url) && !/^\/(rail|update)\//.test(new URL(url).pathname))

// The second launch records the network service's events from its start (a
// session's record is the service's whole), for app.sh to read what was
// sent: no request line or header, a referrer among them, carries the setup
// token. The record keeps each request's address as the engine holds it,
// fragment and all, so it stays in the fixture and is not uploaded.
const netLog = () => electron.session.defaultSession.netLog
if (lib.PHASE === "second") electron.app.whenReady().then(() => netLog().startLogging(path.join(FIXTURE, "netlog.json")))

// A word with app.sh, which acts on the host: the proof asks, app.sh does
// it and answers.
async function ask(what, ms = 120_000) {
  writeFileSync(path.join(FIXTURE, `asked-${what}`), "")
  await waitFor(() => existsSync(path.join(FIXTURE, `done-${what}`)), `app.sh to ${what}`, ms)
  return readFileSync(path.join(FIXTURE, `done-${what}`), "utf8").trim()
}

// What the chooser shows, read within 5 s: a read the page does not
// answer is logged and counts as none, so no wait outlives its bound on a
// page that stopped answering.
const shown = (w) => new Promise((resolve, reject) => {
  const wc = w.webContents
  const bound = setTimeout(() => {
    lib.log(`no answer in 5 s from the chooser (crashed ${wc.isCrashed()}, loading ${wc.isLoading()}, at ${wc.getURL().split("#")[0]})`)
    reject(new Error("the chooser did not answer within 5 s"))
  }, 5000)
  read(w).then(resolve, reject).finally(() => clearTimeout(bound))
})
// A launch's steps and the main process's own pace, in its log: each step
// as it begins, and any second main's loop was held past 1.5 s.
const step = (what) => lib.log(`step: ${what}`)
let beat = Date.now()
setInterval(() => {
  const now = Date.now()
  if (now - beat > 1500) lib.log(`main's loop was held ${now - beat} ms`)
  beat = now
}, 1000).unref()
// The lost renderer's process until it is gone, within 60 s: each
// state it passes through (/proc/PID/stat), so a slow end shows what held it.
function watchEnd(pid) {
  let last = ""
  const until = Date.now() + 60_000
  const look = () => {
    let now
    try {
      now = readFileSync(`/proc/${pid}/stat`, "utf8").split(") ")[1].split(" ")[0]
    } catch {
      now = "gone"
    }
    if (now !== last) lib.log(`renderer ${pid}: ${now}`)
    last = now
    if (now !== "gone" && Date.now() < until) setTimeout(look, 250).unref()
  }
  look()
}
const read = (w) => js(w.webContents, `(() => {
  const $ = (i) => document.querySelector("#" + i)
  return {docker: $("docker").textContent, commands: $("commands").hidden ? "" : $("commands").textContent,
    start: !$("start").hidden, folder: $("folder").textContent, change: !!$("change"), progress: $("progress").hidden ? [] : $("progress").textContent.split("\\n"),
    notice: $("notice").textContent, go: !$("go").hidden}
})()`)
const said = (w) => js(w.webContents, `document.querySelector("#notice").textContent`)
// The docker calls made on this computer, as the wrapper logs them, and
// those of them from the `from`th on that start anything.
const calls = () => readFileSync("/tmp/docker-times", "utf8").split("\n").filter((l) => /^\S/.test(l))
const starts = (from) => calls().slice(from).filter((l) => !/^\S+ exit /.test(l) && /(^| )(up|start|run)( |$)/.test(l.replace(/^\S+ /, "")))
// A press on the rail: its own top frame going to `to`, which main answers.
async function railTo(to) {
  const r = await waitFor(() => lib.rail(), "the rail")
  await js(r.webContents, `location.assign(${JSON.stringify(to)}); 1`)
}
const rows = () => js(lib.rail().webContents, `[...document.querySelectorAll("#cyfrs a")].map((a) => ({cyfr: a.title,
  open: a.getAttribute("aria-current") === "page"}))`)
const answered = (w) => waitFor(async () => {
  const s = await shown(w)
  return s.docker && !s.docker.startsWith("Checking") ? s : null
}, "Docker's answer")
const press = (w, id) => js(w.webContents, `document.querySelector("#${id}").click(); 1`)
const envHash = () => createHash("sha256").update(readFileSync(path.join(FOLDER, ".env"))).digest("hex")

// The engine's refusal of a tailnet change for a machine that has not
// joined (Prima.Refusal's tailnet_not_joined), word for word.
const NOT_JOINED = "This machine has not joined your tailnet. Nothing was changed. Run `cyfr access browser tailnet` and approve the machine with the link it prints."

// The setup screen names CYFR's folder, the one CYFR_FOLDER names, and
// offers no other.
async function inFolder(w) {
  const s = await waitFor(async () => {
    const t = await shown(w)
    return t.folder === FOLDER ? t : null
  }, "CYFR's folder")
  if (s.change) throw new Error("the setup screen offers another folder")
}

// Prism live, and the person it names.
async function prism(ms) {
  const w = await waitFor(() => {
    const c = lib.content()
    return c && !c.webContents.isLoading() && atHome(c.webContents.getURL()) ? c : null
  }, "Prism", ms)
  await waitFor(() => js(w.webContents, `!!document.querySelector("[data-phx-main].phx-connected") || null`), "Prism's live connection")
  return person(w)
}

// The person Prism is signed in as: the @name its Account page holds, read
// there as a person reads it (Settings at the strip's foot, then Account),
// and the canvas shown again after.
async function person(w) {
  const wc = w.webContents
  const press = (selector, what) => waitFor(() => js(wc, `(() => {
    const el = document.querySelector(${JSON.stringify(selector)})
    if (!el) return null
    el.click()
    return true
  })()`), what)
  await press("#open-settings", "Settings at the strip's foot")
  await press("#settings-icon-account", "Account among Settings' pages")
  const name = await waitFor(() => js(wc, `(() => {
    const said = document.querySelector('[data-test="identity-name"]')
    if (said) return said.textContent.trim()
    return document.querySelector('[data-test="identity-name-form"]') ? "nobody named" : null
  })()`), "the @name the Account page holds")
  await press("#settings-close", "Settings' close")
  await waitFor(() => js(wc, `!document.querySelector("#settings-overlay") || null`), "the canvas shown again")
  return name === `@${NAME}` ? name : "someone else"
}

// Set one up on this computer, on the Connect page, as a person goes there:
// the chooser at CYFR's folder. With a CYFR in the list the app opens the
// one selected last as it starts, and + under the list is the way to the
// Connect page.
async function setUpHere() {
  await waitFor(async () => lib.rail() && await js(lib.rail().webContents, `!document.querySelector("#signout").hidden`) || null, "the rail, signed in")
  if ((await rows()).length) await railTo("/rail/connect")
  const connect = await waitFor(async () => {
    const c = lib.content()
    return c && !c.webContents.isLoading() && atBootstrap(c.webContents.getURL()) && await js(c.webContents, `!document.querySelector("#choose").hidden`) ? c : null
  }, "Connect to CYFR Server")
  await js(connect.webContents, `document.querySelector("#here").click(); 1`)
  const w = await waitFor(async () => {
    const c = lib.content()
    return c && !c.webContents.isLoading() && atBootstrap(c.webContents.getURL()) && await js(c.webContents, `!document.querySelector("#setup").hidden`) ? c : null
  }, "Set up CYFR on this computer")
  await answered(w)
  await inFolder(w)
  return w
}

lib.run("setup", {
  async first() {
    // signed_in: an account made in the app signs it in, with nothing of the
    // account service's shown: its recovery code, then the app with no CYFR.
    const s = (await signInPage()).webContents
    await js(s, `document.querySelector('a[href="/?way=new"]').click(); 1`)
    // The name alone, with the terms the account service names ticked; then
    // the passphrase.
    await waitFor(() => js(s, `!!document.querySelector('form[action="/setup"] input[name="accept"]') && location.search === "?way=new"`), "What should we call you?")
    await submit(s, "/setup", {name: NAME, accept: "yes"})
    await waitFor(() => js(s, `!!document.querySelector('form[action="/passphrase"]')`), "the page after the name")
    await submit(s, "/passphrase")
    const words = await waitFor(() => js(s, `document.querySelector("p.code")?.textContent.trim() || null`), "the passphrase")
    writeFileSync(WORDS, words, {mode: 0o600})
    await submit(s, "/setup", {secret: words, again: words})
    await waitFor(() => js(s, `[...document.querySelectorAll("h1")].some((h) => h.textContent === "Your recovery code") || null`), "the recovery code")
    await submit(s, "/saved")
    const w = await signedIn()
    row("signed_in", await lib.accountShown() === `@${NAME}` && (await rows()).length === 0,
      "an account made in the app signs it in, and it lists no CYFR", {account: await lib.accountShown()})
    await waitFor(async () => (await shown(w)).folder || null, "the folder shown")
    await press(w, "here")
    const id = w.webContents.id
    // Check again's own answer is missing_to_ready's; what it says, the
    // socket given to an app process without the group, is stale's.
    let after = null
    await judged("missing_to_ready", "with no Docker the setup screen says so and shows the commands to run, then Check again in the same window answers again",
      async () => {
        const missing = await answered(w)
        await ask("give-docker")
        await press(w, "recheck")
        after = await waitFor(async () => {
          const s = await shown(w)
          return s.docker && !s.docker.startsWith("Checking") && s.docker !== missing.docker ? s : null
        }, "Check again's answer")
        const same = lib.content()?.webContents.id === id
        return [missing.docker === "Docker does not answer this account: the Docker daemon is not reachable." && missing.commands.includes("sudo systemctl enable --now docker") &&
          !missing.start && same, {missing, after, same}]
      })
    const groups = process.getgroups()
    row("stale", after?.docker === "Docker answers on this computer." && after.start && !groups.includes(inputs.docker_gid),
      "Docker answers and Set up and start is offered, though the app's own process lacks the docker group its account has: through sg",
      {after, groups, docker_gid: inputs.docker_gid})
    await inFolder(w)
    await press(w, "start")
    await judged("downloading", "Set up and start shows each of its steps as it begins, in order, up to the download", async () => {
      const s = await waitFor(async () => {
        const t = await shown(w)
        return t.progress.at(-1) === "Downloading CYFR…" ? t : null
      }, "the download")
      const steps = [`Setting up CYFR in ${FOLDER}`, "Getting CYFR's files", "Writing its settings", "Downloading CYFR…"]
      return [s.progress.join("|") === steps.join("|"), {progress: s.progress}]
    })
    // The person quits while CYFR downloads: app.sh then holds the `quit` row.
    return "quit"
  },
  async again() {
    await unlocked()
    const w = await setUpHere()
    const before = envHash()
    step("Set up and start pressed")
    await press(w, "start")
    const first = await waitFor(async () => {
      const s = await shown(w)
      return s.progress.length > 0 ? s : null
    }, "the setup's progress")
    step(`the progress shown: ${JSON.stringify(first.progress.slice(1))}`)
    // The renderer lost mid-run: on a desktop nothing locks with no CYFR
    // open, so this is the one way a chooser is shown anew during a run.
    // It is killed, which dumps no core: a crash's core, where the host
    // pipes it to systemd-coredump told no limit (GitHub's arm64 runners),
    // keeps the renderer until its dump is taken, minutes on end.
    step("the renderer killed")
    const pid = w.webContents.getOSProcessId()
    watchEnd(pid)
    process.kill(pid, "SIGKILL")
    await judged("reshown", "the chooser shown again mid-run shows the setup's progress while its start is held, and once it is released and done offers Open CYFR, opening nothing by itself",
      async () => {
        const c = await contentAt(atBootstrap, "the chooser shown again")
        // The start is held (app.sh's docker): the page in the lost one's
        // place shows the run so far while the work is still pending.
        // Both are waited for together: the page can show the start before
        // the held docker has recorded it.
        const pending = await waitFor(async () => {
          const s = await shown(c).catch(() => null)
          const held = readFileSync("/tmp/docker-calls", "utf8").split("\n").some((l) => / up( |$)/.test(l)) && !existsSync("/tmp/up-go")
          return held && s?.progress.join("|") === `Setting up CYFR in ${FOLDER}|Starting CYFR…` ? s : null
        }, "the progress on the page shown again, with the start held")
        step("the start released")
        writeFileSync("/tmp/up-go", "")
        const done = await waitFor(async () => {
          const s = await shown(c)
          return s.notice.startsWith("CYFR is set up in") ? s : null
        }, "the setup done", 300_000)
        await lib.sleep(2000) // sleep-ok: nothing should open by itself in this time
        const still = atBootstrap(lib.content()?.webContents.getURL() ?? "")
        return [!pending.go && done.go && still && done.notice === `CYFR is set up in ${FOLDER} and started.`, {pending, done, still}]
      })
    const c = lib.content()
    const s = await shown(c)
    row("partial", s.progress.join("|") === `Setting up CYFR in ${FOLDER}|Starting CYFR` && envHash() === before,
      "a folder whose setup stopped in its download goes on from what is there: its one step is the start, and .env is as it was",
      {progress: s.progress, envUnchanged: envHash() === before})
    await judged("ways_in", "Ways in reads the folder's CYFR through setup's work, its private address, no browser address, the kind none and the engine's kinds, and a tailnet change shown before this machine joined is the engine's refusal, with nothing started or written", async () => {
      const from = calls().length
      await press(c, "wayin")
      const now = await waitFor(() => js(c.webContents, `(() => {
        const $ = (i) => document.querySelector("#" + i)
        return $("private").textContent ? {private: $("private").textContent, browser: $("browser").textContent, kind: $("kind").textContent,
          kinds: [...document.querySelectorAll("#kinds input")].map((r) => r.value)} : null
      })()`), "Ways in's reading")
      await js(c.webContents, `document.querySelector('#kinds input[value="tailnet"]').click(); document.querySelector("#show").click(); 1`)
      const refused = await waitFor(async () => {
        const n = await said(c)
        return n && !n.endsWith("\u2026") ? n : null
      }, "the engine's answer to the tailnet change")
      await press(c, "leave")
      const ok = /^http:\/\/h-[a-z2-7]{16}\.localhost:\d+$/.test(now.private) && now.browser === "None" && now.kind === "none" &&
        now.kinds.join() === "none,tailnet,domain,proxy" && refused === NOT_JOINED && envHash() === before && starts(from).length === 0
      return [ok, {now, refused, starts: starts(from), envUnchanged: envHash() === before}]
    })
    // The folder's CYFR, answering now, trusts the run's authority before it
    // reads its first person's account at dir.test.
    const trusted = await ask("trust-again", 200_000)
    await judged("first_person", "Open CYFR opens it in Prism, live, with the account signed in to the app as its first person and nothing more asked", async () => {
      const from = lib.history.length
      await press(c, "go")
      const who = await prism()
      return [trusted === "ok" && who === `@${NAME}` && askedSince(from).length === 0, {trusted, who, asked: askedSince(from)}]
    })
  },
  // A second folder: Set up and start, pressed once, ends in Prism there,
  // with the account signed in to the app as that CYFR's first person.
  async second() {
    await unlocked()
    const w = await setUpHere()
    // The start's end is held (app.sh's docker) until the CYFR it started
    // trusts the run's authority, so the app opens it only then.
    writeFileSync("/tmp/up-hold", "")
    const from = lib.history.length
    await press(w, "start")
    const token = await waitFor(() => existsSync(path.join(FOLDER, ".env")) &&
      /^CYFR_SETUP_TOKEN=([0-9a-f]{64})$/m.exec(readFileSync(path.join(FOLDER, ".env"), "utf8"))?.[1], "the folder's setup token")
    writeFileSync(path.join(FIXTURE, "setup-token"), token)
    // The row is app.sh's, decided once the app has quit: this launch's
    // part of it (what the person sees) is written for it here.
    const part = await (async () => {
      const trusted = await ask("trust-second", 300_000)
      rmSync("/tmp/up-hold")
      const who = await prism(120_000)
      const listed = await rows()
      return {ok: trusted === "ok" && who === `@${NAME}` && askedSince(from).length === 0 && listed.some((l) => l.cyfr === lib.HOME && l.open),
        detail: {trusted, who, asked: askedSince(from), listed}}
    })().catch(async (e) => ({ok: false, threw: String(e?.message ?? e), where: await lib.where().catch((x) => String(x))}))
    writeFileSync(path.join(FIXTURE, "second.json"), JSON.stringify(part))
    await netLog().stopLogging()
    return "quit"
  },
  // The second launch's folder, the one a person has on this computer, its
  // CYFR stopped by cyfr down there (app.sh): the CYFR selected last does
  // not open as the app starts, and the app says why; after cyfr up there it
  // opens by itself.
  async stopped() {
    await unlocked()
    const from = calls().length
    const at = lib.history.length
    const w = await contentAt(atBootstrap, "the chooser")
    await judged("stopped_reopen", "the folder's CYFR selected last, stopped by cyfr down in its folder, does not open as the app starts: the app says why, naming the folder, and that it keeps trying, the rail lists it, and nothing of its stack starts",
      async () => {
        const notice = await waitFor(async () => (await said(w)).includes(FOLDER) && said(w), "the reason, naming the folder")
        const listed = await waitFor(async () => lib.rail() && (await rows()).length ? rows() : null, "the rail's rows")
        const started = starts(from)
        return [notice.endsWith("The app keeps trying.") && listed.some((r) => r.cyfr === lib.HOME) && started.length === 0, {notice, listed, started}]
      })
    await judged("opened_again", "after cyfr up in its folder it opens by itself, with nothing pressed or asked", async () => {
      // cyfr up (300 s), then the trust load (120 s, and one last try of
      // at most 60 s begun inside them), and a margin.
      const up = await ask("up", 510_000)
      const who = await prism()
      return [up === "0" && who === `@${NAME}` && askedSince(at).length === 0, {up, who, asked: askedSince(at)}]
    })
    return "quit"
  },
  // Stopped again by cyfr down: its row pressed on the rail says why and
  // starts nothing.
  async pressed() {
    await unlocked()
    const w = await contentAt(atBootstrap, "the chooser")
    await waitFor(async () => (await said(w)).includes(FOLDER) || null, "the app's own try answered")
    await judged("stopped_press", "pressing the folder's row on the rail while its CYFR is stopped by cyfr down says why, naming the folder, and nothing of its stack starts",
      async () => {
        const from = calls().length
        await railTo("/rail/select?cyfr=" + encodeURIComponent(lib.HOME))
        const notice = await waitFor(async () => {
          const c = lib.content()
          return c && c !== w && atBootstrap(c.webContents.getURL()) && (await said(c)).includes(FOLDER) ? said(c) : null
        }, "the reason, naming the folder")
        const started = starts(from)
        return [started.length === 0, {notice, started}]
      })
    return "quit"
  },
})
