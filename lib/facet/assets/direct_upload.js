// Facet direct uploads (facet/storage/direct_uploads): a form's
// <input type="file" data-direct-upload-url> sends its files to storage
// before the form is submitted, and the form carries the blobs' signed ids.
// Events on the input: direct-upload:start, direct-upload:end (detail.blob),
// direct-upload:error (detail.error); on the form: direct-uploads:end.
(function () {
  function hex(buf) {
    return Array.from(new Uint8Array(buf)).map(function (b) { return b.toString(16).padStart(2, "0") }).join("")
  }

  function csrfToken() {
    var m = document.querySelector('meta[name="csrf-token"]')
    return m ? m.content : ""
  }

  async function upload(input, file) {
    input.dispatchEvent(new CustomEvent("direct-upload:start", { bubbles: true, detail: { file: file } }))
    var digest = hex(await crypto.subtle.digest("SHA-256", await file.arrayBuffer()))
    var res = await fetch(input.dataset.directUploadUrl, {
      method: "POST",
      credentials: "same-origin",
      headers: { "Content-Type": "application/json", "Accept": "application/json", "X-CSRF-Token": csrfToken() },
      body: JSON.stringify({ blob: { filename: file.name, content_type: file.type || "application/octet-stream",
                                     byte_size: file.size, checksum: digest } })
    })
    if (!res.ok) throw new Error("direct upload: " + res.status + " " + (await res.text()))
    var blob = await res.json()
    var put = await fetch(blob.direct_upload.url, { method: "PUT", headers: blob.direct_upload.headers, body: file })
    if (!put.ok) throw new Error("direct upload: storage answered " + put.status)
    input.dispatchEvent(new CustomEvent("direct-upload:end", { bubbles: true, detail: { blob: blob } }))
    return blob
  }

  document.addEventListener("submit", async function (event) {
    var form = event.target
    var inputs = Array.from(form.querySelectorAll("input[type=file][data-direct-upload-url]"))
      .filter(function (i) { return i.files && i.files.length > 0 && !i.disabled })
    if (inputs.length === 0 || form.dataset.directUploading === "done") return
    event.preventDefault()
    var submitter = event.submitter
    form.dataset.directUploading = "running"
    try {
      for (var input of inputs) {
        for (var file of Array.from(input.files)) {
          var blob = await upload(input, file)
          var hidden = document.createElement("input")
          hidden.type = "hidden"
          hidden.name = input.name
          hidden.value = blob.signed_id
          input.insertAdjacentElement("beforebegin", hidden)
        }
        input.disabled = true // the bytes went to storage; the form sends the signed ids
      }
      form.dataset.directUploading = "done"
      form.dispatchEvent(new CustomEvent("direct-uploads:end", { bubbles: true }))
      if (form.requestSubmit) form.requestSubmit(submitter); else form.submit()
    } catch (error) {
      delete form.dataset.directUploading
      inputs[0].dispatchEvent(new CustomEvent("direct-upload:error", { bubbles: true, detail: { error: error } }))
      alert(error.message)
    }
  }, true)
})()
