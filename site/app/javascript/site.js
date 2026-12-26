// The site's behaviour, in plain JavaScript: the theme toggle, the guides
// menu on small screens, the table of contents' current section, and the
// search box over /search.json (loaded the first time the box is used).
(function () {
  "use strict";

  // The site's root: this script is served from <root>/assets/ (the static
  // export can put the whole site under a path, e.g. /rusp/).
  var script = document.currentScript;
  var base = script ? new URL(script.src, location.href).pathname.replace(/\/[^\/]*$/, "").replace(/\/assets$/, "") : "";

  function ready(fn) {
    if (document.readyState !== "loading") fn();
    else document.addEventListener("DOMContentLoaded", fn);
  }

  ready(function () {
    themeToggle();
    navToggle();
    tocHighlight();
    search();
  });

  // ---- theme ---------------------------------------------------------------

  function themeToggle() {
    var button = document.querySelector(".theme-toggle");
    if (!button) return;
    var root = document.documentElement;
    function label() {
      var dark = root.getAttribute("data-theme") === "dark";
      button.setAttribute("aria-label", dark ? "Switch to light theme" : "Switch to dark theme");
      button.setAttribute("aria-pressed", dark ? "true" : "false");
    }
    label();
    button.addEventListener("click", function () {
      var next = root.getAttribute("data-theme") === "dark" ? "light" : "dark";
      root.setAttribute("data-theme", next);
      try { localStorage.setItem("rusp-theme", next); } catch (e) {}
      label();
    });
  }

  // ---- the guides menu on small screens -------------------------------------

  function navToggle() {
    var button = document.querySelector(".nav-toggle");
    var sidebar = document.getElementById("sidebar");
    if (!button || !sidebar) return;
    function set(open) {
      sidebar.classList.toggle("open", open);
      button.setAttribute("aria-expanded", open ? "true" : "false");
      button.querySelector(".visually-hidden").textContent = open ? "Hide the guides menu" : "Show the guides menu";
    }
    button.addEventListener("click", function () { set(!sidebar.classList.contains("open")); });
    document.addEventListener("keydown", function (e) {
      if (e.key === "Escape" && sidebar.classList.contains("open")) { set(false); button.focus(); }
    });
  }

  // ---- table of contents: mark the section being read -----------------------

  function tocHighlight() {
    var links = Array.prototype.slice.call(document.querySelectorAll(".toc a"));
    if (!links.length || !("IntersectionObserver" in window)) return;
    var byId = {};
    links.forEach(function (a) { byId[decodeURIComponent(a.hash.slice(1))] = a; });
    var headings = links.map(function (a) { return document.getElementById(decodeURIComponent(a.hash.slice(1))); })
      .filter(Boolean);
    var visible = {};
    var observer = new IntersectionObserver(function (entries) {
      entries.forEach(function (e) { visible[e.target.id] = e.isIntersecting; });
      var current = null;
      for (var i = 0; i < headings.length; i++) {
        if (visible[headings[i].id]) { current = headings[i]; break; }
      }
      if (!current) return;
      links.forEach(function (a) { a.classList.remove("active"); });
      var link = byId[current.id];
      if (link) link.classList.add("active");
    }, { rootMargin: "-70px 0px -65% 0px" });
    headings.forEach(function (h) { observer.observe(h); });
  }

  // ---- search ----------------------------------------------------------------

  function search() {
    var input = document.getElementById("search-input");
    var list = document.getElementById("search-results");
    if (!input || !list) return;
    var index = null;
    var loading = null;
    var results = [];
    var selected = -1;

    function load() {
      if (index || loading) return loading;
      loading = fetch(base + "/search.json")
        .then(function (r) { return r.json(); })
        .then(function (data) { index = build(data.pages || []); return index; })
        .catch(function () { index = []; return index; });
      return loading;
    }

    // One entry per page and one per heading, each with its text in lower case.
    function build(pages) {
      var out = [];
      pages.forEach(function (p) {
        out.push({ title: p.title, page: p.group, url: p.url, hay: (p.title + " " + p.summary).toLowerCase(), weight: 3 });
        (p.headings || []).forEach(function (h) {
          out.push({ title: h[0], page: p.title, url: p.url + "#" + h[1], hay: h[0].toLowerCase(), weight: 1 });
        });
      });
      return out;
    }

    function find(query) {
      var words = query.toLowerCase().split(/\s+/).filter(Boolean);
      if (!words.length) return [];
      var scored = [];
      index.forEach(function (e) {
        var score = 0;
        for (var i = 0; i < words.length; i++) {
          var at = e.hay.indexOf(words[i]);
          if (at < 0) return;
          score += at === 0 || e.hay.charAt(at - 1) === " " ? 2 : 1;
        }
        if (e.title.toLowerCase() === query.toLowerCase()) score += 5;
        scored.push({ e: e, score: score * e.weight });
      });
      scored.sort(function (a, b) { return b.score - a.score || a.e.title.length - b.e.title.length; });
      return scored.slice(0, 12).map(function (s) { return s.e; });
    }

    // The text with the query's words marked, as DOM nodes (no HTML parsing).
    function highlight(el, text, words) {
      var lower = text.toLowerCase();
      var i = 0;
      while (i < text.length) {
        var best = -1, len = 0;
        words.forEach(function (w) {
          var at = lower.indexOf(w, i);
          if (at >= 0 && (best < 0 || at < best)) { best = at; len = w.length; }
        });
        if (best < 0) { el.appendChild(document.createTextNode(text.slice(i))); break; }
        if (best > i) el.appendChild(document.createTextNode(text.slice(i, best)));
        var m = document.createElement("mark");
        m.textContent = text.slice(best, best + len);
        el.appendChild(m);
        i = best + len;
      }
    }

    function render(query) {
      list.textContent = "";
      selected = -1;
      if (!query.trim()) { close(); return; }
      results = find(query);
      var words = query.toLowerCase().split(/\s+/).filter(Boolean);
      if (!results.length) {
        var li = document.createElement("li");
        li.className = "empty";
        li.textContent = "No results for “" + query + "”";
        list.appendChild(li);
      }
      results.forEach(function (r, i) {
        var li = document.createElement("li");
        li.id = "search-result-" + i;
        li.setAttribute("role", "option");
        li.setAttribute("aria-selected", "false");
        var a = document.createElement("a");
        a.href = base + r.url;
        a.tabIndex = -1;
        var t = document.createElement("span");
        t.className = "result-title";
        highlight(t, r.title, words);
        var p = document.createElement("span");
        p.className = "result-page";
        p.textContent = r.page;
        a.appendChild(t);
        a.appendChild(p);
        li.appendChild(a);
        list.appendChild(li);
      });
      list.hidden = false;
      input.setAttribute("aria-expanded", "true");
    }

    function close() {
      list.hidden = true;
      input.setAttribute("aria-expanded", "false");
      input.removeAttribute("aria-activedescendant");
      selected = -1;
    }

    function move(delta) {
      if (!results.length) return;
      var items = list.querySelectorAll("[role=option]");
      if (selected >= 0) items[selected].setAttribute("aria-selected", "false");
      selected = (selected + delta + results.length) % results.length;
      items[selected].setAttribute("aria-selected", "true");
      input.setAttribute("aria-activedescendant", items[selected].id);
      items[selected].scrollIntoView({ block: "nearest" });
    }

    input.addEventListener("focus", load);
    input.addEventListener("input", function () {
      var q = input.value;
      if (index) render(q);
      else load().then(function () { if (input.value === q) render(q); });
    });
    input.addEventListener("keydown", function (e) {
      if (e.key === "ArrowDown") { e.preventDefault(); move(1); }
      else if (e.key === "ArrowUp") { e.preventDefault(); move(-1); }
      else if (e.key === "Enter") {
        var r = results[selected >= 0 ? selected : 0];
        if (r && !list.hidden) { e.preventDefault(); location.href = base + r.url; }
      } else if (e.key === "Escape") {
        if (!list.hidden) { e.preventDefault(); close(); } else { input.blur(); }
      }
    });
    document.addEventListener("click", function (e) {
      if (!e.target.closest || !e.target.closest(".search")) close();
    });
    // "/" focuses the search box (unless the visitor is typing somewhere)
    document.addEventListener("keydown", function (e) {
      var tag = (document.activeElement && document.activeElement.tagName) || "";
      if (e.key === "/" && !e.metaKey && !e.ctrlKey && !e.altKey && tag !== "INPUT" && tag !== "TEXTAREA") {
        e.preventDefault();
        input.focus();
      }
    });
  }
})();
