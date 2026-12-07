// Applied before the body is parsed, so a night theme never flashes a day frame first.
// The board's choice arrives in `board-theme.js` just before this. `localStorage` only
// covers a page opened without the board, such as the fixture from disk.
var THEME_CHOICES = ["system", "day", "night"];

/* The theme a choice paints: `system` follows the machine's appearance. */
function resolveTheme(choice) {
  if (choice === "day" || choice === "night") return choice;
  return window.matchMedia && window.matchMedia("(prefers-color-scheme: dark)").matches
    ? "night" : "day";
}

// `?theme=` holds the page on one theme, for a screenshot, until a theme is picked.
var THEME_PINNED = (function () {
  var param = new URLSearchParams(location.search).get("theme");
  return param === "night" || param === "day" ? param : null;
})();

var THEME_CHOICE = (function () {
  if (THEME_CHOICES.indexOf(window.BOARD_THEME) >= 0) return window.BOARD_THEME;
  var cached = null;
  // `localStorage` can throw (a `file://` page, private modes).
  try { cached = localStorage.getItem("board.theme"); } catch (e) {}
  return THEME_CHOICES.indexOf(cached) >= 0 ? cached : "system";
})();

document.documentElement.setAttribute("data-theme", THEME_PINNED || resolveTheme(THEME_CHOICE));
