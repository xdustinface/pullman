"use strict";

// ---------------------------------------------------------------------------
// The system bar: drawn only when one host serves every repo, each under `/b/<name>/`.
// The repos sit at its left and the machine at its right, the same in every window.
// ---------------------------------------------------------------------------

// The repo this page shows and where the host's routes start, or null on a board of its own.
// `?hosted=1` stands in for a host in the fixture, which has no path of its own.
const HOSTED = (() => {
  if (FIXTURE) return qs("hosted") === "1" ? { root: "/", name: "rocket" } : null;
  const [, root, name] = /^(.*\/)b\/([^/]+)\/$/.exec(location.pathname) || [];
  return name ? { root, name: decodeURIComponent(name) } : null;
})();
// A window that shows one repo, for another screen. It keeps the bar, with its repo pinned.
const PINNED = Boolean(HOSTED) && qs("window") === "pinned";
const POPPED_KEY = "pullman-popped";
// What a page leaves for the repo it opens next in the same window, read once.
const HANDOFF_KEY = "pullman-handoff";
// What each repo had open when its page was left in this window, read once by that repo's next page.
const VIEWS_KEY = "pullman-views";
// Set when a page reloads itself for a new version, read once by the page that follows.
const RELOADED_KEY = "pullman-reloaded";
const HOST_POLL_MS = 10000;
const START_POLL_MS = 1000;
const MACHINE_POLL_MS = 2000;
// As often as a board's snapshot reads them.
const ACCOUNTS_POLL_MS = 5000;
// While a sign-in waits, so the page shows its link and its end soon after the host has them.
const SIGN_IN_POLL_MS = 1000;
// The boards the host knows, as `/host/api/boards` lists them.
let HOST_BOARDS = [];
// The hidden repo with a tab for now, in every window, as `{ name, from }`, or null. `from` is
// the repo closing it goes back to.
let HOST_PEEK = null;
let SEGS_DRAWN = "";
// Each other running repo's last answers through the host: `{ state, workflow, tags }`.
const REPO_READS = new Map();
// Whether a round of reads of the other repos is still running.
let REPOS_READING = false;
// Each other repo's Needs you, each item with its row drawn while that repo's answers were in place.
let REPO_NEEDS = new Map();
// Each other repo's sessions at work, as rows drawn the same way.
let REPO_WORKING = new Map();
// The tab whose card shows, and the one whose card stays shut until the pointer leaves the tabs.
const TAB_CARD = { name: null, timer: 0, drawn: "", dismissed: null };

// The machine as the host reads it, or null while it reads none and the board's own is drawn.
let HOST_MACHINE = null;
// The last reading drawn, without its times, so an unchanged one only refreshes the ages.
let MACHINE_DRAWN = "";
// The accounts as the host reads them, or null while it reads none and the board's own are drawn.
let HOST_ACCOUNTS = null;
// The sign-in the page started under a host, as the host runs it, or null.
let HOST_SIGN_IN = null;
let ACCOUNTS_DRAWN = "";
let SIGN_IN_TIMER = null;

// The stopped repos the bar is starting, each opened once the host lists it running.
const STARTING = new Map();
// The stopped repos being popped out, each with the view its window opens on once the board runs.
const POPPING = new Map();

// Which repos Needs you lists, `this` or `all`. The pick lives in the page's address, so it lasts
// until the window closes. The desktop app reads it there when it shows another repo.
const addressNeedsScope = search => (new URLSearchParams(search).get("needs") === "all" ? "all" : "this");
let NEEDS_SCOPE = addressNeedsScope(location.search);

// The repos the desktop app has windows for, as it last said.
let SHELL_POPPED = new Set();

const repoUrl = (name, query = "") => `${HOSTED.root}b/${encodeURIComponent(name)}/${query}`;
const windowName = name => `pullman-${name}`;

// The main window behind a pinned one, or null when none can be reached. A pinned window can be
// opened from another, and two that opened each other have no main window behind them.
function mainWindow() {
  const seen = new Set();
  let win = window;
  do {
    seen.add(win);
    win = win.opener;
    if (!win || win.closed || seen.has(win)) return null;
  } while (showsPinned(win));
  return win;
}

function showsPinned(win) {
  try { return new URLSearchParams(win.location.search).get("window") === "pinned"; } catch { return false; /* it left this host */ }
}

function openPopup(name) {
  const main = PINNED ? mainWindow() : null;
  const win = window.open("", windowName(name), "popup");
  // The browser makes this page the opener even of a window that was already open.
  if (win && main) win.opener = main;
  return win;
}

// Whether the desktop app shows this page. The `shell` class only marks its macOS title bar.
function inDesktopApp() { return !!window.__TAURI__; }

// The desktop app's commands, when it shows this host. It opens each repo's window itself,
// since its windows share no storage and a page cannot reach another window there.
function shellWindows() {
  const tauri = window.__TAURI__;
  return HOSTED && tauri && tauri.core ? tauri.core : null;
}

async function readShellPopped() {
  try { SHELL_POPPED = new Set(await shellWindows().invoke("popped_repos")); } catch { /* kept */ }
}

// The repos open in windows of their own, as those windows recorded them.
function poppedRepos() {
  if (shellWindows()) return SHELL_POPPED;
  try { return new Set(JSON.parse(localStorage.getItem(POPPED_KEY) || "[]")); } catch { return new Set(); }
}

function notePopped(name, open) {
  const names = poppedRepos();
  if (open) names.add(name); else names.delete(name);
  localStorage.setItem(POPPED_KEY, JSON.stringify([...names]));
}

function returnToBoard() {
  if (PICK_IN_OPENER) cancelInOpener();
  cancelRepoSwitch(true);
  takeKeptView(true);
  // A view can still be waiting for its first snapshot or workflow, with
  // nothing on screen for showBoard to close yet.
  if (!STATE || !shownHash()) navigate("", []);
  if (STATE) showBoard();
}

// The desktop shell prepares a first visit beside the visible page. Wait until
// both the tabs and the board are drawn, including the first workflow answer.
let FIRST_WORKFLOW_SETTLED = false;
FIRST_WORKFLOW.then(() => { FIRST_WORKFLOW_SETTLED = true; });
let REPO_PAINT_STARTED = null, REPO_PAINTED = false;
function repoPageReady() {
  if (!HOST_BOARDS.length || !el("boot").hidden || !FIRST_WORKFLOW_SETTLED) return false;
  // Give WebKit a frame to paint the completed layout. An offscreen view can
  // suspend animation frames, so don't hold it there waiting for one.
  if (REPO_PAINT_STARTED === null) {
    REPO_PAINT_STARTED = performance.now();
    requestAnimationFrame(() => requestAnimationFrame(() => { REPO_PAINTED = true; }));
  }
  return REPO_PAINTED || performance.now() - REPO_PAINT_STARTED >= 120;
}

function startSysbar() {
  if (!FIXTURE) document.addEventListener("visibilitychange", pageShownOrHidden);
  if (!HOSTED) return;
  el("deck").classList.add("hosted");
  el("sysbar").hidden = false;
  if (el("boot").classList.contains("opening")) {
    el("deck").classList.add("starting");
    el("deck").hidden = false;
  }
  // A browser can restore the page just as it was when navigation began.
  window.addEventListener("pageshow", ev => { if (ev.persisted) { clearNavigation(false); cancelRepoSwitch(); } });
  // Settings are the machine's, so the gear sits at the end of the repo tabs, above every repo.
  el("sysbar").append(el("ident-meta"), el("link"), el("settingsbtn"));
  if (PINNED) {
    window.name = windowName(HOSTED.name);
    notePopped(HOSTED.name, true);
    window.addEventListener("pagehide", () => notePopped(HOSTED.name, false));
  }
  el("repo-segs").addEventListener("click", ev => {
    const pop = ev.target.closest("[data-pop]"), seg = ev.target.closest("[data-repo]");
    const pause = ev.target.closest("[data-pause]"), keep = ev.target.closest("[data-keep]"), close = ev.target.closest("[data-unpeek]");
    if (pause) changePause(pause);
    else if (keep) showOnBar(keep.dataset.keep, true);
    else if (close) closePeek(close.dataset.unpeek);
    else if (ev.target.closest(".pause-wait, .paused-mark")) return;
    else if (pop) popOut(pop.dataset.pop);
    else if (seg) { dismissTabCard(seg.dataset.repo); openRepo(seg.dataset.repo); }
    else if (ev.target.closest("[aria-current]")) returnToBoard();
  });
  el("repo-segs").addEventListener("keydown", ev => {
    if (!["Enter", " "].includes(ev.key) || !ev.target.matches("span.seg")) return;
    ev.preventDefault();
    ev.target.click();
  });
  watchTabCard();
  mountTabOrder();
  el("repos-btn").addEventListener("click", () => (el("repo-menu").hidden ? openRepoMenu() : closeRepoMenu()));
  el("repo-menu").addEventListener("click", ev => {
    const pin = ev.target.closest("[data-repo-shown]"), row = ev.target.closest("[data-repo-open]");
    if (pin) showOnBar(pin.dataset.repoShown, pin.getAttribute("aria-pressed") !== "true");
    else if (row) { closeRepoMenu(); openFromList(row.dataset.repoOpen); }
  });
  // By the path, since a pin's own click can have redrawn it by now.
  document.addEventListener("click", ev => { if (!ev.composedPath().some(n => n.id === "repos-btn" || n.id === "repo-menu")) closeRepoMenu(); });
  // ⌘1 to ⌘9 do what a click on the tab does, in the bar's order and from any view.
  document.addEventListener("keydown", ev => {
    const at = REPO_KEYS.findIndex(id => shortcutIs(id, ev));
    const board = barOrder().filter(b => !openForNow(b))[at];
    if (at < 0 || !board) return;
    ev.preventDefault();
    // Over the New task dialog they pick its tabs, which carry the same keys.
    if (!el("compose").hidden) { if (composeTabs().some(t => t.board === board)) todoAction("repo", board.name); return; }
    if (board.name === HOSTED.name) returnToBoard(); else openRepo(board.name);
  });
  if (shellWindows()) window.addEventListener("focus", () => readShellPopped().then(drawSysbar));
  el("needs-scope").hidden = false;
  el("needs-scope").addEventListener("click", ev => {
    const pick = ev.target.closest("[data-needs-scope]");
    if (pick) setNeedsScope(pick.dataset.needsScope);
  });
  // Another repo's ask opens that repo, on the view that asks. One to ask again first opens later.
  for (const list of [el("b-needs"), el("tabcard")]) {
    list.addEventListener("click", ev => {
      const row = ev.target.closest("[data-other-repo]");
      if (row && !row.dataset.reask) openRepo(row.dataset.otherRepo, row.dataset.otherView);
    });
  }
  drawSysbar();
  readBoards();
  if (FIXTURE) return;
  setInterval(readBoards, HOST_POLL_MS);
  readMachine();
  setInterval(readMachine, MACHINE_POLL_MS);
  readAccounts();
  setInterval(readAccounts, ACCOUNTS_POLL_MS);
}

/* Runs when the page leaves the screen or comes back. The app hides the pages of the repos
   not on screen. A hidden page under a host holds no session stream, and one shown again is
   never stale. */
function pageShownOrHidden() {
  refreshDevices();
  if (!HOSTED) return;
  // The app hides this page under the pointer, which then never leaves the tab.
  if (document.hidden) { hideTabCard(); TAB_CARD.dismissed = null; pauseSessionStream(); return; }
  resumeSessionStream();
  poll();
  readBoards();
  readMachine();
  readAccounts();
}

/* Reads the machine from the host, which reads it once for every repo. Only a page on screen
   reads it, since the app keeps every repo's page loaded. */
async function readMachine() {
  if (document.hidden) return;
  try {
    const res = await fetchWithin(`${HOSTED.root}host/api/machine`, { cache: "no-store" }, POLL_TIMEOUT_MS);
    if (!res.ok) return;
    HOST_MACHINE = (await res.json()).machine || null;
  } catch { return; }
  if (!STATE) return;
  const drawn = JSON.stringify(HOST_MACHINE, (key, value) => (key === "ts" ? undefined : value));
  if (drawn === MACHINE_DRAWN) { refreshStamps(); return; }
  // Drawn again on the next reading when a selection holds it back now.
  if (selectionLive()) return;
  MACHINE_DRAWN = drawn;
  renderMachine();
}

/* Reads the accounts from the host, which checks them once for every repo. A read starts the
   checks that are due, so only a page on screen reads them. */
async function readAccounts() {
  if (document.hidden) return;
  try {
    const res = await fetchWithin(`${HOSTED.root}host/api/accounts`, { cache: "no-store" }, POLL_TIMEOUT_MS);
    if (!res.ok) return;
    const read = await res.json();
    HOST_ACCOUNTS = read.accounts || null;
    HOST_SIGN_IN = read.sign_in || null;
  } catch { return; }
  clearTimeout(SIGN_IN_TIMER);
  if (HOST_SIGN_IN && HOST_SIGN_IN.step === "waiting") SIGN_IN_TIMER = setTimeout(readAccounts, SIGN_IN_POLL_MS);
  if (!STATE) return;
  const drawn = JSON.stringify([HOST_ACCOUNTS, HOST_SIGN_IN], (key, value) => (key === "ts" ? undefined : value));
  if (drawn === ACCOUNTS_DRAWN || selectionLive()) return;
  ACCOUNTS_DRAWN = drawn;
  renderAccounts();
  renderSettings();
}

/* Whether this page follows one that reloaded itself for a new version. Says so once. */
function reloadedItself() {
  try {
    const was = sessionStorage.getItem(RELOADED_KEY) !== null;
    sessionStorage.removeItem(RELOADED_KEY);
    return was;
  } catch { return false; } // storage may be blocked
}

/* A hidden page reads the host's list only for its first tabs or while a repo it started comes up.
   Only a visible page polls other boards. */
async function readBoards() {
  if (document.hidden && !STARTING.size && (HOST_BOARDS.length || !window.__pullmanPrepareRepo)) return;
  if (FIXTURE) {
    HOST_BOARDS = FIXTURE_STATE ? FIXTURE_STATE.host_boards : [];
  } else {
    try {
      const res = await fetchWithin(`${HOSTED.root}host/api/boards`, { cache: "no-store" }, POLL_TIMEOUT_MS);
      if (!res.ok) return;
      const read = await res.json(), first = !HOST_BOARDS.length;
      HOST_BOARDS = read.boards || [];
      HOST_PEEK = read.peek || null;
      // A hidden repo opened by its address. A page that reloaded itself must not bring its closed
      // tab back.
      const here = first && !reloadedItself() && !PINNED && HOST_BOARDS.find(b => b.name === HOSTED.name);
      if (here && here.hidden && HOST_PEEK?.name !== here.name) setPeek({ name: here.name, from: null });
    } catch { return; }
  }
  if (PAUSE_READY && pauseTargets().some(name => !PAUSES.has(name))) readPauses();
  // Let a first visit use the other tabs without waiting on every repo's snapshot.
  if (el("boot").classList.contains("opening")) drawSysbar();
  if (!STATE && el("deck").classList.contains("starting")) {
    const here = HOST_BOARDS.find(b => b.name === HOSTED.name);
    const label = el("boot").querySelector("p");
    const slug = here && repoSlug(here);
    if (slug && label) label.textContent = `Opening ${slug}`;
  }
  if (document.hidden) return;
  // A repo off the bar is not read at all, so its asks leave Needs you and the counts with it.
  const others = barOrder().filter(b => b.running && b.name !== HOSTED.name).map(b => b.name);
  for (const name of REPO_READS.keys()) if (!others.includes(name)) REPO_READS.delete(name);
  if (FIXTURE) {
    for (const [name, read] of Object.entries((FIXTURE_STATE && FIXTURE_STATE.host_repos) || {})) {
      if (others.includes(name)) REPO_READS.set(name, read);
    }
  } else if (!REPOS_READING) {
    // One repo at a time, and no round over one still running, so a slow board never stacks
    // reads on the page's own connections. The host's list above stays fresh every round.
    REPOS_READING = true;
    try {
      for (const name of others) await readRepo(name);
    } finally {
      REPOS_READING = false;
    }
  }
  takeRepoNeeds();
  if (shellWindows()) await readShellPopped();
  drawSysbar();
  if (STATE) { renderMergeQueue(); renderSettings(); }
}

/* Reads another repo's snapshot and workflow through the host, each answered 304 while unchanged. */
async function readRepo(name) {
  const read = REPO_READS.get(name) || { tags: {} };
  try {
    for (const part of ["state", "workflow"]) {
      const headers = read.tags[part] ? { "If-None-Match": read.tags[part] } : {};
      const query = part === "state" ? stateQuery() : "";
      const res = await fetchWithin(repoUrl(name, `api/${part}${query}`), { headers, cache: "no-store" }, POLL_TIMEOUT_MS);
      if (res.status === 304) continue;
      if (!res.ok) return;
      read[part] = await res.json();
      read.tags[part] = res.headers.get("ETag");
      if (part === "state") read.at = Date.now() / 1000;
    }
  } catch { return; }
  if (!read.state || !read.workflow) return;
  REPO_READS.set(name, read);
  return read;
}

/* Works out what goes on in each other repo from its last answers. It waits for this page's own
   snapshot, whose clock the ages are drawn by. */
function takeRepoNeeds() {
  if (!STATE) return;
  const reads = [...REPO_READS].map(([name, read]) => [name, goingOnIn(name, read)]);
  REPO_NEEDS = new Map(reads.map(([name, { items }]) => [name, items]));
  REPO_WORKING = new Map(reads.map(([name, { working }]) => [name, working]));
}

/* What goes on in the repo whose answers are in place: its Needs you items, and a row for each
   task session and each pull request's review at work. `repo` names another repo, whose rows
   open it there. */
function goingOn(repo) {
  const open = (STATE.pulls || []).filter(p => !p.state || p.state === "OPEN");
  const todos = STATE.todos || [];
  const items = needItems(open, todos, coordItems()).map(i => (repo ? { ...i, repo, html: needRow({ ...i, repo }) } : i));
  const working = [
    ...todos.filter(todo => workState(todo).tone === "run")
      .map(todo => ({ todo, need: { kind: "working", ask: workFacts(todo).said || "" } })),
    ...open.filter(pr => reviewStep(pr).tone === "run")
      .map(pr => ({ pr, need: { kind: "working", ask: reviewStep(pr).detail, session: "converge" } })),
  ].map(i => needRow({ ...i, repo }));
  return { items, working };
}

/* What goes on in another repo, worked out and drawn by the same code as this repo's, with that
   repo's answers in place of this one's until it returns. Nothing in it waits, so no poll can
   land while they are swapped. */
function goingOnIn(name, { state, workflow }) {
  const kept = [STATE, WFLOW, WORK_ATTENTION, WORK_ERRORS, WORK_LOST, WORK_FOLDED, WORK_WAITS, WORK_CARDS,
    WORK_CHOOSING, WORK_BACKGROUND, WF_BUSY, FOLD_HOSTS, ENDING_WORK, COORD_ANSWERED];
  try {
    // The ages keep this page's clock, since the other repo's snapshot can be older or lack one.
    STATE = { ...state, now: kept[0].now };
    takeWorkflow(workflow);
    // Every card of the repo counts as drawn, since its own page is not here to say which are.
    FOLD_HOSTS = new Set((state.pulls || []).map(p => String(p.number)));
    ENDING_WORK = new Map();
    COORD_ANSWERED = new Map();
    return goingOn(name);
  } finally {
    [STATE, WFLOW, WORK_ATTENTION, WORK_ERRORS, WORK_LOST, WORK_FOLDED, WORK_WAITS, WORK_CARDS,
      WORK_CHOOSING, WORK_BACKGROUND, WF_BUSY, FOLD_HOSTS, ENDING_WORK, COORD_ANSWERED] = kept;
  }
}

/* Whether Needs you lists every repo's asks, rather than only this repo's. */
const needsShowsAll = () => Boolean(HOSTED) && NEEDS_SCOPE === "all";

/* The other repos' asks for this page's Needs you. With only this repo listed, the bar still
   counts the others. */
function otherRepoNeeds() {
  return needsShowsAll() ? [...REPO_NEEDS.values()].flat() : [];
}

function setNeedsScope(scope) {
  if (scope === NEEDS_SCOPE) return;
  NEEDS_SCOPE = scope;
  const url = new URL(location.href);
  if (scope === "all") url.searchParams.set("needs", scope); else url.searchParams.delete("needs");
  history.replaceState(history.state, "", url);
  drawNeedsScope();
  renderMergeQueue();
}

function drawNeedsScope() {
  const pick = (scope, label, title) => `<button role="radio" data-needs-scope="${scope}" title="${esc(title)}"`
    + ` aria-checked="${NEEDS_SCOPE === scope}">${esc(label)}</button>`;
  const html = pick("this", repoText(HOSTED), `Only what ${repoLabel(HOSTED.name)} asks`)
    + pick("all", "All repos", "What every repo asks, a section per repo");
  if (el("needs-scope").innerHTML !== html) el("needs-scope").innerHTML = html;
}

/* Needs you with every repo's asks, a section per repo: this one first, then the others by their
   longest wait. Inside a section the asks keep their groups by kind. */
function needsByRepo(items) {
  const byRepo = new Map([[HOSTED.name, []]]);
  for (const item of items) {
    const name = item.repo || HOSTED.name;
    if (!byRepo.has(name)) byRepo.set(name, []);
    byRepo.get(name).push(item);
  }
  const longest = list => Math.min(...list.map(i => i.need.since || Infinity));
  const [own, ...others] = byRepo;
  others.sort((a, b) => (longest(a[1]) - longest(b[1])) || 0);
  const sections = [own, ...others].filter(([, list]) => list.length);
  if (!sections.length) return needsColumn([]);
  return sections.map(([name, list]) => `<section class="nyrepo"><h4><span class="dot" ${repoPaint(name)}></span>${esc(repoLabel(name))}`
    + `${name === HOSTED.name ? `<span class="here">this repo</span>` : ""}<span class="c">${list.length}</span></h4>`
    + `${needsColumn(list)}</section>`).join("");
}

/* The palette and colours repo `name` paints its own page in, or null for the repo on screen. */
function repoScheme(name) {
  if (name === HOSTED.name) return null;
  const state = (REPO_READS.get(name) || {}).state || {};
  const { palette, personal } = state.settings || {};
  const tokens = projectTokens(state.project);
  // Without the fallback `personalValues` would read the layers of the repo on screen.
  const custom = personalValues("repo", personal || { all: {}, repo: {} })[`accent_${shownTheme()}`];
  if (custom) tokens.accent = custom;
  return { palette: knownPalette(palette) ? palette : PALETTES[0].id, tokens };
}

const tokenStyle = tokens => Object.entries(tokens).map(([name, value]) => `--${name}: ${value}`).join("; ");

/* The attributes that paint an element in repo `name`'s colours. */
function repoPaint(name) {
  const scheme = repoScheme(name);
  return scheme ? `data-palette="${esc(scheme.palette)}" style="${esc(tokenStyle(scheme.tokens))}"` : "";
}

/* Paints `node` in repo `name`'s colours, or back in the page's own. */
function paintAsRepo(node, name) {
  const scheme = name && repoScheme(name);
  if (!scheme) { node.removeAttribute("data-palette"); node.removeAttribute("style"); return; }
  node.setAttribute("data-palette", scheme.palette);
  node.setAttribute("style", tokenStyle(scheme.tokens));
}

/* Repo `name`'s Needs you items and the rows of its sessions at work. */
function repoGoingOn(name) {
  if (name === HOSTED.name) return STATE ? goingOn("") : { items: [], working: [] };
  return { items: REPO_NEEDS.get(name) || [], working: REPO_WORKING.get(name) || [] };
}

/* How many asks wait in `name`, whether any of them stopped a session, and how many sessions work. */
function needCount(name) {
  const { items, working } = repoGoingOn(name);
  return { n: items.length, stopped: items.some(i => i.need.kind !== "merge"), working: working.length };
}

/* Every repo the host knows, with the one on screen even before the host's list names it. */
function knownRepos() {
  return HOST_BOARDS.some(b => b.name === HOSTED.name) ? HOST_BOARDS : [{ name: HOSTED.name, running: true }, ...HOST_BOARDS];
}

/* Whether a repo on the bar has its tab only for now. A window of its own shows its repo for good. */
const openForNow = board => Boolean(board.hidden) && !(PINNED && board.name === HOSTED.name);

/* The repos on the bar, in the order their tabs and their ⌘ digits follow, with the one open for
   now last. A hidden repo on screen counts as open for now. */
function barOrder() {
  const boards = knownRepos().filter(b => !b.hidden || b.name === HOSTED.name || (HOST_PEEK && b.name === HOST_PEEK.name));
  const first = b => (PINNED && b.name === HOSTED.name ? -1 : openForNow(b) ? 1 : 0);
  return boards.sort((a, b) => first(a) - first(b));
}

/* Whether another of `boards` has the same `org/repo`, so only their own names tell them apart. */
const sharesRepo = (board, boards) => boards.filter(b => (repoSlug(b) || b.name) === (repoSlug(board) || board.name)).length > 1;

/* The board's own name where another board has the same repo. */
const ownName = board => (sharesRepo(board, knownRepos()) ? `<span class="xst">${esc(board.name)}</span>` : "");

/* The repos on the bar as tabs, each with the shortcut that shows it, which one open for now has
   none of. Two boards of one repo get their board's name too (`clash`), so the two can be told apart. */
function repoTabs() {
  const ordered = barOrder();
  return ordered.map((board, i) => ({ board, key: openForNow(board) ? undefined : REPO_KEYS[i], clash: sharesRepo(board, ordered) }));
}

/* Puts repo `name`'s tab right before or after `beside`'s, in every window. */
async function moveTab(name, beside, after) {
  const order = knownRepos().map(b => b.name).filter(n => n !== name);
  order.splice(order.indexOf(beside) + (after ? 1 : 0), 0, name);
  HOST_BOARDS.sort((a, b) => order.indexOf(a.name) - order.indexOf(b.name));
  drawSysbar();
  if (!FIXTURE) await postJson(`${HOSTED.root}host/api/order`, { order }, "the tabs could not be moved", true);
  await readBoards();
}

/* Lets the tabs be dragged into another order, or moved with ⌥← and ⌥→ while one has the
   focus. A pinned window's own tab stays first, so it takes no part. */
function mountTabOrder() {
  const segs = el("repo-segs"), movable = ".seg[draggable]";
  mountSort(segs, movable, seg => seg.dataset.tab, moveTab, true);
  segs.addEventListener("dragstart", hideTabCard);
  segs.addEventListener("dragend", drawSysbar);
  segs.addEventListener("keydown", ev => {
    const step = { ArrowLeft: -1, ArrowRight: 1 }[ev.key];
    if (!step || !ev.altKey || !ev.target.matches(movable)) return;
    ev.preventDefault();
    const name = ev.target.dataset.tab, tabs = [...segs.children].filter(t => t.matches(movable));
    const beside = tabs[tabs.indexOf(ev.target) + step];
    if (!beside) return;
    dismissTabCard(name);
    moveTab(name, beside.dataset.tab, step > 0);
    const moved = [...segs.children].find(t => t.dataset.tab === name);
    if (moved) moved.focus();
  });
}

/* The button in `box` with every `data-` value of `wanted`. */
const buttonLike = (box, wanted) => [...box.querySelectorAll("button")]
  .find(b => Object.keys(wanted).every(k => b.dataset[k] === wanted[k]));

/* Draws the tabs, and gives the focus back to the control that had it, or to its tab once that
   control is gone. */
function writeTabs(html) {
  const segs = el("repo-segs"), had = document.activeElement, { dismissed } = TAB_CARD;
  const tab = segs.contains(had) ? [...segs.children].find(t => t.contains(had)) : null;
  segs.innerHTML = SEGS_DRAWN = html;
  // The open repo's tab is the one without `data-repo`.
  const now = tab && [...segs.children].find(t => t.dataset.repo === tab.dataset.repo);
  if (!now) return;
  const same = had !== tab && buttonLike(now, had.dataset);
  // Losing and taking the focus both forget a dismissed card, which would open it again.
  TAB_CARD.dismissed = dismissed;
  (same || now).focus({ preventScroll: true });
  TAB_CARD.dismissed = dismissed;
}

/* Draws the open repo menu again, and keeps the focus on the same repo's button when its row
   moves. Without that button the focus goes to the one that opens the menu. */
function redrawRepoMenu() {
  const menu = el("repo-menu"), had = document.activeElement;
  // A copy, because the patch can turn the focused button into another repo's.
  const wanted = menu.contains(had) ? { ...had.dataset } : null;
  patchHTML(menu, repoMenuHTML());
  if (wanted) (buttonLike(menu, wanted) || el("repos-btn")).focus({ preventScroll: true });
}

function drawSysbar() {
  // A redraw would take the tab away from under the pointer that drags it.
  if (SORTING && SORTING.box === el("repo-segs")) return;
  const tabs = repoTabs();
  const hidden = knownRepos().length - tabs.length;
  el("repos-hidden").textContent = hidden ? `+${hidden}` : "";
  el("repos-hidden").hidden = !hidden;
  el("repos-btn").title = `Open a repo${hidden ? ` (${hidden} not on the bar)` : ""}`;
  if (!el("repo-menu").hidden) redrawRepoMenu();
  drawNeedsScope();
  const popped = poppedRepos();
  const html = tabs.map(tab => segment(tab, popped)).join("");
  // Drawn on every poll, so a button under the pointer is only replaced when it changed.
  if (html !== SEGS_DRAWN) writeTabs(html);
  drawTabCard();
}

/* A repo's `org/repo` on GitHub, as its own board reports it, or as the host read it from the
   board's lock while that board has not answered, such as when it is stopped. "" for a board
   without one. */
function repoSlug(board) {
  const state = board.name === HOSTED.name ? STATE : (REPO_READS.get(board.name) || {}).state;
  const repo = String((state && state.project && state.project.repo) || board.repo || "");
  return repo.includes("/") ? repo : "";
}

/* A repo's name as `org/repo` with the org quiet, or its board's name while it has no repo. */
function repoIdent(board, { reserveBold = false } = {}) {
  const [org, repo] = repoSlug(board) ? repoSlug(board).split("/") : ["", board.name];
  const name = esc(repo);
  const measure = reserveBold ? ` data-name="${name}"` : "";
  return `${org ? `<span class="org">${esc(org)}/</span>` : ""}<span class="nm"${measure}>${name}</span>`;
}

/* A repo's short name: the repo half of its `org/repo`, else its board's name. */
const repoText = board => (repoSlug(board) ? repoSlug(board).split("/")[1] : board.name);

/* A repo's short name, or its `org/repo` where another tab shares that name. */
function repoLabel(name) {
  const text = repoText({ name });
  const shared = barOrder().filter(b => repoText(b) === text).length > 1;
  return (shared && repoSlug({ name })) || text;
}

const OWN_WINDOW_SVG = `<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.3" aria-hidden="true"><rect
  x="1.5" y="4.5" width="10" height="10" rx="1.5"/><path d="M5 2.5V2.2c0-.4.3-.7.7-.7h8.1c.4 0 .7.3.7.7v8.1c0 .4-.3.7-.7.7h-.3"/></svg>`;

/* What a tab says about its repo wherever it is drawn: its `org/repo`, and the key that shows it. */
const tabName = ({ board, clash }, options) => `<span class="id">${repoIdent(board, options)}</span>${clash ? `<span class="sw">${esc(board.name)}</span>` : ""}`;
function tabKey({ key }) {
  const cap = key ? keyLabel(bindingOf(key)) : "";
  return cap ? `<span class="kcap" aria-hidden="true">${esc(cap)}</span>` : "";
}

/* The dot of a repo with `n` sessions at work. A paused repo has none. */
function workingDot(name, n) {
  const held = PAUSES.get(name);
  return n && (!held?.phase || held.phase === "running")
    ? `<span class="sdot run" title="${n} session${n === 1 ? "" : "s"} at work"><i></i></span>` : "";
}

/* One repo's tab on one line: a dot while a session works in it, its `org/repo`, how much waits
   for you in it, its state in a word where it has one, and the key that shows it. The open tab goes back to the
   board, and also holds the button for a window of its own. */
function segment(tab, popped) {
  const { board } = tab;
  const forNow = openForNow(board);
  const name = esc(board.name);
  const here = board.name === HOSTED.name;
  const starting = STARTING.has(board.name);
  const { n, stopped: asks, working } = needCount(board.name);
  const pause = board.running ? pauseButton(board.name) : "";
  const count = n ? `<span class="c ${asks ? "warn" : "ok"}">${n}</span>` : "";
  const label = workingDot(board.name, working) + tabName(tab), kbd = tabKey(tab);
  const drag = forNow ? ` title="Open for now. It is not kept on the bar."` : here && PINNED ? "" : ` draggable="true" data-tab="${name}"`;
  const keep = forNow ? pinAndClose(board) : "";
  if (here) {
    return `<span class="seg${PINNED ? " pinned" : ""}${forNow ? " fornow" : ""}" role="tab" tabindex="0" aria-selected="true" aria-current="page"${drag}>`
      + `${label}${count}${PINNED ? `<span class="this">this window</span>` : ""}${kbd}`
      + `${PINNED ? "" : `<button class="pop" data-pop="${name}" aria-label="Open in its own window"`
        + ` title="Open this repo in a window of its own, for another screen">${OWN_WINDOW_SVG}</button>`}${pause}${keep}</span>`;
  }
  const away = !PINNED && popped.has(board.name);
  const tag = pause || keep ? "span" : "button";
  return `<${tag} class="seg${PINNED ? " other" : ""}${board.running ? "" : " stopped"}${forNow ? " fornow" : ""}" role="tab" aria-selected="false"`
    + (tag === "span" ? ' tabindex="0"' : "")
    + ` data-repo="${name}" aria-controls="tabcard"${drag}${starting ? ` aria-busy="true"` : ""}>`
    + `${label}${count}${starting ? `<span class="sw">starting…</span>` : !board.running ? `<span class="sw">stopped</span>` : ""}`
    + `${away ? `<span class="away" aria-hidden="true">⧉</span>` : ""}${kbd}${pause}${keep}</${tag}>`;
}

const BAR_ICON = d => `<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="${d}"/></svg>`;
const PIN_SVG = BAR_ICON("M5.5 2h5M6.2 2v4.2L4 8.8v.7h8v-.7L9.8 6.2V2M8 9.5V14");
const CLOSE_SVG = BAR_ICON("M4.5 4.5l7 7M11.5 4.5l-7 7");

/* The two ways out of a tab that is open for now. The last repo left on screen has nowhere to go
   back to, so it cannot be closed. */
function pinAndClose(board) {
  const name = esc(board.name), stuck = board.name === HOSTED.name && !peekBack(board.name);
  return `<button class="tb" data-keep="${name}" aria-label="Keep on the bar" title="Keep on the bar">${PIN_SVG}</button>`
    + (stuck ? "" : `<button class="tb" data-unpeek="${name}" aria-label="Close this tab" title="Close this tab">${CLOSE_SVG}</button>`);
}

/* The card under another repo's tab: what waits for you there, as Needs you lists it, and its
   sessions at work. The open repo has no card, since its page shows the same. */
function tabCardHTML(board) {
  const away = !PINNED && poppedRepos().has(board.name);
  const head = `<div class="top"><b>${repoIdent(board)}</b><button class="rbtn tiny" data-pop="${esc(board.name)}">`
    + `${away ? "Bring its window forward" : "Open in its own window"}</button></div>`;
  const line = words => `${head}<p>${words}</p>`;
  if (STARTING.has(board.name)) return line("Starting its board…");
  if (!board.running) return line("Not running. Opening it starts its board.");
  if (!REPO_NEEDS.has(board.name)) return line("Its board has not answered yet.");
  const { items, working } = repoGoingOn(board.name);
  if (!items.length && !working.length) return line("Nothing is going on. No session works and nothing waits for you.");
  return head + (items.length ? needsColumn(items) : "")
    + (working.length ? `<section class="nygrp"><h4><span class="sdot run"><i></i></span>Working<span class="c">${working.length}</span></h4>`
      + `<div class="nyrows">${working.join("")}</div></section>` : "");
}

/* Draws the card of the tab it is open on again, where it changed, and shuts it once that tab
   is gone or became the open one. */
function drawTabCard() {
  if (!TAB_CARD.name) return;
  const board = barOrder().find(b => b.name === TAB_CARD.name);
  if (!board || board.name === HOSTED.name) { hideTabCard(); return; }
  const html = tabCardHTML(board);
  if (html !== TAB_CARD.drawn) el("tabcard").innerHTML = TAB_CARD.drawn = html;
}

function tabOf(name) {
  return [...el("repo-segs").children].find(seg => seg.dataset.repo === name);
}

function showTabCard(name) {
  const tab = tabOf(name);
  if (!tab || name === TAB_CARD.dismissed) return;
  clearTimeout(TAB_CARD.timer);
  Object.assign(TAB_CARD, { name, drawn: "" });
  drawTabCard();
  if (!TAB_CARD.name) return;
  el("tabcard").hidden = false;
  placeMenu(el("tabcard"), tab);
  for (const seg of el("repo-segs").children) seg.setAttribute("aria-expanded", String(seg === tab));
}

function hideTabCard() {
  clearTimeout(TAB_CARD.timer);
  if (!TAB_CARD.name) return;
  const tab = tabOf(TAB_CARD.name);
  if (tab) tab.setAttribute("aria-expanded", "false");
  TAB_CARD.name = null;
  el("tabcard").hidden = true;
}

/* Shuts the card and keeps the card of tab `name` shut until the pointer leaves the tabs or the
   focus moves to another tab or out of the tabs and the card. */
function dismissTabCard(name) {
  hideTabCard();
  TAB_CARD.dismissed = name;
}

/* Escape shuts the card and hands the focus back to its tab. Returns whether it did. */
function tabCardEscape() {
  const name = TAB_CARD.name, tab = name && tabOf(name);
  if (!name) return false;
  dismissTabCard(name);
  if (tab && el("tabcard").contains(document.activeElement)) tab.focus();
  return true;
}

/* Opens a tab's card while the pointer rests on the tab or the keyboard's focus is on it, and
   shuts it once both have left the tab and the card. */
function watchTabCard() {
  const segs = el("repo-segs"), card = el("tabcard");
  const later = (run, ms) => { clearTimeout(TAB_CARD.timer); TAB_CARD.timer = setTimeout(run, ms); };
  const leave = () => later(hideTabCard, PEEK_CLOSE_MS);
  segs.addEventListener("mouseover", ev => {
    const seg = ev.target.closest("[data-repo]");
    if (!seg) leave();
    else if (seg.dataset.repo === TAB_CARD.name) clearTimeout(TAB_CARD.timer);
    else later(() => showTabCard(seg.dataset.repo), PEEK_OPEN_MS);
  });
  segs.addEventListener("mouseleave", () => { TAB_CARD.dismissed = null; leave(); });
  card.addEventListener("mouseenter", () => clearTimeout(TAB_CARD.timer));
  card.addEventListener("mouseleave", leave);
  segs.addEventListener("focusin", ev => {
    const seg = ev.target.closest("[data-repo]");
    if (seg && seg.dataset.repo !== TAB_CARD.dismissed) TAB_CARD.dismissed = null;
    if (seg && seg.matches(":focus-visible")) showTabCard(seg.dataset.repo);
  });
  for (const part of [segs, card]) {
    part.addEventListener("focusout", ev => {
      if (segs.contains(ev.relatedTarget) || card.contains(ev.relatedTarget)) return;
      TAB_CARD.dismissed = null;
      leave();
    });
  }
  // The card follows the tabs in the page, so the arrow reaches it without crossing them.
  segs.addEventListener("keydown", ev => {
    const first = ev.key === "ArrowDown" && TAB_CARD.name && card.querySelector("button");
    if (first) { ev.preventDefault(); first.focus(); }
  });
  card.addEventListener("click", ev => {
    const pop = ev.target.closest("[data-pop]");
    if (pop) popOut(pop.dataset.pop);
    // A question to ask again keeps its row until `askInRepo` opens the repo, as it may need a second press.
    const button = ev.target.closest("button");
    if (pop || (button && !button.dataset.reask)) hideTabCard();
  });
}

/* What goes on in a repo, in the marks its tab uses. */
function repoMarks(board) {
  const { n, stopped, working } = needCount(board.name);
  return workingDot(board.name, working)
    + (n ? `<span class="xcnt ${stopped ? "warn" : "ok"}">${n}</span>` : "")
    + (STARTING.has(board.name) ? `<span class="xst">starting…</span>` : board.running ? "" : `<span class="xst">stopped</span>`);
}

function repoMenuHTML() {
  const row = board => {
    const name = esc(board.name), on = !board.hidden, label = on ? "Take off the bar" : "Keep on the bar";
    return `<div class="xrow${board.name === HOSTED.name ? " here" : ""}"><button class="xgo" data-repo-open="${name}">`
      + `<span class="xpn">${repoIdent(board)}</span>${ownName(board)}${repoMarks(board)}</button>`
      + `<button class="ptog" data-repo-shown="${name}" aria-pressed="${on}" aria-label="${label}, ${name}" title="${label}">${PIN_SVG}</button></div>`;
  };
  const group = (title, boards) => (boards.length ? `<div class="ipop-h">${title}</div>${boards.map(row).join("")}` : "");
  return group("On the bar", knownRepos().filter(b => !b.hidden)) + group("Not on the bar", knownRepos().filter(b => b.hidden));
}

function openRepoMenu() {
  const pop = el("repo-menu");
  pop.innerHTML = repoMenuHTML();
  pop.hidden = false;
  el("repos-btn").setAttribute("aria-expanded", "true");
  placeMenu(pop, el("repos-btn"));
}

/* Returns whether it was open. */
function closeRepoMenu() {
  if (el("repo-menu").hidden) return false;
  el("repo-menu").hidden = true;
  el("repos-btn").setAttribute("aria-expanded", "false");
  return true;
}

/* Puts repo `name` on the bar or takes it off, in every window, until shown again. The repo on
   screen keeps a tab for now. */
async function showOnBar(name, shown) {
  const board = HOST_BOARDS.find(b => b.name === name);
  if (!board) return;
  board.hidden = !shown;
  if (shown && HOST_PEEK && HOST_PEEK.name === name) HOST_PEEK = null;
  drawSysbar();
  renderSettings();
  const set = FIXTURE
    || await postJson(`${HOSTED.root}host/api/hidden`, { name, hidden: !shown }, `${name} could not be ${shown ? "shown" : "hidden"}`);
  if (set && !shown && name === HOSTED.name && !PINNED) await setPeek({ name, from: null });
  await readBoards();
}

/* Gives the hidden repo `peek` names the one tab for now, in every window, or closes it for null. */
async function setPeek(peek) {
  HOST_PEEK = peek;
  drawSysbar();
  if (FIXTURE) return;
  try {
    // The page may be on its way to that repo, which must not cut this off.
    const res = await fetch(`${HOSTED.root}host/api/peek`, {
      method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ peek }), keepalive: true,
    });
    if (!res.ok) toast(`the tab could not be ${peek ? "opened" : "closed"} (${res.status})`, null, true);
  } catch (err) {
    toast(`the tab could not be ${peek ? "opened" : "closed"}: ${err}`, null, true);
  }
}

/* The repo that closing `name`'s tab for now goes back to: the one it was opened from while that
   is on the bar, else the first running one there, else the first. */
function peekBack(name) {
  const others = barOrder().filter(b => b.name !== name && !b.hidden);
  return others.find(b => HOST_PEEK && HOST_PEEK.name === name && b.name === HOST_PEEK.from)
    || others.find(b => b.running) || others[0];
}

async function closePeek(name) {
  const back = name === HOSTED.name && peekBack(name);
  hideTabCard();
  // Before `setPeek`, whose request the stop of a navigation could cut off.
  if (PINNED && !shellWindows()) cancelInOpener(name);
  if ([OPENING_REPO, REPO_NAVIGATION, ASKING_REPO].some(pending => pending?.name === name)) cancelRepoSwitch(true);
  // The hidden repo on screen has a tab even while the one for now is another repo's.
  if (HOST_PEEK && HOST_PEEK.name === name) await setPeek(null);
  // As a pick, so a repo with a window of its own still replaces the closed tab here.
  if (back) openRepo(back.name, "", { name: back.name }); else readBoards();
}

/* Shows the repo picked in a list, which may be the one on screen under another view. */
function openFromList(name) {
  if (name === HOSTED.name) returnToBoard(); else openRepo(name);
}

/* The Repos page of Settings: every repo, and whether it keeps a tab. */
function reposPane() {
  const row = board => {
    const name = esc(board.name), here = board.name === HOSTED.name;
    const pick = (on, label) => `<button class="rtab" role="radio" data-on-bar="${on}" data-name="${name}" aria-checked="${on === !board.hidden}" aria-selected="${on === !board.hidden}">${label}</button>`;
    return `<div class="srow prepo"><div><div class="lbl"><span class="xpn">${repoIdent(board)}</span>${ownName(board)}${repoMarks(board)}</div><div class="help mono">${esc(board.root || "")}</div></div>`
      + `<div class="ctl">${here ? `<span class="detail">open now</span>` : `<button class="linkbtn" data-repo-open="${name}">Open</button>`}`
      + `<div class="choices" role="radiogroup" aria-label="${name} on the bar">${pick(true, "On the bar")}${pick(false, "Off")}</div></div></div>`;
  };
  return `<div class="rows">${knownRepos().map(row).join("")}</div>`;
}

el("settings-pane").addEventListener("click", ev => {
  const open = ev.target.closest("[data-repo-open]"), bar = ev.target.closest("[data-on-bar]");
  if (open) openFromList(open.dataset.repoOpen);
  else if (bar && bar.getAttribute("aria-checked") !== "true") showOnBar(bar.dataset.name, bar.dataset.onBar === "true");
});

/* A click back to a still-starting repo joins its first request. The last choice
   decides where to go when it answers. */
async function whenRunning(name, then) {
  if (!STARTING.has(name)) {
    STARTING.set(name, startRepo(name).finally(() => { STARTING.delete(name); drawSysbar(); }));
    drawSysbar();
  }
  if (!await STARTING.get(name)) return false;
  if (then) then();
  return true;
}

async function startRepo(name) {
  const failed = why => { toast(why, null, true); return false; };
  try {
    const res = await fetchWithin(`${HOSTED.root}host/api/start`, {
      method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ name }),
    }, POLL_TIMEOUT_MS);
    if (!res.ok) {
      const body = await res.json().catch(() => ({}));
      return failed(body.error || `${name} could not be started (${res.status})`);
    }
  } catch (err) {
    return failed(`${name} could not be started: ${err}`);
  }
  for (const until = Date.now() + START_WAIT_MS; Date.now() < until;) {
    await readBoards();
    if (HOST_BOARDS.some(b => b.name === name && b.running)) return true;
    await new Promise(r => setTimeout(r, START_POLL_MS));
  }
  return failed(startTimedOut(name));
}

// A later tab choice supersedes a slow start, even if that start finishes last.
let OPENING_REPO = null;
// A view waiting for another repo to answer before switching tabs.
let PENDING_REPO_VIEW = null;
let REPO_NAVIGATION = null;
let PICK_IN_OPENER = null;

// A pinned browser can retract its own pick. Popping out a repo from any
// window instead cancels whichever pick currently targets that repo.
function cancelInOpener(name) {
  try { mainWindow()?.cancelBrowserPick?.(PICK_IN_OPENER, name); } catch { /* it left this host */ }
  if (!name || PICK_IN_OPENER?.name === name) PICK_IN_OPENER = null;
}

function cancelBrowserPick(pick, name) {
  const pending = OPENING_REPO || REPO_NAVIGATION;
  if (pending && (name ? pending.name === name : pick && pending.pick === pick)) cancelRepoSwitch();
}

// Stop can leave this document alive without a pageshow. Browsers without
// navigateerror still offer an explicit way back and a bounded wait.
function waitForNavigation(choice) {
  const box = el("switching");
  const cancel = document.createElement("button");
  cancel.type = "button";
  cancel.className = "rbtn";
  cancel.textContent = "Cancel";
  cancel.addEventListener("click", () => cancelRepoSwitch());
  const cover = () => {
    if (box.hidden) drawRepoWait(choice.name);
    box.append(cancel);
  };
  // A running board may also take time to deliver the next document.
  const delay = box.hidden ? setTimeout(cover, 150) : null;
  if (!box.hidden) cover();
  const failed = () => clearNavigation(false);
  window.navigation?.addEventListener("navigateerror", failed);
  const timer = setTimeout(() => {
    cancelRepoSwitch();
    toast(`${choice.name} took too long to open`, null, true);
  }, POLL_TIMEOUT_MS);
  REPO_NAVIGATION = {
    name: choice.name, pick: choice.pick,
    cleanup() {
      window.navigation?.removeEventListener("navigateerror", failed);
      clearTimeout(delay);
      clearTimeout(timer);
      cancel.remove();
    },
  };
  // Stopping the navigation can also end live streams, and a terminal reports that as its session ending.
  pauseSessionStream();
}

function clearNavigation(stop) {
  if (!REPO_NAVIGATION) return;
  REPO_NAVIGATION.cleanup();
  REPO_NAVIGATION = null;
  // This page stays, so a view closed from here on must not come back on a reload.
  takeKeptView(true);
  el("switching").hidden = true;
  if (stop) window.stop?.();
  // After the browser's own stop, which could still close a stream opened here.
  setTimeout(resumeSessionStream, 0);
}

// Gives back the number the shell reserved for a choice. A newer choice keeps its own.
function releaseRepo(choice) {
  choice?.ticket?.then(selection => shellWindows().invoke("select_repo", { cancel: choice.name, selection })).catch(() => {});
}

function cancelRepoSwitch(cancelMain = false) {
  const shell = shellWindows();
  // A pinned window cancels only its own pick, never one made in another window.
  if (cancelMain && shell && window.__pullmanPrepareRepo) {
    if (!PINNED) shell.invoke("select_repo").catch(() => {});
    else releaseRepo(OPENING_REPO || PENDING_REPO_VIEW);
  }
  clearNavigation(true);
  OPENING_REPO = PENDING_REPO_VIEW = null;
  el("switching").hidden = true;
}

// Drops a view still waiting on another repo once the reader opened something else here.
function dropMovedRepoView() {
  const asked = PENDING_REPO_VIEW;
  if (!asked || location.hash === asked.at) return;
  releaseRepo(asked);
  cancelRepoSwitch();
}

/* Keep one fan up from starting a stopped board through loading its page. A kept
   page switches immediately, before the delayed fan can appear. */
function showRepoWait(choice) {
  if (OPENING_REPO !== choice || PINNED || (!choice.pick && poppedRepos().has(choice.name))) return;
  drawRepoWait(choice.name);
}

function drawRepoWait(name) {
  const box = el("switching");
  if (!box.hidden) return;
  const board = HOST_BOARDS.find(b => b.name === name);
  drawLaunch(box, (board && repoSlug(board)) || name);
  box.hidden = false;
}

/* Cover a slow lookup or restart. A later choice of tab or view cancels the switch.
   The shell numbers the choice at the click, so a newer one from any window wins.
   `prepare` returns true to open the view, false to stay, or a message to show here. It is
   given `pending`, which tells whether the click still counts. */
async function prepareRepoView(name, hash, prepare) {
  if (PENDING_REPO_VIEW?.name === name && PENDING_REPO_VIEW.hash === hash) return;
  cancelRepoSwitch();
  const asked = { name, hash, at: location.hash };
  const pending = () => PENDING_REPO_VIEW === asked && location.hash === asked.at;
  PENDING_REPO_VIEW = asked;
  if (shellWindows() && window.__pullmanPrepareRepo) {
    asked.ticket = shellWindows().invoke("select_repo", { name });
    // `openRepo` reports a failure. A choice dropped before that has nothing to report.
    asked.ticket.catch(() => {});
  }
  setTimeout(() => { if (PENDING_REPO_VIEW === asked) drawRepoWait(name); }, 150);
  const opens = await prepare(pending);
  if (PENDING_REPO_VIEW !== asked) return;
  cancelRepoSwitch();
  const moved = location.hash !== asked.at;
  if (moved || opens !== true) releaseRepo(asked);
  if (moved || !opens) return;
  if (typeof opens === "string") {
    const say = () => toast(opens, null, true);
    // A toast hides itself after a few seconds, so it waits until the page is visible.
    if (document.hidden) document.addEventListener("visibilitychange", say, { once: true }); else say();
    return;
  }
  hideTabCard();
  openRepo(name, hash, null, asked.ticket);
}

function askInRepo(name, hash, pr) {
  return prepareRepoView(name, hash, () => askAgain(repoUrl(name, "api/"), pr));
}

/* The link names a board by its task session, even when its port has changed. Only open
   a session the board lists. An agent can link a new card before the next repo poll. The
   board is asked to start even a running task, because a terminal whose process has ended
   still counts as running. A task that really runs is left alone. */
function openTaskInOtherRepo(session) {
  const [, name] = (HOSTED && /^([a-z0-9-]+)-work-[a-z0-9]+$/.exec(session)) || [];
  if (!name || name === HOSTED.name) return false;
  const onBar = () => barOrder().some(b => b.name === name && b.running);
  if (!onBar()) return false;
  const hash = `work=${session}`;
  prepareRepoView(name, hash, async pending => {
    const read = await readRepo(name);
    if (!read || !onBar()) return `Could not check the tasks on ${name}.`;
    const card = read.state.todos?.find(t => t.session === session);
    if (!card) return "That task is not on this board.";
    // The board refuses a start while a session rejoins, but attaching waits for it.
    if (card.session_unknown) return true;
    // A cancelled click must not start an agent.
    if (!pending()) return false;
    try {
      const answer = await postTodoOrAgain({ action: "start", id: card.id }, name, pending);
      if (!answer) return false;
      const { res, body } = answer;
      return (res.ok && body.ok) || body.error || body.message || `The task on ${name} did not resume (${res.status}).`;
    } catch { return `Could not resume the task on ${name}.`; }
  });
  return true;
}

/* The shell numbers choices across all windows before any asynchronous start.
   A browser switch stays local to this page. `ticket` is a number already reserved. */
async function openRepo(name, hash = "", pick = null, ticket = null) {
  const board = HOST_BOARDS.find(b => b.name === name);
  const shell = shellWindows();
  const main = PINNED && !shell ? mainWindow() : null;
  // Let a same-origin main window own the wait from the click, including any
  // stopped-board start. Its current tab and pop-out controls can then stop it.
  if (main) {
    let takesPicks = false;
    try {
      takesPicks = typeof main.cancelBrowserPick === "function";
      // An older page takes no pick from another window, so this one runs it and replaces the older page's own.
      if (!takesPicks) main.cancelRepoSwitch?.();
    } catch { /* The main window left this host. */ }
    if (takesPicks) {
      cancelRepoSwitch();
      main.focus();
      PICK_IN_OPENER = { name };
      return main.openRepo(name, hash, PICK_IN_OPENER);
    }
  }
  if (pick && name === HOSTED.name) {
    cancelRepoSwitch();
    if (hash) requestRepoView(hash); else returnToBoard();
    return;
  }
  const numbered = shell && window.__pullmanPrepareRepo;
  if (OPENING_REPO && OPENING_REPO.name === name) {
    if (!numbered) {
      OPENING_REPO.pick = pick;
      if (hash) OPENING_REPO.hash = hash;
      if (main) notePick(main, OPENING_REPO);
      if (pick) showRepoWait(OPENING_REPO);
      return;
    }
    hash = hash || OPENING_REPO.hash;
  }
  // A pick from a pinned window shows here even when the repo has a window of its own.
  if (!PINNED && !pick && POPPING.has(name)) {
    cancelRepoSwitch(true);
    popOut(name, hash);
    return;
  }
  cancelRepoSwitch();
  if (board && board.hidden) setPeek({ name, from: PINNED ? null : HOSTED.name });
  const choice = { name, hash, pick };
  OPENING_REPO = choice;
  if (main) notePick(main, choice);
  let timer;
  try {
    const stopped = !FIXTURE && board && !board.running;
    if (stopped) showRepoWait(choice);
    if (numbered) choice.ticket = ticket || shell.invoke("select_repo", { name });
    // Without a shell there is nothing to wait for, so the browser switches within the click.
    const selection = numbered ? await choice.ticket : undefined;
    if (OPENING_REPO !== choice) return;
    if (stopped) {
      if (!await whenRunning(name) || OPENING_REPO !== choice) return;
    }
    if (!PINNED && !choice.pick && poppedRepos().has(name)) { popOut(name, choice.hash, selection); return; }
    if (shell) {
      timer = setTimeout(() => showRepoWait(choice), 150);
      await shell.invoke("show_repo", { name, hash: choice.hash, selection });
      return;
    }
    const url = scope => repoUrl(name, `${scope === "all" ? "?needs=all" : ""}${choice.hash && `#${choice.hash}`}`);
    if (PINNED) {
      // The main window shows it, so this one keeps its own repo.
      // It may have closed, or moved on to a newer choice, while a stopped board started.
      const target = mainWindow();
      if (!target) {
        // A browser blocks a new tab once the click is too long ago, so a fresh click opens it.
        if (!window.open(url("this"), "_blank")) {
          toast(`The browser blocked the new tab for ${name}`, () => openRepo(name, choice.hash), true, "Open");
        }
        return;
      }
      // An open page reads its hash only when it loads, so it is told the view directly.
      if (choice.hash && windowShows(target, name)) target.openViewForHash(choice.hash);
      else if (target === main && pickReplaced(main, choice)) return;
      else target.location.href = url(windowNeedsScope(target));
      target.focus();
      return;
    }
    handOff(name);
    keepView();
    waitForNavigation(choice);
    location.href = url(NEEDS_SCOPE);
    // Keep the cover through navigation, without leaving a pending choice.
    OPENING_REPO = null;
  } catch (err) {
    if (OPENING_REPO === choice) toast(`${name} could not be opened: ${err}`, null, true);
  } finally {
    clearTimeout(timer);
    if (OPENING_REPO === choice) cancelRepoSwitch();
  }
}

/* Opens the pull request or issue a GitHub link names in the board of its repo, and returns whether
   another repo with a tab has it. A link to a comment or a page under it is left to GitHub.
   `written` is whether the link's author chose its address. A mention such as `web#3` gets an
   issue's address either way, so its status has to say which one it is. */
function openInOtherRepo(href, written = false) {
  const [, owner, repo, number, rest = ""] = (HOSTED && REF_HREF.exec(href)) || [];
  if (!number || !/^\/?$/.test(rest)) return false;
  const slug = `${owner}/${repo}`;
  if (sameName(slug, refBoardRepo())) return false;
  const boards = barOrder().filter(b => b.name !== HOSTED.name && sameName(repoSlug(b), slug));
  const board = boards.find(b => b.running) || boards[0];
  if (!board) return false;
  const state = refState(refKey({ owner, repo, number }));
  const issue = state ? state.startsWith("issue_") : !/\/pull\/\d+\/?$/i.test(href);
  if (issue && !state && !written) return false;
  openRepo(board.name, `${issue ? "issue" : "pr"}=${number}`);
  return true;
}

/* What Needs you lists in window `win`, or `this` when it left the host and cannot be read. */
function windowNeedsScope(win) {
  try { return addressNeedsScope(win.location.search); } catch { return "this"; }
}

/* Leaves this window's pick on older main page `win`, for `pickReplaced`. */
function notePick(win, choice) {
  try { win.PINNED_PICK = choice; choice.noted = true; } catch { /* it left this host */ }
}

/* Whether older main page `win` got a newer pick than `choice`. Another pinned window replaces
   the noted pick, a page change drops it, and a pick of the page's own that waits for its board
   shows its cover. A window on another site counts only if it went there after the pick. */
function pickReplaced(win, choice) {
  try {
    const cover = win.document.getElementById("switching");
    return win.PINNED_PICK !== choice || Boolean(cover && !cover.hidden);
  } catch { return Boolean(choice.noted); }
}

/* Whether window `win` has repo `name`'s page open. */
function windowShows(win, name) {
  try { return win.location.pathname === repoUrl(name) && typeof win.openViewForHash === "function"; } catch { return false; }
}

function keptViews() {
  try { return JSON.parse(sessionStorage.getItem(VIEWS_KEY)) || {}; } catch { return {}; }
}

/* Remembers what this repo has open, for coming back to its tab. The desktop app needs none of
   it, since it keeps each repo's page loaded. */
function keepView() {
  try {
    const view = { hash: location.hash.slice(1), deck: sessionStorage.getItem(DECK_KEY) };
    sessionStorage.setItem(VIEWS_KEY, JSON.stringify({ ...keptViews(), [HOSTED.name]: view }));
  } catch { /* storage full or blocked: the repo opens on its board */ }
}

/* The view-hash this repo was left on, or "". It is forgotten once read, so a reload never brings
   back a view closed since. */
function takeKeptView(discard = false) {
  if (!HOSTED) return "";
  const { [HOSTED.name]: view, ...rest } = keptViews();
  if (!view) return "";
  try {
    sessionStorage.setItem(VIEWS_KEY, JSON.stringify(rest));
    if (discard) return "";
    if (view.deck) sessionStorage.setItem(DECK_KEY, view.deck); else sessionStorage.removeItem(DECK_KEY);
  } catch { return ""; }
  return sessionEnded(view.hash) ? "" : view.hash;
}

/* Leaves the last answers read of repo `name` for its page, which draws them before the
   board answers it. */
function handOff(name) {
  const read = REPO_READS.get(name);
  if (!read) return;
  const { at, state, workflow, tags } = read;
  try {
    sessionStorage.setItem(HANDOFF_KEY, JSON.stringify({ repo: name, at, state, workflow, tags,
      machine: HOST_MACHINE, accounts: HOST_ACCOUNTS }));
  } catch { /* storage full or blocked: the page reads the board instead */ }
}

/* Draws the answers the page before this one left for this repo, and returns whether it did.
   An entry is read once, and one that is unreadable or names another repo is dropped. */
function takeHandoff() {
  let left = null;
  try {
    const raw = sessionStorage.getItem(HANDOFF_KEY);
    sessionStorage.removeItem(HANDOFF_KEY);
    left = JSON.parse(raw);
  } catch { return false; }
  const usable = HOSTED && left && left.repo === HOSTED.name && typeof left.at === "number"
    && left.state && typeof left.state === "object" && left.workflow && typeof left.workflow === "object";
  if (!usable) return false;
  // The tag makes the first poll a 304 while nothing changed, and `at` keeps the ages right.
  ETAG = (left.tags && left.tags.state) || null;
  // The tag was read without the panels the host supplies, so they come along.
  HOST_MACHINE = left.machine || null;
  HOST_ACCOUNTS = left.accounts || null;
  STATE = left.state;
  FETCHED_AT = left.at;
  PAGE_VERSION = STATE.page_version || null;
  drawState();
  applyWorkflow(left.workflow, null);
  firstWorkflowDone();
  return true;
}

// Opens `name` in a window of its own, or brings that window forward without reloading it.
// A stopped one is started first, as openRepo does. The call after that start sets `keepPick`,
// since the matching pick was cancelled before it and one pending now is newer.
function popOut(name, hash = "", selection, keepPick) {
  if (!keepPick) {
    if (PINNED && !shellWindows()) cancelInOpener(name);
    if (OPENING_REPO?.name === name || REPO_NAVIGATION?.name === name) cancelRepoSwitch();
  }
  const shell = shellWindows();
  // A direct pop-out replaces a pick of this repo made earlier in any window.
  const cancelPick = () => {
    if (keepPick || selection !== undefined || !shell || !window.__pullmanPrepareRepo) return;
    shell.invoke("select_repo", { cancel: name }).catch(() => {});
  };
  // The window on its way takes the last view asked for.
  if (POPPING.has(name)) {
    cancelPick();
    if (hash) POPPING.set(name, hash);
    return;
  }
  const board = HOST_BOARDS.find(b => b.name === name);
  if (!FIXTURE && board && !board.running) {
    // A pending tab in another window must stop before this board starts.
    cancelPick();
    // A browser opens a window only during the click, so it opens now and loads the board once it runs.
    const win = shell ? null : openPopup(name);
    POPPING.set(name, hash);
    return whenRunning(name, () => {
      const view = POPPING.get(name);
      POPPING.delete(name);
      if (!win) { popOut(name, view, undefined, true); return; }
      win.location.href = repoUrl(name, `?window=pinned${view && `#${view}`}`);
      win.focus();
    }).then(ran => {
      POPPING.delete(name);
      // A window left blank because the board never ran is closed again.
      if (!ran && win && !win.closed) win.close();
    });
  }
  if (shell) {
    shell.invoke("pop_out", { name, hash, selection, keepPick }).then(readShellPopped, () => {}).then(drawSysbar);
    return;
  }
  const win = openPopup(name);
  if (!win) return;
  if (win.location.href === "about:blank") win.location.href = repoUrl(name, `?window=pinned${hash && `#${hash}`}`);
  // An open page is told the view directly. One whose scripts have not run yet reads it from its
  // address when they do.
  else if (hash) {
    if (typeof win.requestRepoView === "function") win.requestRepoView(hash);
    else if (typeof win.openViewForHash === "function") win.openViewForHash(hash);
    else win.location.hash = hash;
  }
  win.focus();
}
