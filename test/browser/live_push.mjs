// rusp server's live reload in a real browser, measured as DevTools counts
// it: a scaffold's form page of a new app under `rusp server`, left idle,
// then one edit of each kind, timed from the save to the page showing it.
//
//   node test/browser/live_push.mjs --url http://127.0.0.1:12340 --app /path/to/app [--idle 60] [--assert] [--chrome PATH]
//
// The app needs a Blog scaffold (/blogs/new, app/views/blogs/new.html.erb,
// app/controllers/blogs_controller.rb with `@blog = Blog.new`), a stylesheet
// app/assets/stylesheets/application.css and a Stimulus controller
// app/javascript/controllers/hello_controller.js. Every file edited is put
// back. Prints what it measured (requests and bytes to /rusp/dev/* while
// idle, WebSocket frames, milliseconds from save to page) and one line per
// check; with --assert a failed check fails the run:
//
// * idle: no HTTP request to /rusp/dev/* (only the WebSocket, quiet);
// * a stylesheet edit swaps the stylesheet: no page load;
// * a template edit morphs the page: no page load, the text typed in a
//   field, the focus and an open <details> kept;
// * a Stimulus controller edit reloads that controller: no page load;
// * a method edit and a whole reload (a new method) morph the page too;
// * code that does not boot shows the error page, and its fix puts the
//   page back without a manual reload.
//
// No packages: Chromium over the DevTools protocol with Node's own WebSocket
// (Node 22 or later), found as test/browser/live_reload.mjs finds it. Exit
// status 2: skipped (no browser, no WebSocket). test/devloop_feature_test.rb
// runs it.
import { spawn } from "node:child_process"
import { existsSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir, homedir } from "node:os"
import { join } from "node:path"

const args = process.argv.slice(2)
const opt = (name, fallback) => { const i = args.indexOf(name); return i >= 0 ? args[i + 1] : fallback }
const BASE = opt("--url", "http://127.0.0.1:12340")
const APP = opt("--app", "")
const IDLE = +opt("--idle", "10")
const ASSERT = args.includes("--assert")
const LIVE = opt("--live", "") // a live page (Rusp::Live): its view's app/live files edited too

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
const FILES = {
  view: join(APP, "app/views/blogs/new.html.erb"),
  css: join(APP, "app/assets/stylesheets/application.css"),
  js: join(APP, "app/javascript/controllers/hello_controller.js"),
  rb: join(APP, "app/controllers/blogs_controller.rb"),
}
if (LIVE) {
  FILES.liveView = join(APP, "app/live/counter_live.html.erb")
  FILES.liveRb = join(APP, "app/live/counter_live.rb")
}
for (const f of Object.values(FILES)) if (!existsSync(f)) { console.log("FAIL --app has no " + f); process.exit(1) }
const ORIGINAL = Object.fromEntries(Object.entries(FILES).map(([k, f]) => [k, readFileSync(f, "utf8")]))
const restore = () => { for (const [k, f] of Object.entries(FILES)) try { if (readFileSync(f, "utf8") !== ORIGINAL[k]) writeFileSync(f, ORIGINAL[k]) } catch (_) { /* the test puts it back too */ } }

const profile = mkdtempSync(join(tmpdir(), "rusp-live-push-"))
const proc = spawn(chrome, [
  "--headless=new", "--remote-debugging-port=0", `--user-data-dir=${profile}`, "--no-first-run",
  "--no-default-browser-check", "--disable-background-networking", "--disable-component-update", "about:blank",
], { stdio: ["ignore", "ignore", "pipe"] })
function done(code) {
  restore()
  const finish = () => {
    try { rmSync(profile, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 }) } catch (_) { /* a temp dir left behind */ }
    process.exit(code)
  }
  if (proc.exitCode !== null) return finish()
  proc.once("exit", finish)
  try { proc.kill("SIGKILL") } catch (_) { finish() }
}
setTimeout(() => { console.error("FAIL timed out"); done(1) }, (IDLE + 600) * 1000).unref()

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

// What the Network panel shows: requests to /rusp/dev/* with their bytes
// on the wire (headers included), WebSocket frames and their payloads.
let loads = 0
const net = { devHttp: 0, devBytes: 0, otherHttp: 0, httpBytes: 0, wsOpened: 0, wsIn: 0, wsOut: 0, wsBytes: 0 }
const urls = new Map()
const devUrls = []
const wsUrls = []
handlers.push((m) => {
  const p = m.params || {}
  if (m.method === "Page.loadEventFired") loads++
  else if (m.method === "Network.requestWillBeSent") {
    urls.set(p.requestId, p.request.url)
    if (new URL(p.request.url).pathname.startsWith("/rusp/dev/")) { net.devHttp++; devUrls.push(p.request.url) }
    else net.otherHttp++
  } else if (m.method === "Network.loadingFinished") {
    const u = urls.get(p.requestId)
    net.httpBytes += p.encodedDataLength || 0
    if (u && new URL(u).pathname.startsWith("/rusp/dev/")) net.devBytes += p.encodedDataLength || 0
  } else if (m.method === "Network.webSocketCreated") { net.wsOpened++; wsUrls.push(p.url) }
  else if (m.method === "Network.webSocketFrameReceived") { net.wsIn++; net.wsBytes += (p.response.payloadData || "").length + 2 }
  else if (m.method === "Network.webSocketFrameSent") { net.wsOut++; net.wsBytes += (p.response.payloadData || "").length + 6 }
})
const snap = () => ({ ...net, loads })
const diff = (a, b) => Object.fromEntries(Object.keys(a).map((k) => [k, b[k] - a[k]]))

let page
async function evaluate(expression) {
  const r = await send("Runtime.evaluate", { expression, awaitPromise: true, returnByValue: true }, page.sessionId)
  if (r.exceptionDetails) throw new Error(r.exceptionDetails.exception ? r.exceptionDetails.exception.description : r.exceptionDetails.text)
  return r.result.value
}
async function waitFor(expression, what, ms = 60000) {
  const until = Date.now() + ms
  let last
  while (Date.now() < until) {
    try { last = await evaluate(expression); if (last) return last } catch (e) { last = e.message }
    await sleep(20)
  }
  throw new Error(`waited ${ms} ms for ${what} (last: ${JSON.stringify(last)})`)
}
const failures = []
const check = (ok, what) => { console.log((ok ? "ok   " : "FAIL ") + what); if (!ok) failures.push(what) }
const step = (what) => console.log("--   " + what)
const results = {}
// Saves the file, then times the page until `cond` holds: what it took and
// whether the page loaded meanwhile.
async function edit(name, file, text, cond, what) {
  const before = loads
  const b0 = net.httpBytes + net.wsBytes
  const t0 = Date.now()
  writeFileSync(file, text)
  await waitFor(cond, what)
  const ms = Date.now() - t0
  const reloaded = loads !== before
  await sleep(300) // (the last responses' byte counts come in)
  const bytes = net.httpBytes + net.wsBytes - b0
  results[name] = { ms, reloaded, bytes }
  console.log(`time ${name}: ${ms} ms from save to page, ${bytes} bytes (${reloaded ? "page reloaded" : "no page load"})`)
  return { ms, reloaded }
}
const form = "!!document.querySelector('form') && !document.title.match(/does not boot|did not build|Error/)"
const kept = `document.getElementById('blog_title') && document.getElementById('blog_title').value === 'typed by me'`
const focused = `document.activeElement === document.getElementById('blog_title')`

try {
  step("open " + BASE + "/blogs/new with " + chrome)
  const { targetId } = await send("Target.createTarget", { url: "about:blank" })
  const { sessionId } = await send("Target.attachToTarget", { targetId, flatten: true })
  page = { sessionId }
  await send("Page.enable", {}, sessionId)
  await send("Runtime.enable", {}, sessionId)
  await send("Network.enable", {}, sessionId)
  await send("Page.navigate", { url: BASE + "/blogs/new" }, sessionId)
  await waitFor("document.readyState === 'complete' && !!window.RuspLive && " + form, "the page and the live client")
  await sleep(1500) // (the client connects)

  step(`idle for ${IDLE} s`)
  const i0 = snap()
  await sleep(IDLE * 1000)
  const idle = diff(i0, snap())
  results.idle = { seconds: IDLE, ...idle }
  console.log(`idle ${IDLE} s: ${idle.devHttp} HTTP requests to /rusp/dev/* (${idle.devBytes} bytes), ` +
    `${idle.otherHttp} other requests, ${idle.wsIn + idle.wsOut} WebSocket frames (${idle.wsBytes} bytes), ${idle.loads} page loads`)
  check(idle.devHttp === 0, "no HTTP request to /rusp/dev/* while idle")
  check(idle.loads === 0, "no page load while idle")

  // what the user typed, where the focus is
  await evaluate("(() => { const i = document.getElementById('blog_title'); i.focus(); i.value = 'typed by me'; i.dispatchEvent(new Event('input', { bubbles: true })); return true })()")

  step("edit the template")
  const probe = `\n<details id="rusp-probe-details"><summary>more</summary>details</details>\n<div id="rusp-probe-stim" data-controller="hello">stim</div>\n`
  let r = await edit("view", FILES.view, ORIGINAL.view + probe + `<p id="rusp-probe">V1</p>\n`,
    "document.getElementById('rusp-probe') && document.getElementById('rusp-probe').textContent === 'V1'", "the edited template")
  check(!r.reloaded, "a template edit morphs the page (no page load)")
  check(await evaluate(kept), "the text typed in a field is kept")
  check(await evaluate(focused), "the focus is kept")
  await evaluate("document.getElementById('rusp-probe-details').open = true")
  r = await edit("view2", FILES.view, ORIGINAL.view + probe + `<p id="rusp-probe">V2</p>\n`,
    "document.getElementById('rusp-probe') && document.getElementById('rusp-probe').textContent === 'V2'", "the second template edit")
  check(!r.reloaded && await evaluate("document.getElementById('rusp-probe-details').open"), "an open <details> stays open")

  step("edit the stylesheet")
  await evaluate("window.__sameDocument = true")
  r = await edit("css", FILES.css, ORIGINAL.css + "\n#rusp-probe-stim { outline: 3px solid rgb(1, 2, 3); }\n",
    "getComputedStyle(document.getElementById('rusp-probe-stim')).outlineColor === 'rgb(1, 2, 3)'", "the new stylesheet applied")
  check(!r.reloaded && await evaluate("window.__sameDocument === true"), "a stylesheet edit swaps the stylesheet (no page load)")
  check(await evaluate(kept), "the text typed is kept across the stylesheet swap")

  step("edit the Stimulus controller")
  r = await edit("stimulus", FILES.js, ORIGINAL.js.replace(/connect\(\)\s*\{\s*\}/, 'connect() {\n    this.element.textContent = "S1"\n  }'),
    "document.getElementById('rusp-probe-stim') && document.getElementById('rusp-probe-stim').textContent === 'S1'", "the controller reloaded")
  check(!r.reloaded, "a Stimulus controller edit reloads the controller (no page load)")
  if (!r.reloaded) check(await evaluate(kept), "the text typed is kept across the controller reload")
  else await evaluate("(() => { const i = document.getElementById('blog_title'); i.focus(); i.value = 'typed by me'; return true })()")

  step("edit a method of the controller")
  const good = ORIGINAL.rb
  r = await edit("ruby_method", FILES.rb, good.replace("@blog = Blog.new\n", "@blog = Blog.new(body: \"R1\")\n"),
    "document.getElementById('blog_body') && document.getElementById('blog_body').value === 'R1'", "the patched method's page")
  check(!r.reloaded, "a method edit morphs the page (no page load)")
  check(await evaluate(kept), "the text typed is kept across the method edit")

  step("change the controller's shape (a whole reload)")
  r = await edit("ruby_reload", FILES.rb, good.replace("@blog = Blog.new\n", "@blog = Blog.new(body: rusp_probe_body)\n")
    .replace(/\nend\s*$/, "\n\n  def rusp_probe_body\n    \"R2\"\n  end\nend\n"),
    "document.getElementById('blog_body') && document.getElementById('blog_body').value === 'R2'", "the reloaded app's page")
  check(!r.reloaded, "a whole reload morphs the page after the restart (no page load)")
  check(await evaluate(kept), "the text typed is kept across the whole reload")

  step("code that does not boot, then its fix")
  r = await edit("error_shown", FILES.rb, good.replace("@blog = Blog.new\n", "@blog = Blog.new\n    def qa_marker(\n"),
    "/does not boot|did not build/.test(document.title + document.body.textContent)", "the error page")
  r = await edit("error_cleared", FILES.rb, good, form + " && !/does not boot|did not build/.test(document.body.textContent)", "the page back")
  check(true, "the fix puts the page back without a manual reload")

  if (LIVE) {
    step("open the live page " + LIVE)
    await sleep(3000) // (the reload the fix made settles)
    const wsBefore = net.wsOpened
    await send("Page.navigate", { url: BASE + LIVE }, page.sessionId)
    await waitFor("document.readyState === 'complete' && !!window.RuspLive && !!document.querySelector('[rusp-live]') && window.RuspLive.via === 'rusp.js'", "the live page and its client")
    await sleep(1000)
    const own = wsUrls.slice(wsBefore).filter((u) => u.includes("/rusp/dev/"))
    check(own.length === 0, "one WebSocket on the live page: the page's client rides the live view's" + (own.length ? " (" + wsUrls.slice(wsBefore).join(", ") + ")" : ""))
    // state the server holds (a count), and a field typed in and not sent
    for (let i = 0; i < 2; i++) {
      await evaluate("document.getElementById('inc').click(), true")
      await waitFor(`document.getElementById('count').textContent === '${i + 1}'`, "the count")
    }
    await evaluate("(() => { const i = document.getElementById('note'); i.focus(); i.value = 'unsaved note'; return true })()")
    const pageGets = () => [...urls.values()].filter((u) => new URL(u).pathname === LIVE).length
    let g0 = pageGets(), w0 = net.wsBytes
    let r = await edit("live_view", FILES.liveView, ORIGINAL.liveView + `<p id="rusp-probe-live">L1</p>\n`,
      "document.getElementById('rusp-probe-live') && document.getElementById('rusp-probe-live').textContent === 'L1'", "the live view's new template")
    results.live_view.wsBytes = net.wsBytes - w0
    results.live_view.pageFetches = pageGets() - g0
    console.log(`live template edit: ${results.live_view.wsBytes} bytes over the WebSocket, ${results.live_view.pageFetches} fetches of the page`)
    check(!r.reloaded && results.live_view.pageFetches === 0, "a live view's template edit renders it again over its socket (no page load, no fetch)")
    check(await evaluate("document.getElementById('count').textContent") === "2", "the live view keeps its state (the count) across the template edit")
    check(await evaluate("document.getElementById('note').value") === "unsaved note", "the live view keeps a typed, unsent value across the template edit")
    const change0 = await evaluate("window.RuspLive.change")
    const l0 = loads
    r = await edit("live_method", FILES.liveRb, ORIGINAL.liveRb.replace("@count += 1", "@count += 10"),
      `window.RuspLive.change !== ${JSON.stringify(change0)}`, "the method edit's news")
    await evaluate("document.getElementById('inc').click(), true")
    await waitFor("document.getElementById('count').textContent === '12'", "the edited event handler")
    check(loads === l0, "a live view's method edit needs no page load, and the view keeps its state (2 + 10)")
    check(await evaluate("document.getElementById('note').value") === "unsaved note", "the live view keeps the typed value across the method edit")
    writeFileSync(FILES.liveView, ORIGINAL.liveView)
    writeFileSync(FILES.liveRb, ORIGINAL.liveRb)
    await waitFor("!document.getElementById('rusp-probe-live')", "the live template back")
  }

  step("idle again for 5 s")
  await sleep(3000) // (the page settles after the last reload)
  const j0 = snap()
  await sleep(5000)
  const after = diff(j0, snap())
  check(after.devHttp === 0, "no HTTP request to /rusp/dev/* while idle after the edits" + (after.devHttp ? " (" + devUrls.slice(-after.devHttp).join(", ") + "; " + await evaluate("window.RuspLive.via") + ")" : ""))
  console.log("RESULTS " + JSON.stringify(results))
  if (ASSERT && failures.length) { console.log("FAIL " + failures.join("; ")); done(1) } else { console.log("PASS"); done(0) }
} catch (e) {
  console.log("RESULTS " + JSON.stringify(results))
  console.log("FAIL " + e.message)
  done(1)
}
