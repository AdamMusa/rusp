// The site's behaviour, in plain JavaScript: the guides menu on small
// screens and the table of contents' current section.
(function () {
  "use strict";

  function ready(fn) {
    if (document.readyState !== "loading") fn();
    else document.addEventListener("DOMContentLoaded", fn);
  }

  ready(function () {
    navToggle();
    tocHighlight();
  });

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

})();
