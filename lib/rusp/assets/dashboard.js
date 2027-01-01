/* Rusp dashboard (part of Rusp, same license). The pages update over the
 * dashboard's live view (rusp.js: the server pushes what changed); while
 * its WebSocket is refused or down, this polls the page fragment instead.
 * Also: a confirmation for every mutating form (data-confirm). */
(() => {
  "use strict";
  document.addEventListener("submit", (e) => {
    const f = e.target.closest("form[data-confirm]");
    if (f && !window.confirm(f.getAttribute("data-confirm"))) { e.preventDefault(); e.stopPropagation(); }
  }, true);
  const root = document.getElementById("rusp-dash");
  if (!root) return;
  const live = () => { const v = root.ruspView; return v && v.tree && !root.classList.contains("rusp-disconnected"); };
  function poll() {
    const u = new URL(location.href);
    u.searchParams.set("fragment", "1");
    fetch(u, { headers: { "Accept": "text/html" }, credentials: "same-origin" })
      .then((r) => (r.ok ? r.text() : null))
      .then((html) => { if (html != null && !live()) root.innerHTML = html; })
      .catch(() => {});
  }
  setInterval(() => { if (!live()) poll(); }, 2000);
})();
