// Applied before the body is parsed, so a night theme never flashes a day frame first.
(function () {
  var stored = null;
  // `localStorage` can throw (a `file://` page, private modes).
  try { stored = localStorage.getItem("board.theme"); } catch (e) {}
  var param = new URLSearchParams(location.search).get("theme");
  var theme = param === "night" || param === "day" ? param : stored;
  if (theme !== "night" && theme !== "day") {
    // Nothing chosen yet: follow the system rather than assuming day.
    theme = window.matchMedia && window.matchMedia("(prefers-color-scheme: dark)").matches
      ? "night" : "day";
  }
  document.documentElement.setAttribute("data-theme", theme);


})();
