// Rusp::Live's client in a real browser, on examples/ui's /live/parity
// (ParityLive): JS commands and what they set staying across the server's
// patches, transitions, loading classes, rusp-mounted / rusp-connected /
// rusp-remove, focus commands, dispatch, exec, push_event heard on window,
// exec_js from the server, a hook's pushEvent reply, and change tracking
// (a slot reading only @b is not evaluated by events that change @a).
//
//   node test/browser/live_js.mjs --url http://127.0.0.1:8330 [--chrome PATH]
//
// No packages: Chromium over the DevTools protocol with Node's own
// WebSocket (Node 22 or later), found as test/browser/live_reload.mjs finds
// it; it downloads nothing. Exit status 2: skipped (no browser, no
// WebSocket). test/views_feature_test.rb runs it.
import { spawn } from "node:child_process"
import { existsSync, mkdtempSync, readdirSync, rmSync } from "node:fs"
import { tmpdir, homedir } from "node:os"
import { join } from "node:path"

const args = process.argv.slice(2)
const opt = (name, fallback) => { const i = args.indexOf(name); return i >= 0 ? args[i + 1] : fallback }
const BASE = opt("--url", "http://127.0.0.1:8330")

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

const profile = mkdtempSync(join(tmpdir(), "rusp-live-js-"))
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

const $ = (sel, expr) => `document.querySelector(${JSON.stringify(sel)})${expr}`
const click = (page, sel) => evaluate(page, $(sel, ".click(), true"))
const has = (page, sel, cls) => evaluate(page, $(sel, `.classList.contains(${JSON.stringify(cls)})`))
const text = (page, sel) => evaluate(page, $(sel, ".textContent"))

try {
  step("open " + BASE + "/live/parity with " + chrome)
  const { targetId } = await send("Target.createTarget", { url: "about:blank" })
  const { sessionId } = await send("Target.attachToTarget", { targetId, flatten: true })
  const page = { sessionId }
  await send("Page.enable", {}, sessionId)
  await send("Runtime.enable", {}, sessionId)
  // listeners in place before rusp.js runs
  await send("Page.addScriptToEvaluateOnNewDocument", { source: `
    window.__heard = []; window.__pages = [];
    window.addEventListener("rusp:hello", (e) => window.__heard.push(e.detail));
    window.addEventListener("rusp:page-loading-start", (e) => window.__pages.push("start:" + e.detail.kind));
    window.addEventListener("rusp:page-loading-stop", (e) => window.__pages.push("stop:" + e.detail.kind));
    document.addEventListener("custom", (e) => { window.__custom = e.detail; }, true);` }, sessionId)
  await send("Page.navigate", { url: BASE + "/live/parity" }, sessionId)
  await waitFor(page, "document.readyState === 'complete' && !!window.Rusp", "the page and rusp.js")

  step("join")
  await waitFor(page, $("#conn", ".classList.contains('is-connected')"), "rusp-connected ran on the join")
  check(true, "rusp-connected ran its commands when the socket joined")
  check(await has(page, "#mnt", "mounted-ran"), "rusp-mounted ran on the element")
  check(await evaluate(page, "window.__pages.join()") === "start:initial,stop:initial", "page loading events around the join")
  await waitFor(page, $("#hook", ".dataset.pong === '7'"), "the hook's pushEvent reply")
  check(true, "a hook's pushEvent promise resolves to the server's reply")
  await waitFor(page, $("#colo", ".textContent === 'colocated'"), "the colocated hook mounted")
  check(true, "a colocated hook (<script type=\"rusp/hook\"> in the template) mounts")

  step("flash")
  await click(page, "#save")
  await waitFor(page, $("#flash", ".textContent === 'Saved'"), "put_flash shown")
  await click(page, "#clear-flash")
  await waitFor(page, $("#flash", ".textContent === ''"), "lv:clear-flash")
  check(true, "put_flash shows at once and lv:clear-flash takes it away")

  step("change tracking")
  await click(page, "#touch-b")
  await waitFor(page, $("#b", ".textContent === 'b=1'"), "@b changed")
  for (let i = 1; i <= 3; i++) {
    await click(page, "#touch-a")
    await waitFor(page, $("#a", `.textContent === '${i}'`), "@a = " + i)
  }
  await click(page, "#report-btn")
  await waitFor(page, $("#report", ".textContent !== '-1'"), "the report")
  check(await text(page, "#report") === "2", "events that changed only @a did not evaluate the slot reading @b (evaluations: " + await text(page, "#report") + ")")

  step("JS commands stay across patches")
  await click(page, "#add-class")
  await click(page, "#remove-class")
  await click(page, "#set-attr")
  await click(page, "#show")
  await click(page, "#ignore")
  await click(page, "#toggle-attr")
  check(await has(page, "#sticky", "js-added") && !(await has(page, "#sticky", "base")), "add_class / remove_class")
  check(await evaluate(page, $("#tattr", ".getAttribute('aria-pressed')")) === "true", "toggle_attribute set the first value")
  await click(page, "#patch")
  await waitFor(page, $("#sticky", ".dataset.tick === '1'"), "the server's patch of #sticky")
  check(await has(page, "#sticky", "odd"), "the server's class change applied")
  check(await has(page, "#sticky", "js-added") && !(await has(page, "#sticky", "base")), "classes set by commands survive the patch")
  check(await evaluate(page, $("#sticky", ".getAttribute('aria-expanded')")) === "true", "an attribute set by a command survives the patch")
  check(await has(page, "#panel", "panel-1") && await evaluate(page, $("#panel", ".style.display")) === "block", "show survives a patch of the element's style and class")
  check(await evaluate(page, $("#ign", ".title")) === "t0", "ignore_attributes keeps the server's change out")
  await click(page, "#toggle-attr")
  check(await evaluate(page, $("#tattr", ".getAttribute('aria-pressed')")) === "false", "toggle_attribute switched to the second value")

  step("transitions")
  check(await evaluate(page, "document.querySelector('#transition').click(), ['t-run', 't-start'].every((c) => document.querySelector('#tr').classList.contains(c))"),
    "running and start classes at once")
  await waitFor(page, $("#tr", ".classList.contains('t-end') && !document.querySelector('#tr').classList.contains('t-start')"), "end instead of start", 2000)
  check(true, "end class replaced start on the next frames")
  await click(page, "#patch")
  await sleep(150)
  check(await evaluate(page, $("#sticky", ".dataset.tick")) === "1", "a blocking transition holds the server's patch")
  await waitFor(page, $("#tr", ".classList.contains('t-run') === false && document.querySelector('#tr').classList.contains('t-end') === false"), "the transition's end", 2000)
  check(true, "the transition's classes leave after its time")
  await waitFor(page, $("#sticky", ".dataset.tick === '2'"), "the held patch", 2000)
  check(true, "the held patch is applied when the transition ends")
  // (a long one, started from the page: a loaded machine's round trip stays inside it)
  check(await evaluate(page, "Rusp.js().transition(document.querySelector('#tr'), ['t-run', 't-start', 't-end'], { time: 4000, blocking: false }), document.querySelector('#tr').classList.contains('t-run')"),
    "a transition with blocking: false")
  await click(page, "#patch")
  await waitFor(page, $("#tr", ".classList.contains('tr-3')"), "a patch during the transition", 3000)
  check(await has(page, "#tr", "t-run"), "a patch during a non-blocking transition keeps its classes (" + await evaluate(page, $("#tr", ".className")) + ")")
  await waitFor(page, $("#tr", ".classList.contains('t-run') === false"), "its end", 6000)

  step("loading classes")
  await evaluate(page, "Rusp.enableLatencySim(300), true")
  await click(page, "#push-loading")
  check(await has(page, "#push-loading", "rusp-click-loading") && await has(page, "#ld", "rusp-click-loading"), "the clicked element and push's loading: target get rusp-click-loading")
  await waitFor(page, $("#push-loading", ".classList.contains('rusp-click-loading') === false"), "the reply", 5000)
  check(!(await has(page, "#ld", "rusp-click-loading")), "the loading classes leave with the reply")
  await click(page, "#touch-a")
  check(await has(page, "#touch-a", "rusp-click-loading"), "a rusp-click element has rusp-click-loading while its reply is pending")
  await waitFor(page, $("#touch-a", ".classList.contains('rusp-click-loading') === false"), "the reply", 5000)
  await evaluate(page, "Rusp.disableLatencySim(), true")

  step("focus, dispatch, exec, concat, scopes")
  await click(page, "#push-focus")
  check(await evaluate(page, "document.activeElement.id") === "f2", "focus")
  await click(page, "#pop-focus")
  check(await evaluate(page, "document.activeElement.id") === "f1", "pop_focus focused what push_focus remembered")
  await click(page, "#focus-first")
  check(await evaluate(page, "document.activeElement.id") === "f3", "focus_first")
  await click(page, "#dispatch")
  check(await evaluate(page, "window.__custom && window.__custom.x") === 1, "dispatch with detail")
  await click(page, "#exec")
  check(await has(page, "#ex", "opened"), "exec ran the commands of another element's attribute")
  await click(page, "#concat")
  check(await has(page, "#cc", "c1") && await has(page, "#cc", "c2"), "concat")
  await click(page, "#closest")
  check(await evaluate(page, "document.querySelector('.card').classList.contains('hit')"), "closest: target")
  await click(page, "#inner")
  check(await evaluate(page, "document.querySelector('#inner span').classList.contains('hit')"), "inner: target")

  step("server pushes")
  await click(page, "#server-js")
  await waitFor(page, $("#srv", ".classList.contains('from-server')"), "exec_js from the server")
  check(true, "exec_js ran the server's commands on the element")
  check(await evaluate(page, "window.__heard.length === 1 && window.__heard[0].n === 1"), "push_event heard on window")

  step("rusp-remove")
  // (what the leaving element went through, recorded as it happened)
  await evaluate(page, `(() => { const rm = document.querySelector('#rm'); window.__rm = [];
    new MutationObserver(() => window.__rm.push(rm.isConnected + ':' + rm.className)).observe(rm, { attributes: true }); return true })()`)
  await click(page, "#drop-rm")
  await waitFor(page, "!document.querySelector('#rm')", "the element gone", 5000)
  const seen = await evaluate(page, "window.__rm.join(' | ')")
  check(/true:.*rm-run/.test(seen), "a removed element runs its rusp-remove transition while still in the page (" + seen + ")")
  check(true, "and leaves once the transition ends")

  step("debug helpers")
  check(await evaluate(page, "Rusp.enableDebug(), sessionStorage.getItem('rusp:debug') === '1'"), "enableDebug")
  check(await evaluate(page, "Rusp.disableDebug(), Rusp.isConnected()"), "disableDebug, isConnected")
  console.log("PASS")
  done(0)
} catch (e) {
  console.log("FAIL " + e.message)
  done(1)
}
