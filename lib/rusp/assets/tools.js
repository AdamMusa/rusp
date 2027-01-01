/* Rusp's built-in tools (part of Rusp, same license). Everything works without
 * it; this adds: the dark/light toggle, select-all, confirmations, keyboard
 * shortcuts (/ search, n new, e edit, Esc leave a field) and belongs_to lookups. */
(() => {
  "use strict";
  const root = document.documentElement;
  const saved = localStorage.getItem("rusp-admin-theme");
  if (saved) root.dataset.theme = saved;

  function ready() {
    document.addEventListener("click", (e) => {
      const t = e.target.closest("[data-theme-toggle]");
      if (!t) return;
      const dark = root.dataset.theme ? root.dataset.theme === "dark" : matchMedia("(prefers-color-scheme: dark)").matches;
      root.dataset.theme = dark ? "light" : "dark";
      localStorage.setItem("rusp-admin-theme", root.dataset.theme);
    });
    // copy a snippet (empty states): data-copy="<id of the element>"
    document.addEventListener("click", (e) => {
      const b = e.target.closest("[data-copy]");
      if (!b) return;
      const el = document.getElementById(b.dataset.copy);
      if (!el || !navigator.clipboard) return;
      navigator.clipboard.writeText(el.textContent.trim()).then(() => {
        b.classList.add("copied");
        b.title = "Copied";
        setTimeout(() => { b.classList.remove("copied"); b.title = "Copy"; }, 1600);
      });
    });
    // select all rows
    document.addEventListener("change", (e) => {
      if (!e.target.matches("[data-select-all]")) return;
      const form = e.target.closest("form");
      form.querySelectorAll('tbody input[type=checkbox][name^="ids["]').forEach((c) => { c.checked = e.target.checked; });
    });
    // confirmations: forms with data-confirm, and the bulk action's option
    document.addEventListener("submit", (e) => {
      const f = e.target;
      let msg = f.dataset.confirm || "";
      if (f.matches("[data-bulk]")) {
        if (!f.querySelector('tbody input[type=checkbox]:checked')) { e.preventDefault(); alert("Select at least one row."); return; }
        const opt = f.querySelector("select[name=bulk_action]").selectedOptions[0];
        msg = (opt && opt.dataset.confirm) || "";
      }
      if (msg && !confirm(msg)) { e.preventDefault(); e.stopImmediatePropagation(); }
    }, true);
    // keyboard shortcuts
    document.addEventListener("keydown", (e) => {
      const tag = (e.target.tagName || "").toLowerCase();
      const typing = tag === "input" || tag === "textarea" || tag === "select" || e.target.isContentEditable;
      if (e.key === "Escape" && typing) { e.target.blur(); return; }
      if (typing || e.metaKey || e.ctrlKey || e.altKey) return;
      if (e.key === "/") {
        const s = document.querySelector("[data-search]") || document.querySelector(".gsearch input");
        if (s) { e.preventDefault(); s.focus(); s.select(); }
      } else {
        const a = document.querySelector('[data-key="' + e.key + '"]');
        if (a) { e.preventDefault(); a.click(); }
      }
    });
    // belongs_to lookups: type to search the target resource, fills the select
    document.querySelectorAll("input.lookup[data-lookup]").forEach((input) => {
      const sel = document.getElementById(input.dataset.for);
      if (!sel) return;
      input.hidden = false;
      let timer = 0;
      input.addEventListener("input", () => {
        clearTimeout(timer);
        timer = setTimeout(async () => {
          const res = await fetch(input.dataset.lookup + "?q=" + encodeURIComponent(input.value), { headers: { Accept: "application/json" } });
          if (!res.ok) return;
          const items = await res.json();
          const cur = sel.value;
          const blank = sel.querySelector('option[value=""]');
          sel.replaceChildren(...(blank ? [blank] : []), ...items.map((it) => {
            const o = document.createElement("option");
            o.value = it.id; o.textContent = it.label; o.selected = it.id === cur;
            return o;
          }));
          if (items.length && !sel.value) sel.value = items[0].id;
        }, 200);
      });
    });
    const err = document.querySelector("[data-focus]");
    if (err) err.focus();
  }
  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", ready); else ready();
})();
