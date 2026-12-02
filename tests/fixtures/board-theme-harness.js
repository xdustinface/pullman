// Drives the page's `applyThemeTokens()`, loaded by load-page.js.
//
// The project's `[theme]` is set inline on the root element, so it wins over
// both palette blocks. That also means a token one theme sets stays in force
// after a flip unless it is taken off again, and the night page would keep the
// day ground.
let fails = 0;
function check(name, ok, got) {
  if (ok) { console.log("  ok  " + name); return; }
  fails++;
  console.log("  FAIL " + name + "\n      got: " + JSON.stringify(got));
}

const root = document.documentElement;
const style = root.style;
const project = {
  accent: { day: "#123456" },
  theme: {
    day: { ui: "Inter, sans-serif", bg: "#fafafa" },
    night: { ui: "Inter, sans-serif", ink: "#eeeeee" },
  },
};

root.setAttribute("data-theme", "day");
applyThemeTokens(project);
check("the day tokens and fonts are set over the stylesheet",
  style["--bg"] === "#fafafa" && style["--ui"] === "Inter, sans-serif", { ...style });
check("and so is the configured accent", style["--accent"] === "#123456", { ...style });

// A flip re-applies the project it was last given.
setTheme("night");
check("a flip to night sets night's own tokens", style["--ink"] === "#eeeeee", { ...style });
check("and takes off what only day set, accent included",
  !("--bg" in style) && !("--accent" in style), { ...style });
check("while a font set for both stays", style["--ui"] === "Inter, sans-serif", { ...style });

applyThemeTokens({});
check("a project with no theme leaves the stylesheet's own palette", Object.keys(style).length === 0,
  { ...style });

console.log(fails ? "\n" + fails + " failed" : "\nall theme checks passed");
process.exit(fails ? 1 : 0);
