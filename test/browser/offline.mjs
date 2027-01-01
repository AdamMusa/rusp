// The offline round trip in a real browser (docs/offline.md#testing):
// a page of an app built with `rusp generate pwa` goes offline (the
// browser's network emulation, for the page and its service worker),
// creates a post, comes back online, and the post exists once on the
// server, the page shows it, and a second tab that stayed online refreshes.
//
//   node test/browser/offline.mjs --url http://127.0.0.1:12340 [--chrome PATH]
//
// No packages: it drives Chromium over the DevTools protocol with Node's
// own WebSocket (Node 22 or later). The browser is the first of --chrome,
// $CHROME, the headless shell a Playwright install keeps in
// ~/Library/Caches/ms-playwright or ~/.cache/ms-playwright, and Google
// Chrome; it downloads nothing. test/offline_feature_test.rb runs it.
import { spawn } from "node:child_process"
import { existsSync, mkdtempSync, readdirSync, rmSync } from "node:fs"
import { tmpdir, homedir } from "node:os"
import { join } from "node:path"

const args = process.argv.slice(2)
const opt = (name, fallback) => { const i = args.indexOf(name); return i >= 0 ? args[i + 1] : fallback }
const BASE = opt("--url", process.env.APP_URL || "http://127.0.0.1:12340")
const TITLE = opt("--title", "Written offline " + Date.now())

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

const profile = mkdtempSync(join(tmpdir(), "rusp-offline-browser-"))
const proc = spawn(chrome, [
  "--headless=new", "--remote-debugging-port=0", `--user-data-dir=${profile}`, "--no-first-run",
  "--no-default-browser-check", "--disable-background-networking", "--disable-component-update", "about:blank",
], { stdio: ["ignore", "ignore", "pipe"] })
function done(code) {
  const finish = () => {
    try { rmSync(profile, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 }) } catch (_) { /* a temp dir left behind */ }
    process.exit(code)
  }
  if (proc.exitCode !== null) return finish()
  proc.once("exit", finish)
  try { proc.kill("SIGKILL") } catch (_) { finish() }
}
setTimeout(() => { console.error("FAIL timed out"); done(1) }, 90000).unref()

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

let offline = false
const workers = new Set()
const conditions = () => ({ offline, latency: 0, downloadThroughput: -1, uploadThroughput: -1 })
handlers.push(async (m) => {
  if (m.method !== "Target.attachedToTarget") return
  const { sessionId, targetInfo } = m.params
  if (targetInfo.type === "service_worker") {
    workers.add(sessionId)
    await send("Runtime.enable", {}, sessionId).catch(() => {})
    await send("Network.enable", {}, sessionId).catch(() => {})
    await send("Network.emulateNetworkConditions", conditions(), sessionId).catch(() => {})
  }
  await send("Runtime.runIfWaitingForDebugger", {}, sessionId).catch(() => {})
})
if (process.env.VERBOSE) {
  handlers.push((m) => {
    if (m.method === "Runtime.consoleAPICalled") console.log("     console." + m.params.type + ": " + m.params.args.map((a) => a.value ?? a.description).join(" "))
    if (m.method === "Runtime.exceptionThrown") console.log("     exception: " + (m.params.exceptionDetails.exception || {}).description)
  })
}
await send("Target.setAutoAttach", { autoAttach: true, waitForDebuggerOnStart: false, flatten: true })

async function openPage(url) {
  const { targetId } = await send("Target.createTarget", { url: "about:blank" })
  const { sessionId } = await send("Target.attachToTarget", { targetId, flatten: true })
  await send("Page.enable", {}, sessionId)
  await send("Runtime.enable", {}, sessionId)
  await send("Network.enable", {}, sessionId)
  const page = { sessionId, targetId }
  step("navigate " + url)
  await navigate(page, url)
  return page
}
function loaded(page) {
  return new Promise((resolve) => {
    const h = (m) => {
      if (m.sessionId === page.sessionId && m.method === "Page.loadEventFired") {
        handlers.splice(handlers.indexOf(h), 1)
        resolve()
      }
    }
    handlers.push(h)
  })
}
// The page moved on after a form submission or a sync: a page load, or a
// Turbo visit (Turbo loads the next page with fetch and changes the URL with
// the history API, which fires no load event).
function visited(page) {
  return new Promise((resolve) => {
    const h = (m) => {
      if (m.sessionId === page.sessionId && (m.method === "Page.loadEventFired" || m.method === "Page.navigatedWithinDocument")) {
        handlers.splice(handlers.indexOf(h), 1)
        resolve()
      }
    }
    handlers.push(h)
  })
}
async function navigate(page, url) {
  const l = loaded(page)
  await send("Page.navigate", { url }, page.sessionId)
  await l
}
async function evaluate(page, expression) {
  const r = await send("Runtime.evaluate", { expression, awaitPromise: true, returnByValue: true }, page.sessionId)
  if (r.exceptionDetails) throw new Error(r.exceptionDetails.exception ? r.exceptionDetails.exception.description : r.exceptionDetails.text)
  return r.result.value
}
async function waitFor(page, expression, what, ms = 15000) {
  const until = Date.now() + ms
  let last
  while (Date.now() < until) {
    try { last = await evaluate(page, expression); if (last) return last } catch (e) { last = e.message }
    await sleep(150)
  }
  throw new Error(`waited ${ms} ms for ${what} (last: ${JSON.stringify(last)})`)
}
async function setOffline(page, value) {
  offline = value
  await send("Network.emulateNetworkConditions", conditions(), page.sessionId)
  for (const s of workers) await send("Network.emulateNetworkConditions", conditions(), s).catch(() => {})
}
async function serverCount(title) {
  const html = await (await fetch(BASE + "/posts")).text()
  return html.split(title).length - 1
}
const check = (ok, what) => { if (!ok) throw new Error("expected " + what); console.log("ok   " + what) }
const step = (what) => console.log("--   " + what)

try {
  // 1. online: the service worker installs and takes the page; the pages
  //    the test needs offline are visited once.
  step("open " + BASE + "/posts with " + chrome)
  const tab = await openPage(BASE + "/posts")
  await waitFor(tab, "navigator.serviceWorker.ready.then(() => !!navigator.serviceWorker.controller)", "the service worker to control the page")
  check(workers.size > 0, "the service worker runs")
  await navigate(tab, BASE + "/posts/new")
  await navigate(tab, BASE + "/posts")
  const other = await openPage(BASE + "/posts")
  await waitFor(other, "!!document.querySelector('turbo-cable-stream-source')", "the second tab's change stream")
  await sleep(500) // (its WebSocket subscription)

  // 2. offline: the form page comes from the cache, the write goes to the outbox
  await setOffline(tab, true)
  await navigate(tab, BASE + "/posts/new")
  check(await evaluate(tab, "!!document.querySelector('form')"), "the form page loads offline (from the cache)")
  const before = visited(tab)
  await evaluate(tab, `(() => {
    document.querySelector('[name="post[title]"]').value = ${JSON.stringify(TITLE)}
    document.querySelector('[name="post[body]"]').value = "kept in the outbox"
    document.querySelector('form').requestSubmit()
    return true
  })()`)
  await before
  check((await evaluate(tab, "location.pathname")) === "/posts", "the queued write lands on data-offline-redirect (/posts)")
  await waitFor(tab, "RuspOffline.outbox.all().then((l) => l.length === 1)", "one write in the outbox")
  await waitFor(tab, `[...document.querySelectorAll('[data-outbox-id]')].some((n) => n.textContent.includes(${JSON.stringify(TITLE)}))`, "the optimistic row")
  check(await evaluate(tab, "document.documentElement.hasAttribute('data-offline')"), "the page is marked offline")
  const status = await waitFor(tab, "(document.querySelector('#outbox:not([hidden]) [data-outbox-target=status]') || {}).textContent", "the offline indicator")
  check(/Offline/.test(status) && /1 change/.test(status), `the indicator says so ("${status}")`)
  check((await serverCount(TITLE)) === 0, "the server has not seen the post yet")

  // 3. online again: the `online` event replays the outbox, the page reloads
  const after = visited(tab)
  await setOffline(tab, false)
  await after
  await waitFor(tab, "RuspOffline.outbox.all().then((l) => l.length === 0)", "the outbox to empty")
  await waitFor(tab, `!document.querySelector('[data-outbox-id]') && document.body.textContent.includes(${JSON.stringify(TITLE)})`, "the synced post on the page")
  check((await serverCount(TITLE)) === 1, "the post exists once on the server")
  await waitFor(other, `document.body.textContent.includes(${JSON.stringify(TITLE)})`, "the other tab to refresh (rusp:offline stream)", 10000)
  console.log("ok   the second tab shows the post")

  // 4. the same write sent again (its Idempotency-Key) is not run twice
  const replayed = await evaluate(tab, `(async () => {
    const key = RuspOffline.uuid()
    const token = document.querySelector('meta[name="csrf-token"]').content
    const body = new URLSearchParams({ authenticity_token: token, "post[title]": "Twice " + key, "post[body]": "x" }).toString()
    const send = () => fetch("/posts", { method: "POST", redirect: "manual", headers: { "Content-Type": "application/x-www-form-urlencoded", "Idempotency-Key": key, "X-Rusp-Replay": "1" }, body })
    const a = await send(), b = await send()
    return { a: a.type, b: b.type, title: "Twice " + key }
  })()`)
  check((await serverCount(replayed.title)) === 1, "a write sent twice under one key is created once")

  // 5. a conflict: the post changes on the server while an offline edit of
  //    the old version waits; the replay gets a 409, the default handler
  //    keeps the server's version and tells the user
  const id = await evaluate(tab, `(async () => {
    const html = await (await fetch("/posts")).text()
    return html.match(/href="\\/posts\\/(\\d+)"/)[1]
  })()`)
  await navigate(tab, BASE + "/posts/" + id + "/edit")
  const theirs = "Changed elsewhere " + Date.now()
  await evaluate(tab, `(async () => {
    const token = document.querySelector('meta[name="csrf-token"]').content
    const body = new URLSearchParams({ authenticity_token: token, "post[title]": ${JSON.stringify(theirs)},
                                       "post[lock_version]": document.querySelector('[name="post[lock_version]"]').value })
    const r = await fetch("/posts/${id}", { method: "PATCH", redirect: "manual", body, headers: { "X-Rusp-Outbox": "off" } })
    return r.type
  })()`)
  await setOffline(tab, true)
  const queued = visited(tab)
  await evaluate(tab, `(() => {
    document.querySelector('[name="post[title]"]').value = "Mine, made offline"
    document.querySelector('form').requestSubmit()
    return true
  })()`)
  await queued
  await waitFor(tab, "RuspOffline.outbox.all().then((l) => l.length === 1)", "the offline edit in the outbox")
  await setOffline(tab, false)
  const note = await waitFor(tab, "(document.querySelector('#outbox [data-outbox-target=status]') || {}).textContent.match(/changed by someone else[^·]*/)", "the conflict message")
  console.log("ok   the user is told: " + note[0].trim())
  await waitFor(tab, "RuspOffline.outbox.all().then((l) => l.length === 0)", "the conflict to be settled")
  check((await serverCount(theirs)) === 1 && (await serverCount("Mine, made offline")) === 0, "the server's version is kept")
  console.log("PASS")
  done(0)
} catch (e) {
  console.error("FAIL " + e.message)
  done(1)
}
