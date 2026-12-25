// Runs in <head> before the page paints: the theme the visitor chose last
// time (the toggle in the header stores it), else the OS preference.
(function () {
  var t = null;
  try { t = localStorage.getItem("rusp-theme"); } catch (e) {}
  if (t !== "light" && t !== "dark") {
    t = window.matchMedia && window.matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light";
  }
  document.documentElement.setAttribute("data-theme", t);
})();
