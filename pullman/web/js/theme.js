// Applied before the body is parsed, so a night page never flashes a day frame first.
// The board's mode and palette arrive in `board-theme.js` just before this. `localStorage`
// only covers a page opened without the board, such as the fixture from disk.
var THEME_MODES = ["system", "day", "night"];

// The colour palettes, the default first. Each also has its blocks in `board.css`, where
// the board reads the ids from.
var PALETTES = [
  { id: "pullman", label: "Pullman" },
  { id: "nord", label: "Nord" },
  { id: "midnight", label: "Midnight" },
  { id: "graphite", label: "Graphite" },
  { id: "contrast", label: "High contrast" },
  { id: "heather", label: "Heather" },
  { id: "github", label: "GitHub" },
  { id: "cvd", label: "Colour-blind safe" },
  { id: "umber", label: "Umber" },
  { id: "lagoon", label: "Lagoon" },
];

/* The theme a mode paints: `system` follows the machine's appearance. */
function resolveTheme(mode) {
  if (mode === "day" || mode === "night") return mode;
  return window.matchMedia && window.matchMedia("(prefers-color-scheme: dark)").matches
    ? "night" : "day";
}

function knownPalette(id) {
  return PALETTES.some(function (p) { return p.id === id; });
}

// `?pin=` holds the page on day or night, for a screenshot, until a mode is picked. Not
// `?theme=`, which tabs opened under older versions still carry in their address.
var THEME_PINNED = (function () {
  var param = new URLSearchParams(location.search).get("pin");
  return param === "night" || param === "day" ? param : null;
})();

var THEME_MODE = "system";
var THEME_PALETTE = PALETTES[0].id;
(function () {
  var board = window.BOARD_THEME || {};
  var cached = {};
  // `localStorage` can throw (a `file://` page, private modes).
  try {
    cached = { mode: localStorage.getItem("board.theme"), palette: localStorage.getItem("board.palette") };
  } catch (e) {}
  if (THEME_MODES.indexOf(board.mode) >= 0) THEME_MODE = board.mode;
  else if (THEME_MODES.indexOf(cached.mode) >= 0) THEME_MODE = cached.mode;
  if (knownPalette(board.palette)) THEME_PALETTE = board.palette;
  else if (knownPalette(cached.palette)) THEME_PALETTE = cached.palette;
})();

document.documentElement.setAttribute("data-theme", THEME_PINNED || resolveTheme(THEME_MODE));
document.documentElement.setAttribute("data-palette", THEME_PALETTE);
