// Facet's rich-text editor (f.rich_text_area): a toolbar over a
// contenteditable area that keeps the form's textarea (hidden once this
// runs) in step with its HTML. The server sanitizes what arrives
// (Facet::RichText), so the editor is a convenience, not a boundary.
(function () {
  function setup(root) {
    if (root.dataset.ready) return
    root.dataset.ready = "1"
    var toolbar = root.querySelector(".facet-rich-text-toolbar")
    var editor = root.querySelector(".facet-rich-text-editor")
    var field = root.querySelector("textarea")
    toolbar.hidden = false
    editor.hidden = false
    field.hidden = true
    var sync = function () { field.value = editor.innerHTML }
    editor.addEventListener("input", sync)
    editor.addEventListener("blur", sync)
    toolbar.addEventListener("mousedown", function (e) { if (e.target.closest("button")) e.preventDefault() })
    toolbar.addEventListener("click", function (e) {
      var b = e.target.closest("button[data-command]")
      if (!b) return
      var parts = b.dataset.command.split(":")
      var value = parts[1] || null
      if (parts[0] === "createLink") {
        value = prompt("Link to (https://...)")
        if (!value || !/^(https?:|mailto:)/i.test(value)) return
      }
      if (parts[0] === "formatBlock") value = "<" + value + ">"
      editor.focus()
      document.execCommand(parts[0], false, value)
      sync()
    })
    var form = root.closest("form")
    if (form) form.addEventListener("submit", sync)
  }
  function scan() { document.querySelectorAll("[data-facet-rich-text]").forEach(setup) }
  document.addEventListener("DOMContentLoaded", scan)
  document.addEventListener("turbo:load", scan)
  document.addEventListener("turbo:frame-load", scan)
  if (document.readyState !== "loading") scan()
})()
