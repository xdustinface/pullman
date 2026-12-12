// Drives the page's `startsWindowDrag()`, loaded by load-page.js, against
// stand-in elements, so no browser is involved.
//
// The board's bars move the native window, but only where nothing else wants
// the press: a button, a picker or the accounts chip in the band must keep
// their own clicks, and a press outside the bars is the page's.
class Element {
  constructor(tag, classes, parent, top) {
    this.tag = tag; this.classes = classes || []; this.parent = parent || null; this.top = top || 0;
    this.firstElementChild = null;
    if (parent && !parent.firstElementChild) parent.firstElementChild = this;
  }
  getBoundingClientRect() { return { top: this.top }; }
  matches(sel) {
    return sel.split(",").map(s => s.trim()).some(s => {
      const [tag, cls] = s.startsWith(".") ? ["", s.slice(1)] : s.split(".");
      return (!tag || tag === this.tag) && (!cls || this.classes.includes(cls));
    });
  }
  closest(sel) {
    for (let el = this; el; el = el.parent) if (el.matches(sel)) return el;
    return null;
  }
}
let fails = 0;
function check(name, got, want) {
  if (got === want) { console.log("  ok  " + name); return; }
  fails++; console.log("  FAIL " + name + " — got " + got + ", want " + want);
}
const press = (target, extra) => Object.assign({ button: 0, detail: 1, target }, extra || {});

const deck = new Element("div", ["deck"]);
const band = new Element("div", ["band"], deck, 38);
const ident = new Element("div", ["ident"], band);
const title = new Element("b", [], ident);
const button = new Element("button", ["runnerbtn"], band);
const picker = new Element("select", ["rbtn"], band);
const accts = new Element("div", ["accts"], band);
const chip = new Element("span", ["acct-chip"], accts);
const card = new Element("div", ["card"], deck);
const runner = new Element("div", ["runner"]);
const runnerbar = new Element("div", ["runnerbar"], runner, 28);
const label = new Element("b", [], runnerbar);
const tabs = new Element("div", ["rtabs"], runnerbar);
const tab = new Element("button", ["rtab"], tabs);
const menu = new Element("details", ["pvmenu"], runnerbar);
const menuToggle = new Element("summary", ["rbtn"], menu);
const menuList = new Element("div", ["pvmenulist"], menu);

check("an empty stretch of the band moves the window", startsWindowDrag(press(band)), true);
check("and so does the board's name in it, as a title would", startsWindowDrag(press(title)), true);
check("a button in the band keeps its click", startsWindowDrag(press(button)), false);
check("a picker in the band keeps its click", startsWindowDrag(press(picker)), false);
check("the accounts chip keeps its click", startsWindowDrag(press(chip)), false);
check("the top bar of the runner and pull-request views moves the window", startsWindowDrag(press(label)), true);
check("a tab in that bar keeps its click", startsWindowDrag(press(tab)), false);
check("the Details menu's toggle in that bar keeps its click", startsWindowDrag(press(menuToggle)), false);
check("and so does the padding of its open list", startsWindowDrag(press(menuList)), false);
check("a press outside the bars is the page's own", startsWindowDrag(press(card)), false);
check("the strip above the band, where the title bar sits, moves the window",
  startsWindowDrag(press(deck, { clientY: 12 })), true);
check("and so does the strip above the runner's bar", startsWindowDrag(press(runner, { clientY: 12 })), true);
check("a gap in the deck below the band is the page's own", startsWindowDrag(press(deck, { clientY: 400 })), false);
check("a right press never drags", startsWindowDrag(press(band, { button: 2 })), false);
check("a double press is left to the page", startsWindowDrag(press(band, { detail: 2 })), false);

// The shell is asked through its window API, and a browser is never asked at all.
const calls = [];
check("a browser has nothing to drag", windowDragger(), null);
window.__TAURI__ = { window: { getCurrentWindow: () => ({ startDragging: () => calls.push(["tauri"]) }) } };
windowDragger()();
check("the Tauri shell starts the drag through its window API", JSON.stringify(calls.pop()), JSON.stringify(["tauri"]));
delete window.__TAURI__;

console.log(fails ? "\n" + fails + " failed" : "\nall window-drag checks passed");
process.exit(fails ? 1 : 0);
