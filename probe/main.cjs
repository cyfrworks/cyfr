// S10's probe: does a passkey asked for by cyfr.run's page in a
// WebContentsView of a BaseWindow reach the system as from a BrowserWindow,
// with no press in that page (the press was in another view), and a second
// time after the first? Each call is made in the page's own world without a
// user gesture, as a page that asks at once as it opens does.
const {app, BaseWindow, BrowserWindow, WebContentsView, session} = require("electron")
const {execFile} = require("child_process")
const http = require("http")
let OWN = ""

const PAGE = "https://cyfr.run/account/add"
const SECURE = {sandbox: true, contextIsolation: true, nodeIntegration: false}
const log = (o) => console.log("PROBE " + JSON.stringify(o))
const wait = (ms) => new Promise((r) => setTimeout(r, ms))

const ASK = `(async () => {
  const t = performance.now(), focused = document.hasFocus()
  try {
    await navigator.credentials.get({publicKey: {challenge: crypto.getRandomValues(new Uint8Array(32)), rpId: "cyfr.run",
      userVerification: "preferred", timeout: 12000}})
    return {focused, ok: true, ms: Math.round(performance.now() - t)}
  } catch (e) {
    return {focused, name: e.name, message: e.message, ms: Math.round(performance.now() - t)}
  }
})()`

function shot(name) {
  if (process.platform === "darwin") execFile("screencapture", ["-x", `${name}.png`], () => {})
  if (process.platform === "win32") {
    const ps = `Add-Type -AssemblyName System.Windows.Forms,System.Drawing; $b=[System.Windows.Forms.Screen]::PrimaryScreen.Bounds; ` +
      `$i=New-Object System.Drawing.Bitmap $b.Width,$b.Height; $g=[System.Drawing.Graphics]::FromImage($i); ` +
      `$g.CopyFromScreen($b.Location,[System.Drawing.Point]::Empty,$b.Size); $i.Save('${name}.png')`
    execFile("powershell", ["-NoProfile", "-Command", ps], () => {})
  }
}

// Two calls, one after the other, each with a screenshot while it waits.
async function twice(contents, name) {
  for (const n of [1, 2]) {
    const asked = contents.executeJavaScript(ASK, false)
    setTimeout(() => shot(`${name}-${n}`), 3000)
    // On Windows the person closes the system's dialog: Escape to it.
    if (process.platform === "win32") setTimeout(() => execFile("powershell", ["-NoProfile", "-Command",
      "Add-Type -AssemblyName System.Windows.Forms; [System.Windows.Forms.SendKeys]::SendWait('{ESC}')"], () => {}), 6000)
    log({case: name, call: n, ...(await asked)})
    await wait(4000)
  }
}

async function browserWindow(ses) {
  const w = new BrowserWindow({width: 900, height: 700, webPreferences: {...SECURE, session: ses}})
  await w.loadURL(PAGE)
  w.focus()
  await wait(1500)
  await twice(w.webContents, "browserwindow")
  w.destroy()
}

// The app's shape: one BaseWindow; the app's page in a view, pressed; then
// cyfr.run's page in a view of its own put in its place, focused or not.
async function views(ses, name, focus) {
  const f = new BaseWindow({width: 900, height: 700, title: "CYFR"})
  const own = new WebContentsView({webPreferences: SECURE})
  f.contentView.addChildView(own)
  own.setBounds({x: 0, y: 0, width: 900, height: 700})
  await own.webContents.loadURL(OWN)
  f.show()
  f.focus()
  own.webContents.focus()
  await wait(800)
  for (const type of ["mouseDown", "mouseUp"]) own.webContents.sendInputEvent({type, x: 100, y: 100, button: "left", clickCount: 1})
  await wait(300)
  log({case: name, step: "pressed the app's view", activation: await own.webContents.executeJavaScript("navigator.userActivation.hasBeenActive")})
  const page = new WebContentsView({webPreferences: {...SECURE, session: ses}})
  f.contentView.removeChildView(own)
  own.webContents.close()
  f.contentView.addChildView(page)
  page.setBounds({x: 0, y: 0, width: 900, height: 700})
  await page.webContents.loadURL(PAGE)
  if (focus) page.webContents.focus()
  await wait(1500)
  await twice(page.webContents, name)
  f.destroy()
}

// A window destroyed between the cases is no reason to quit.
app.on("window-all-closed", () => {})
app.whenReady().then(async () => {
  setTimeout(() => { log({error: "the probe ran out of time"}); app.exit(1) }, 240000)
  const server = http.createServer((_, res) => { res.setHeader("content-type", "text/html"); res.end("<button style='width:300px;height:200px'>Use your passkey</button>") })
  await new Promise((r) => server.listen(0, "127.0.0.1", r))
  OWN = `http://127.0.0.1:${server.address().port}/`
  if (process.platform === "darwin") app.configureWebAuthn({platformPasskeys: true})
  const ses = session.fromPartition("probe")
  ses.setUserAgent(ses.getUserAgent() + " CYFR-App/1")
  log({electron: process.versions.electron, platform: process.platform})
  try {
    await browserWindow(ses)
    await views(ses, "view-focused", true)
    await views(ses, "view-unfocused", false)
  } catch (e) {
    log({error: String(e)})
  }
  await wait(1000)
  app.exit(0)
})
