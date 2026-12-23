"use strict";

// The dive: a stage that stays in place while the page scrolls, and a camera that moves through five
// levels of the app. Each level's screen lies inside a part of the screen above it, such as a pull
// request's inside its card, so zooming in on that part opens it.
//
// A camera is the part of a level that fills the stage's width: x, y and width in that level's own
// pixels. Level 0 is the wall of boards. It shares its pixels with level 1, the board at 0,0.

const LEVELS = ["Every repo", "One repo", "One pull request", "One session", "One line"];
const LETTER_WIDTHS = [125, 112, 94, 78, 62];

const TILES = [
  { board: "rocket", name: "mintkite/rocket", at: [0, 0] },
  { board: "pullman", name: "xdustinface/pullman", at: [-1560, 0], phone: [0, 1020] },
  { board: "pixel-garden", name: "you/pixel-garden", at: [-1560, 1020] },
  { board: "billing", name: "mintkite/billing", at: [0, 1020], phone: [-1560, 0] },
  { board: "birds", name: "tinwren/birds", at: [1560, -1380], phone: [1560, 0] },
  { board: "shop", name: "oatandrye/shop", at: [1560, -360], phone: [1560, 1020] },
  { board: "homelab", name: "you/homelab", at: [1560, 660], phone: [1560, 2040] },
  { board: "pixel-garden", name: "", at: [1560, 1680], phone: [1560, 3060] },
  { board: "birds-session", name: "", at: [-1560, 2040], phone: [0, 2040] },
  { board: "pullman", name: "", at: [0, 2040], phone: [0, 3060] },
];
const BRIGHT = ["rocket", "shop"]; // The boards with a day picture.

// Where the camera stops. It stays for `hold` and takes `move` to the next stop, both in hundredths of
// the window's height. `view` is its place on the screen, and `phone` the one in a narrow, upright window. `say`
// names the sentence below it. At a `door` the part that opens next is ringed.
const STOPS = [
  { level: 0, hold: 4, move: 92 },
  { level: 1, screen: "stage", view: [-70, -46, 1580], phone: [12, 98, 540], hold: 20, move: 40, say: "tasks" },
  { level: 1, screen: "category", view: [-70, -46, 1580], phone: [12, 98, 560], hold: 12, move: 40, say: "tasks", change: "cards" },
  { level: 1, screen: "opened", view: [-70, -46, 1580], phone: [12, 98, 540], hold: 16, move: 46, say: "tasks", change: "cards" },
  { level: 1, screen: "queue", view: [-44, 92, 1200], phone: [0, 176, 500], hold: 30, move: 50, say: "needs" },
  { level: 1, screen: "queue", view: [330, 92, 1200], phone: [474, 170, 500], hold: 26, move: 60, say: "pulls", door: true },
  { level: 2, screen: "review", view: [-70, -46, 1580], phone: [0, 44, 540], hold: 30, move: 44, say: "session" },
  { level: 2, screen: "conversation", view: [-50, 30, 1240], phone: [0, 116, 520], hold: 22, move: 44, say: "conversation" },
  { level: 2, screen: "diff", view: [220, 330, 1200], phone: [318, 300, 520], hold: 30, move: 46, say: "diff" },
  { level: 2, screen: "diff", view: [330, 40, 1200], phone: [960, 60, 500], hold: 26, move: 62, say: "task", door: true },
  { level: 3, screen: "terminal", view: [-70, -46, 1580], phone: [0, 44, 540], hold: 26, move: 50, say: "alive" },
  { level: 3, screen: "history", view: [-50, 20, 1240], phone: [20, 116, 520], hold: 28, move: 44, say: "views", change: "wipe" },
  { level: 3, screen: "history", view: [330, 30, 1200], phone: [806, 40, 570], hold: 24, move: 66, say: "links", door: true },
  { level: 4, screen: "file", view: [-70, -46, 1580], phone: [300, 160, 520], hold: 28, move: 46, say: "files" },
  { level: 4, screen: "line", view: [250, 330, 1180], phone: [318, 330, 470], hold: 34, move: 150, say: "line", spotlight: true },
  { level: 0, end: true, hold: 40, move: 0 },
];
let diveLength = 0;
for (const stop of STOPS) {
  stop.start = diveLength;
  diveLength += stop.hold + stop.move;
}

const calm = matchMedia("(prefers-reduced-motion: reduce)");
const narrow = matchMedia("(max-width: 899px) and (orientation: portrait)");
const clamp = value => Math.min(1, Math.max(0, value));
const between = (a, b, t) => a + (b - a) * t;
const ease = t => (t < 0.5 ? 4 * t ** 3 : 1 - (2 - 2 * t) ** 3 / 2);
// How far `value` has come from `a` to `b`, from 0 to 1.
const progress = (value, a, b) => clamp((value - a) / (b - a));

const dive = document.querySelector("#dive");
const stage = document.querySelector("#stage");
const wall = document.querySelector("#wall");
const ring = document.querySelector("#ring");
const hero = document.querySelector("#hero");
const ending = document.querySelector("#end");
const band = document.querySelector("#band");
const levelName = document.querySelector("#level");
const sentences = document.querySelectorAll("#says p");
const rail = document.querySelector("#rail");
const topBar = document.querySelector("#bar");

dive.style.height = `calc(${diveLength}svh + 100svh)`;

const tiles = TILES.map(({ name }) => {
  const tile = document.createElement("div");
  tile.className = "tile";
  tile.append(Object.assign(document.createElement("b"), { textContent: name }), Object.assign(new Image(), { alt: "" }));
  wall.append(tile);
  return tile;
});

const screens = {};
for (const { screen: name, level } of STOPS) {
  if (!name || screens[name]) continue;
  const screen = document.createElement("app-screen");
  screen.setAttribute("name", name);
  screen.className = "level";
  screen.level = level;
  ring.before(screen);
  screens[name] = screen;
}

function paintDive() {
  const { theme } = document.documentElement.dataset;
  tiles.forEach((tile, i) => {
    const { board } = TILES[i];
    tile.querySelector("img").src = `media/wall/${board}-${BRIGHT.includes(board) ? theme : "night"}.webp`;
  });
  // From the third level on, the page is dark in both themes.
  Object.values(screens).forEach(screen => screen.setAttribute("theme", screen.level > 2 ? "night" : theme));
}

// Where each level's screen lies in the one above it: x, y, width and height.
const doors = [null, [0, 0, SCREEN_WIDTH, SCREEN_HEIGHT]];
let stageWidth, shownHeight, home, end;
let closer = 1; // How much closer to the wall the first stop is. The page opens with a step back.
let step; // One hundredth of the window's height. A phone's moving toolbars leave it alone.

function measureScreens() {
  doors[2] = screens.queue.part('[data-pr-open="412"]');
  doors[3] = screens.diff.part("#pv-related .relrow");
  doors[4] = screens.history.part(".files");
  for (const name of ["stage", "category", "opened"]) {
    const screen = screens[name];
    screen.cards = new Map(screen.all(".wc[data-id]").map(node => {
      const [x, y] = screen.part(`.wc[data-id="${node.dataset.id}"]`);
      return [node.dataset.id, { node, x, y }];
    }));
    // The cards cross the edges of their columns.
    screen.all(".wcols, .wcol, .wcol .list").forEach(node => { node.style.overflow = "visible"; });
  }
}

function measureStage() {
  stageWidth = stage.clientWidth;
  // The wall is as tall as the window without a phone's toolbars.
  shownHeight = wall.offsetHeight - band.offsetHeight;
  step = dive.offsetHeight / (diveLength + 100);
  const places = TILES.map(({ at, phone }) => (narrow.matches && phone) || at);
  places.forEach(([x, y], i) => Object.assign(tiles[i].style, { left: `${x}px`, top: `${y}px` }));
  const highest = Math.min(...places.map(([, y]) => y)) - 58; // The top of that board's name.
  // The wall begins below the text and the top bar, with the text's left edge on that of a board.
  const camera = (text, gap) => {
    text.box = { left: text.offsetLeft, top: text.offsetTop };
    const width = narrow.matches ? 2300 : 4400;
    const unit = width / stageWidth;
    const x = narrow.matches ? -18 * unit : -1560 - text.box.left * unit;
    const top = Math.max(text.box.top + text.offsetHeight + gap, topBar.offsetHeight + 16 - highest / unit);
    return [x, -top * unit, width];
  };
  home = camera(hero, 56);
  end = camera(ending, 100);
}

const outward = ([x, y, width], level) => {
  const [left, top, wide] = doors[level];
  const scale = wide / SCREEN_WIDTH;
  return [left + x * scale, top + y * scale, width * scale];
};
const inward = ([x, y, width], level) => {
  const [left, top, wide] = doors[level];
  const scale = wide / SCREEN_WIDTH;
  return [(x - left) / scale, (y - top) / scale, width / scale];
};
function cameraAt(stop) {
  if (!stop.level) return stop.end ? end : [home[0], home[1] / closer, home[2] / closer];
  // Moved up where the screen would end before it reaches the text.
  const [x, y, width] = narrow.matches ? stop.phone : stop.view;
  const visible = (shownHeight * width) / stageWidth;
  return [x, Math.min(y, Math.max(narrow.matches ? 44 : -46, SCREEN_HEIGHT - visible)), width];
}

// The camera of every level at `t` between two stops. The width changes by a steady factor and the
// position follows it, so a zoom heads straight for its target.
function camerasAt(from, to, t) {
  const outer = Math.min(from.level, to.level);
  let a = cameraAt(from);
  let b = cameraAt(to);
  for (let level = from.level; level > outer; level--) a = outward(a, level);
  for (let level = to.level; level > outer; level--) b = outward(b, level);
  const width = a[2] * (b[2] / a[2]) ** t;
  const moved = Math.abs(a[2] / b[2] - 1) < 0.01 ? t : (a[2] - width) / (a[2] - b[2]);
  const cameras = [];
  cameras[outer] = [between(a[0], b[0], moved), between(a[1], b[1], moved), width];
  for (let level = outer; level > 0; level--) cameras[level - 1] = outward(cameras[level], level);
  for (let level = outer + 1; level < LEVELS.length; level++) cameras[level] = inward(cameras[level - 1], level);
  return cameras;
}

// How far each level has opened, from 0 as a part of the screen above to 1 at its first stop.
const openness = cameras => cameras.map(([, , width], level) => {
  if (!level) return 1;
  const first = STOPS.findIndex(stop => stop.level === level);
  const shut = doors[level][2] / cameraAt(STOPS[first - 1])[2];
  const open = SCREEN_WIDTH / cameraAt(STOPS[first])[2];
  return progress(Math.log(SCREEN_WIDTH / width), Math.log(shut), Math.log(open));
});

// Text on the wall zooms with it, and is gone once the camera has moved in.
function placeText(text, camera, [x, y, width], shown) {
  const zoom = camera[2] / width;
  const opacity = shown ? 1 - progress(zoom, 1.12, 1.9) : 0;
  const scale = stageWidth / width;
  const left = (camera[0] - x) * scale + text.box.left * (zoom - 1);
  const top = (camera[1] - y) * scale + text.box.top * (zoom - 1);
  Object.assign(text.style, {
    opacity, visibility: opacity ? "visible" : "hidden", transform: `translate(${left}px, ${top}px) scale(${zoom})`,
  });
}

// The screen a level shows: the last one the camera visited, or the first one to come.
function screenOf(level, index) {
  const visited = STOPS.slice(0, index + 1).findLast(stop => stop.level === level);
  return (visited || STOPS.find(stop => stop.level === level)).screen;
}

// Moves the task cards of one screen `t` of the way to their places on another.
function shiftCards(screen, other, t) {
  screen.cards?.forEach(({ node, x, y }, id) => {
    const goal = other.cards.get(id);
    node.style.transform = t && goal ? `translate(${(goal.x - x) * t}px, ${(goal.y - y) * t}px)` : "";
  });
}

function placeScreens(index, t, cameras, open) {
  const from = STOPS[index];
  const to = STOPS[index + 1] || from;
  const shown = new Map();
  for (let level = 1; level < LEVELS.length; level++) {
    const scale = stageWidth / cameras[level][2];
    const arrived = progress(open[level], ...(level > 1 ? [0.1, 0.38] : narrow.matches ? [0.11, 0.48] : [0.24, 0.59]));
    const opacity = arrived * (1 - progress(open[level + 1] || 0, 0.4, 0.74));
    if (!opacity) continue;
    // A level opens from the shape of its door to that of a whole screen.
    const [, , doorWidth, doorHeight] = doors[level];
    const tall = between((doorHeight / doorWidth) * SCREEN_WIDTH, SCREEN_HEIGHT, progress(open[level], 0.06, 0.8));
    const radius = Math.min(40, 14 / scale);
    const place = {
      opacity, zIndex: level * 2, borderRadius: `${radius}px`,
      transform: `translate(${-cameras[level][0] * scale}px, ${-cameras[level][1] * scale}px) scale(${scale})`,
      clipPath: tall < SCREEN_HEIGHT ? `inset(0 0 ${SCREEN_HEIGHT - tall}px 0 round ${radius}px)` : "none",
    };
    const change = from.level === level && to.level === level && from.screen !== to.screen ? progress(t, 0.12, 0.88) : 0;
    if (!change) {
      const screen = screens[screenOf(level, to.level === level && t > 0.5 ? index + 1 : index)];
      shiftCards(screen, screen, 0);
      shown.set(screen, place);
      continue;
    }
    const [old, next] = [screens[from.screen], screens[to.screen]];
    const wipe = to.change === "wipe";
    shown.set(old, place);
    shown.set(next, { ...place, zIndex: level * 2 + 1, opacity: wipe ? opacity : opacity * change,
      clipPath: wipe ? `inset(0 ${(1 - change) * 100}% 0 0)` : "none" });
    if (to.change === "cards") {
      shiftCards(old, next, ease(change));
      shiftCards(next, old, 1 - ease(change));
    }
  }
  // The screens around this stop stay laid out, so none is built in the middle of a move.
  const near = [index - 1, index + 1, index + 2].map(i => STOPS[i]?.screen);
  for (const [name, screen] of Object.entries(screens)) {
    screen.style.display = shown.has(screen) || near.includes(name) ? "block" : "none";
    Object.assign(screen.style, shown.get(screen) || { opacity: 0, zIndex: 0 });
  }
}

function placeRing(stop, share, cameras, open) {
  const opacity = stop.door ? clamp(share * 1.6 - 0.5) * (1 - progress(open[stop.level + 1], 0.1, 0.36)) : 0;
  ring.style.opacity = opacity;
  if (!opacity) return;
  const [x, y, width] = cameras[stop.level];
  const [left, top, wide, tall] = doors[stop.level + 1];
  const scale = stageWidth / width;
  const gap = 4;
  Object.assign(ring.style, {
    transform: `translate(${(left - x) * scale - gap}px, ${(top - y) * scale - gap}px)`,
    width: `${wide * scale + gap * 2}px`, height: `${tall * scale + gap * 2}px`,
  });
}

function dimLines(from, to, t) {
  const dim = from.spotlight ? 1 - progress(t, 0, 0.1) : to.spotlight ? progress(t, 0.55, 1) : 0;
  if (screens.line.dim === dim) return;
  screens.line.dim = dim;
  screens.line.all(".vl:not(.on)").forEach(node => { node.style.opacity = 1 - dim * 0.72; });
}

function speak(from, to, t, open) {
  const [stop, other] = t < 0.5 ? [from, to] : [to, from];
  const raised = progress(open[1], 0.5, 0.95);
  const fade = calm.matches ? 1 : progress(Math.abs(t - 0.5) * 2, 0.3, 0.85);
  band.style.transform = `translateY(${(1 - raised) * 101}%)`;
  rail.inert = raised < 0.5;
  topBar.classList.toggle("away", raised > 0.12);

  // The deeper the camera, the narrower the name and the darker the page.
  const depth = open[1] + open[2] + open[3] + open[4];
  const level = Math.min(3, Math.floor(depth));
  const share = depth - level;
  if (stop.level) levelName.textContent = `${LEVELS[stop.level]}.`;
  levelName.style.opacity = stop.level === other.level || !stop.level || !other.level ? 1 : fade;
  levelName.style.fontStretch = `${between(LETTER_WIDTHS[level], LETTER_WIDTHS[level + 1], share).toFixed(1)}%`;
  stage.style.backgroundColor = band.style.backgroundColor =
    `color-mix(in oklab, var(--depth-${level + 1}) ${(share * 100).toFixed(1)}%, var(--depth-${level}))`;
  stage.classList.toggle("deep", depth > 1.5);

  sentences.forEach(sentence => {
    const said = sentence.dataset.say === stop.say;
    sentence.style.opacity = !said ? 0 : stop.say === other.say || !other.level ? 1 : fade;
  });
  [...rail.children].forEach((button, i) => {
    if (i === Math.max(1, stop.level)) button.setAttribute("aria-current", "true"); else button.removeAttribute("aria-current");
  });
}

// Draws the dive at `position`, in hundredths of the window's height from its start.
function drawDive(position) {
  const index = STOPS.findLastIndex(stop => stop.start <= position);
  const from = STOPS[index];
  const to = STOPS[index + 1] || from;
  const way = clamp((position - from.start - from.hold) / (from.move || 1));
  const t = calm.matches ? Math.round(way) : ease(way);
  const cameras = camerasAt(from, to, t);
  const open = openness(cameras);
  const [x, y, width] = cameras[0];
  const scale = stageWidth / width;
  wall.style.opacity = 1 - progress(open[1], 0.55, 0.92);
  wall.style.visibility = open[1] < 0.92 ? "visible" : "hidden";
  wall.style.transform = `translate(${-x * scale}px, ${-y * scale}px) scale(${scale})`;
  placeText(hero, cameraAt(STOPS[0]), cameras[0], index < 2);
  placeText(ending, end, cameras[0], index > 2);
  placeScreens(index, t, cameras, open);
  placeRing(from, (position - from.start) / from.hold, cameras, open);
  dimLines(from, to, t);
  speak(from, to, t, open);
}

const scrolled = () => (scrollY - dive.offsetTop) / step;
let position = null; // Where the camera is. It follows the scroll position a little behind.
let frame = 0;
let frameAt = 0;
let resting = 0;

function follow(now) {
  const goal = Math.min(diveLength, Math.max(0, scrolled()));
  const passed = frameAt ? Math.min(60, now - frameAt) : 16;
  frame = 0;
  const before = position;
  position = position === null || calm.matches ? goal : goal + (position - goal) * Math.exp(-passed / 85);
  if (Math.abs(goal - position) < 0.03) position = goal;
  if (position !== before) {
    stage.classList.add("moving");
    clearTimeout(resting);
    resting = setTimeout(() => stage.classList.remove("moving"), 220);
    drawDive(position);
  }
  topBar.classList.toggle("solid", scrolled() > diveLength + 60);
  frameAt = position === goal ? 0 : now;
  if (frameAt) wake();
}
const wake = () => { frame ||= requestAnimationFrame(follow); };

function stepBack() {
  const began = performance.now();
  stage.classList.add("moving");
  requestAnimationFrame(function back(now) {
    const left = (1 - clamp((now - began) / 1500)) ** 3;
    closer = 1 + 0.75 * left;
    drawDive(position);
    if (left) requestAnimationFrame(back); else stage.classList.remove("moving");
  });
}

rail.addEventListener("click", event => {
  const level = [...rail.children].indexOf(event.target.closest("button"));
  if (level < 0) return;
  const stop = STOPS.find(found => found.level === level);
  const top = dive.offsetTop + (level && stop.start + stop.hold * 0.4) * step;
  scrollTo({ top, behavior: calm.matches ? "auto" : "smooth" });
});

paintDive();
addEventListener("themechange", paintDive);
const pictures = Promise.all(tiles.map(tile => tile.querySelector("img").decode().catch(() => {})));
const patience = new Promise(done => { setTimeout(done, 1500); });
Promise.all([...Object.values(screens).map(screen => screen.draw()), document.fonts.ready, Promise.race([pictures, patience])]).then(() => {
  measureScreens();
  measureStage();
  stage.classList.add("ready");
  addEventListener("scroll", wake, { passive: true });
  addEventListener("resize", () => {
    measureStage();
    drawDive(position);
    wake();
  });
  follow(performance.now());
  if (position < 3 && !calm.matches) stepBack();
}).catch(showText);
