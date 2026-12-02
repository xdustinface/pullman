// The theme, resolved and applied before the body is parsed. Doing this in the
// main script at the foot of the page would paint a day frame first and flip
// it, which is a flash of the wrong theme on every single load for anyone who
// works at night. Deliberately duplicated logic rather than shared: what it
// saves is exactly the parse-and-run of the rest of the page.
(function () {
  var stored = null;
  // `localStorage` throws rather than returning null in a few real cases (a
  // `file://` page in some browsers, private modes). A board that cannot
  // remember the theme still has to render.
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
