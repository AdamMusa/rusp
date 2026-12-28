// rusp server's live reload in a real browser, across Turbo visits: a page
// of a new app (which loads Turbo) under `rusp server`, a click on a link
// (a Turbo visit, no page load), then an edit of the template on screen.
// The live-reload client must still be one (its script kept by the visit)
// and must still put the edited page in place.
//
//   node test/browser/live_reload.mjs --url http://127.0.0.1:12340 --from /blogs \
//        --link 'a[href="/blogs/new"]' --to /blogs/new --edit app/views/blogs/new.html.erb [--chrome PATH]
//
// --edit is the template's path (absolute, or relative to the current
// directory); the script appends a marker to it and puts the file back.
// No packages: Chromium over the DevTools protocol with Node's own
// WebSocket (Node 22 or later), found as test/browser/offline.mjs finds it;
// it downloads nothing. Exit status 2: skipped (no browser, no WebSocket).
// test/devloop_feature_test.rb runs it.
import { spawn } from "node:child_process"
import { existsSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir, homedir } from "node:os"
import { join } from "node:path"

const args = process.argv.slice(2)
const opt = (name, fallback) => { const i = args.indexOf(name); return i >= 0 ? args[i + 1] : fallback }
const BASE = opt("--url", "http://127.0.0.1:12340")
const FROM = opt("--from", "/")
const LINK = opt("--link", "a")
const TO = opt("--to", "/")
const EDIT = opt("--edit", "")

function findChrome() {
  const given = opt("--chrome", process.env.CHROME)
  if (given) return given
  for (const dir of [join(homedir(), "Library/Caches/ms-playwright"), join(homedir(), ".cache/ms-playwright")]) {
    if (!existsSync(dir)) continue
    for (const d of readdirSync(dir).filter((x) => x.startsWith("chromium_headless_shell-")).sort().reverse()) {
      for (const sub of ["chrome-headless-shell-mac-arm64", "chrome-headless-shell-mac-x64", "chrome-headless-shell-linux64"]) {
        const p = join(dir, d, sub, "chrome-headless-shell")
        if (existsSync(p)) return p
      }
    }
  }
  for (const p of ["/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", "/usr/bin/google-chrome", "/usr/bin/chromium"]) {
    if (existsSync(p)) return p
  }
  return null
}

const chrome = findChrome()
if (!chrome) { console.log("SKIP no Chromium found (--chrome PATH or CHROME=...)"); process.exit(2) }
if (typeof WebSocket === "undefined") { console.log("SKIP this Node has no WebSocket (Node 22 or later)"); process.exit(2) }
if (!EDIT || !existsSync(EDIT)) { console.log("FAIL --edit names no file: " + EDIT); process.exit(1) }
const original = readFileSync(EDIT, "utf8")

const profile = mkdtempSync(join(tmpdir(), "rusp-live-browser-"))
const proc = spawn(chrome, [
  "--headless=new", "--remote-debugging-port=0", `--user-data-dir=${profile}`, "--no-first-run",
  "--no-default-browser-check", "--disable-background-networking", "--disable-component-update", "about:blank",
], { stdio: ["ignore", "ignore", "pipe"] })
function done(code) {
  try { writeFileSync(EDIT, original) } catch (_) { /* put back by the test too */ }
  const finish = () => {
    try { rmSync(profile, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 }) } catch (_) { /* a temp dir left behind */ }
    process.exit(code)
  }
  if (proc.exitCode !== null) return finish()
  proc.once("exit", finish)
  try { proc.kill("SIGKILL") } catch (_) { finish() }
}
setTimeout(() => { console.error("FAIL timed out"); done(1) }, 120000).unref()

const wsUrl = await new Promise((resolve, reject) => {
  let buf = ""
  proc.stderr.on("data", (d) => {
    buf += d
    const m = buf.match(/DevTools listening on (ws:\/\/\S+)/)
    if (m) resolve(m[1])
  })
  proc.on("exit", () => reject(new Error("the browser exited: " + buf.slice(-500))))
})

// ---- a minimal DevTools protocol client --------------------------------------------------
const ws = new WebSocket(wsUrl)
await new Promise((r) => ws.addEventListener("open", r, { once: true }))
let nextId = 1
const waiting = new Map()
const handlers = []
ws.addEventListener("message", (e) => {
  const m = JSON.parse(e.data)
  if (m.id && waiting.has(m.id)) {
    const w = waiting.get(m.id)
    waiting.delete(m.id)
    m.error ? w.reject(new Error(m.error.message)) : w.resolve(m.result)
  } else if (m.method) handlers.forEach((h) => h(m))
})
const send = (method, params = {}, sessionId) => new Promise((resolve, reject) => {
  const id = nextId++
  waiting.set(id, { resolve, reject })
  ws.send(JSON.stringify(sessionId ? { id, method, params, sessionId } : { id, method, params }))
})
const sleep = (ms) => new Promise((r) => setTimeout(r, ms))
let loads = 0
handlers.push((m) => { if (m.method === "Page.loadEventFired") loads++ })

async function evaluate(page, expression) {
  const r = await send("Runtime.evaluate", { expression, awaitPromise: true, returnByValue: true }, page.sessionId)
  if (r.exceptionDetails) throw new Error(r.exceptionDetails.exception ? r.exceptionDetails.exception.description : r.exceptionDetails.text)
  return r.result.value
}
async function waitFor(page, expression, what, ms = 20000) {
  const until = Date.now() + ms
  let last
  while (Date.now() < until) {
    try { last = await evaluate(page, expression); if (last) return last } catch (e) { last = e.message }
    await sleep(150)
  }
  throw new Error(`waited ${ms} ms for ${what} (last: ${JSON.stringify(last)})`)
}
const check = (ok, what) => { if (!ok) throw new Error("expected " + what); console.log("ok   " + what) }
const step = (what) => console.log("--   " + what)

try {
  step("open " + BASE + FROM + " with " + chrome)
  const { targetId } = await send("Target.createTarget", { url: "about:blank" })
  const { sessionId } = await send("Target.attachToTarget", { targetId, flatten: true })
  const page = { sessionId }
  await send("Page.enable", {}, sessionId)
  await send("Runtime.enable", {}, sessionId)
  await send("Page.navigate", { url: BASE + FROM }, sessionId)
  await waitFor(page, "document.readyState === 'complete' && !!window.Turbo && !!window.RuspLive", "the page, Turbo and the live client")
  check(true, "the page loads Turbo and the live-reload client")
  await evaluate(page, "window.__sameDocument = true")
  const loadsBefore = loads

  step("click " + LINK)
  await evaluate(page, `document.querySelector(${JSON.stringify(LINK)}).click(), true`)
  await waitFor(page, `location.pathname === ${JSON.stringify(TO)} && document.readyState === 'complete'`, "the visit to " + TO)
  await sleep(500)
  check(await evaluate(page, "window.__sameDocument === true") && loads === loadsBefore, "the click was a Turbo visit (no page load)")
  check(await evaluate(page, "document.querySelectorAll('script[src=\"/rusp/dev/live.js\"]').length") === 1, "one live-reload script on the page")
  check(await evaluate(page, "window.RuspLive.loops") === 1, "one live-reload client running")

  const marker = "rusp-live-marker-" + Date.now()
  step("edit " + EDIT)
  writeFileSync(EDIT, original + `\n<p id="${marker}">${marker}</p>\n`)
  await waitFor(page, `!!document.getElementById(${JSON.stringify(marker)})`, "the edited page on screen", 60000)
  check(true, "live reload put the edited template in place after the Turbo visit")
  console.log("PASS")
  done(0)
} catch (e) {
  console.log("FAIL " + e.message)
  done(1)
}
