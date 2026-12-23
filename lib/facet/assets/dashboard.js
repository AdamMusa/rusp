/* Facet dashboard (part of Facet, same license). The pages update over the
 * dashboard's live component (facet.js, one render a second); if its
 * WebSocket is refused or down, this falls back to polling the page
 * fragment. Also: a confirmation for every mutating form (data-confirm). */
(() => {
  "use strict";
  document.addEventListener("submit", (e) => {
    const f = e.target.closest("form[data-confirm]");
    if (f && !window.confirm(f.getAttribute("data-confirm"))) { e.preventDefault(); e.stopPropagation(); }
  }, true);
  const root = document.getElementById("facet-dash");
  if (!root) return;
  let lastLive = Date.now(), own = false;
  new MutationObserver(() => { if (own) { own = false; return; } lastLive = Date.now(); })
    .observe(root, { childList: true, subtree: true, characterData: true });
  function poll() {
    const u = new URL(location.href);
    u.searchParams.set("fragment", "1");
    fetch(u, { headers: { "Accept": "text/html" }, credentials: "same-origin" })
      .then((r) => (r.ok ? r.text() : null))
      .then((html) => { if (html != null && Date.now() - lastLive > 3000) { own = true; root.innerHTML = html; } })
      .catch(() => {});
  }
  setInterval(() => { if (Date.now() - lastLive > 3000) poll(); }, 2000);
})();
