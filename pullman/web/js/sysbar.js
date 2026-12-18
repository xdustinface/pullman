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
const HOST_POLL_MS = 10000;
const START_POLL_MS = 1000;
const START_WAIT_MS = 90000;
const MACHINE_POLL_MS = 2000;
// As often as a board's snapshot reads them.
const ACCOUNTS_POLL_MS = 5000;
// While a sign-in waits, so the page shows its link and its end soon after the host has them.
const SIGN_IN_POLL_MS = 1000;
// The boards the host knows, as `/host/api/boards` lists them.
let HOST_BOARDS = [];
let SEGS_DRAWN = "";
// Each other running repo's last answers through the host: `{ state, workflow, tags }`.
const REPO_READS = new Map();
// Whether a round of reads of the other repos is still running.
let REPOS_READING = false;
// Each other repo's Needs you, each item with its row drawn while that repo's answers were in place.
let REPO_NEEDS = new Map();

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
const STARTING = new Set();

// Which repos Needs you lists, `this` or `all`. A window of one repo starts on its own, and each
// kind of window keeps its own choice, since a browser's windows share their storage.
const NEEDS_SCOPE_KEY = PINNED ? "pullman-needs-scope-pinned" : "pullman-needs-scope";
let NEEDS_SCOPE = (() => {
  try {
    const kept = localStorage.getItem(NEEDS_SCOPE_KEY);
    if (kept === "this" || kept === "all") return kept;
  } catch { /* the default */ }
  return PINNED ? "this" : "all";
})();

// The repos the desktop app has windows for, as it last said.
let SHELL_POPPED = new Set();

const repoUrl = (name, query = "") => `${HOSTED.root}b/${encodeURIComponent(name)}/${query}`;
const windowName = name => `pullman-${name}`;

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

function startSysbar() {
  if (!FIXTURE) document.addEventListener("visibilitychange", pageShownOrHidden);
  if (!HOSTED) return;
  el("deck").classList.add("hosted");
  el("sysbar").hidden = false;
  // Settings are the machine's, so the gear sits at the end of the repo tabs, above every repo.
  el("sysbar").append(el("settingsbtn"));
  el("popout").hidden = PINNED;
  if (PINNED) {
    window.name = windowName(HOSTED.name);
    notePopped(HOSTED.name, true);
    window.addEventListener("pagehide", () => notePopped(HOSTED.name, false));
  }
  el("repo-segs").addEventListener("click", ev => {
    const seg = ev.target.closest("[data-repo]");
    if (seg) openRepo(seg.dataset.repo);
  });
  el("repos-btn").addEventListener("click", () => (el("repo-menu").hidden ? openRepoMenu() : closeRepoMenu()));
  el("repo-menu").addEventListener("click", ev => {
    const row = ev.target.closest("[data-repo-shown]");
    if (row) showOnBar(row.dataset.repoShown, row.getAttribute("aria-checked") !== "true");
  });
  document.addEventListener("click", ev => { if (!ev.target.closest("#repos-btn, #repo-menu")) closeRepoMenu(); });
  document.addEventListener("keydown", ev => { if (ev.key === "Escape") closeRepoMenu(); });
  el("popout").addEventListener("click", () => popOut(HOSTED.name));
  // ⌘1 to ⌘9 show the repos in the bar's order, from any view.
  document.addEventListener("keydown", ev => {
    const at = REPO_KEYS.findIndex(id => shortcutIs(id, ev));
    const board = barOrder()[at];
    if (at < 0 || !board) return;
    ev.preventDefault();
    if (board.name !== HOSTED.name) openRepo(board.name);
  });
  if (shellWindows()) window.addEventListener("focus", () => readShellPopped().then(drawSysbar));
  el("needs-scope").hidden = false;
  el("needs-scope").addEventListener("click", ev => {
    const pick = ev.target.closest("[data-needs-scope]");
    if (pick) setNeedsScope(pick.dataset.needsScope);
  });
  // Another repo's ask opens that repo, on the view that asks.
  el("b-needs").addEventListener("click", ev => {
    const row = ev.target.closest("[data-other-repo]");
    if (row) openRepo(row.dataset.otherRepo, row.dataset.otherView);
  });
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
  if (document.hidden) { pauseSessionStream(); return; }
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

/* Reads the host's repos and the other repos' answers. Only a page on screen reads them. */
async function readBoards() {
  if (document.hidden) return;
  if (FIXTURE) {
    HOST_BOARDS = FIXTURE_STATE ? FIXTURE_STATE.host_boards : [];
  } else {
    try {
      const res = await fetchWithin(`${HOSTED.root}host/api/boards`, { cache: "no-store" }, POLL_TIMEOUT_MS);
      if (!res.ok) return;
      HOST_BOARDS = (await res.json()).boards || [];
    } catch { return; }
  }
  // A hidden repo is not read at all, so its asks leave Needs you and the counts with it.
  const others = HOST_BOARDS.filter(b => b.running && !b.hidden && b.name !== HOSTED.name).map(b => b.name);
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
  if (STATE) renderMergeQueue();
}

/* Reads another repo's snapshot and workflow through the host, each answered 304 while unchanged. */
async function readRepo(name) {
  const read = REPO_READS.get(name) || { tags: {} };
  try {
    for (const part of ["state", "workflow"]) {
      const headers = read.tags[part] ? { "If-None-Match": read.tags[part] } : {};
      const res = await fetchWithin(repoUrl(name, `api/${part}`), { headers, cache: "no-store" }, POLL_TIMEOUT_MS);
      if (res.status === 304) continue;
      if (!res.ok) return;
      read[part] = await res.json();
      read.tags[part] = res.headers.get("ETag");
      if (part === "state") read.at = Date.now() / 1000;
    }
  } catch { return; }
  if (read.state && read.workflow) REPO_READS.set(name, read);
}

/* Works out each other repo's Needs you from its last answers. It waits for this page's own
   snapshot, whose clock the ages are drawn by. */
function takeRepoNeeds() {
  if (!STATE) return;
  REPO_NEEDS = new Map([...REPO_READS].map(([name, read]) => [name, needsOfRepo(name, read)]));
}

/* Another repo's Needs you, worked out and drawn by the same code as this repo's, with that
   repo's answers in place of this one's until it returns. Nothing in it waits, so no poll can
   land while they are swapped. */
function needsOfRepo(name, { state, workflow }) {
  const kept = [STATE, WFLOW, WORK_ATTENTION, WORK_ERRORS, WORK_FOLDED, WORK_WAITS, WORK_CARDS,
    WORK_CHOOSING, WORK_BACKGROUND, WF_BUSY, FOLD_HOSTS, ENDING_WORK];
  try {
    // The ages keep this page's clock, since the other repo's snapshot can be older or lack one.
    STATE = { ...state, now: kept[0].now };
    takeWorkflow(workflow);
    // Every card of the repo counts as drawn, since its own page is not here to say which are.
    FOLD_HOSTS = new Set((state.pulls || []).map(p => String(p.number)));
    ENDING_WORK = new Map();
    const open = (state.pulls || []).filter(p => !p.state || p.state === "OPEN");
    return needItems(open, state.todos || []).map(i => ({ ...i, repo: name, html: needRow({ ...i, repo: name }) }));
  } finally {
    [STATE, WFLOW, WORK_ATTENTION, WORK_ERRORS, WORK_FOLDED, WORK_WAITS, WORK_CARDS,
      WORK_CHOOSING, WORK_BACKGROUND, WF_BUSY, FOLD_HOSTS, ENDING_WORK] = kept;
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
  try { localStorage.setItem(NEEDS_SCOPE_KEY, scope); } catch { /* kept for this page only */ }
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
  const palette = (state.settings || {}).palette;
  return { palette: knownPalette(palette) ? palette : PALETTES[0].id, tokens: projectTokens(state.project) };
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

/* How many asks wait in `name`, and whether any of them stopped a session. */
function needCount(name) {
  let items = REPO_NEEDS.get(name) || [];
  if (name === HOSTED.name && STATE) {
    const open = (STATE.pulls || []).filter(p => !p.state || p.state === "OPEN");
    items = needItems(open, STATE.todos || []);
  }
  return { n: items.length, stopped: items.some(i => i.need.kind !== "merge") };
}

/* Every repo the host knows, with the one on screen even before the host's list names it. */
function knownRepos() {
  return HOST_BOARDS.some(b => b.name === HOSTED.name) ? HOST_BOARDS : [{ name: HOSTED.name, running: true }, ...HOST_BOARDS];
}

/* The repos on the bar, in the order their tabs and their ⌘ digits follow. */
function barOrder() {
  // The repo on screen stays on its own bar while hidden, since it is the one being shown.
  const boards = knownRepos().filter(b => !b.hidden || b.name === HOSTED.name);
  // A pinned window leads with its own repo, so the one it shows is always first.
  return PINNED ? [...boards.filter(b => b.name === HOSTED.name), ...boards.filter(b => b.name !== HOSTED.name)] : boards;
}

function drawSysbar() {
  const ordered = barOrder();
  const hidden = knownRepos().length - ordered.length;
  el("repos-hidden").textContent = hidden ? `+${hidden}` : "";
  el("repos-hidden").hidden = !hidden;
  el("repos-btn").title = `Choose the repos on this bar${hidden ? ` (${hidden} hidden)` : ""}`;
  if (!el("repo-menu").hidden) el("repo-menu").innerHTML = repoMenuHTML();
  drawNeedsScope();
  const popped = poppedRepos();
  // A repo name two tabs share gets its org on both, so the two can be told apart.
  const names = ordered.map(repoText);
  const clash = new Set(names.filter((n, i) => names.indexOf(n) !== i));
  const html = ordered.map((b, i) => segment(b, popped, REPO_KEYS[i], clash.has(names[i]))).join("");
  // Drawn on every poll, so a button under the pointer is only replaced when it changed.
  if (html !== SEGS_DRAWN) el("repo-segs").innerHTML = SEGS_DRAWN = html;
}

/* A repo's `org/repo` on GitHub, as its own board reports it, or "" while that board has not
   answered, such as when it is stopped. */
function repoSlug(board) {
  const state = board.name === HOSTED.name ? STATE : (REPO_READS.get(board.name) || {}).state;
  const repo = String((state && state.project && state.project.repo) || "");
  return repo.includes("/") ? repo : "";
}

/* A repo's name on its tab: the repo half of its `org/repo`, else its board's name. */
const repoText = board => (repoSlug(board) ? repoSlug(board).split("/")[1] : board.name);

/* A repo's name as its tab reads, with its org in front where another tab shares the name. */
function repoLabel(name) {
  const text = repoText({ name });
  const shared = barOrder().filter(b => repoText(b) === text).length > 1;
  return (shared && repoSlug({ name })) || text;
}

/* One repo's tab: its name, its org under it on the open tab and where `clash` says another tab
   shares the name, the asks waiting in it and the key that shows it. */
function segment(board, popped, key, clash) {
  const name = esc(board.name);
  const slug = repoSlug(board);
  const org = slug ? esc(slug.split("/")[0]) : "";
  const here = board.name === HOSTED.name;
  const stopped = board.running ? "" : " stopped";
  const starting = STARTING.has(board.name);
  const { n, stopped: asks } = needCount(board.name);
  const count = n ? `<span class="c${asks ? " warn" : ""}" title="${n} need${n === 1 ? "s" : ""} you">${n}</span>` : "";
  const cap = key ? keyLabel(bindingOf(key)) : "";
  const label = `<span class="tx"><span class="nm">${esc(repoText(board))}</span>`
    + `${org && (here || clash) ? `<span class="org">${org}</span>` : ""}</span>`;
  const kbd = cap ? `<span class="kcap" aria-hidden="true">${esc(cap)}</span>` : "";
  const keyed = tip => (cap ? `${tip} (${cap})` : tip);
  if (here) {
    return `<span class="seg${PINNED ? " pinned" : ""}" role="tab" aria-selected="true" aria-current="page"`
      + ` title="${esc(keyed(PINNED ? `This window shows only ${slug || board.name}` : `${slug || board.name}, on screen`))}">`
      + `${label}${count}${PINNED ? `<span class="this">this window</span>` : ""}${kbd}</span>`;
  }
  const away = !PINNED && popped.has(board.name);
  const tip = starting ? `Starting ${slug || board.name}…`
    : PINNED ? `Show ${slug || board.name} in the main window`
    : away ? `${slug || board.name} is open in its own window. Click to bring it forward`
    : board.running ? `Show ${slug || board.name}` : `${slug || board.name} is not running. Opening it starts it`;
  return `<button class="seg${PINNED ? " other" : ""}${stopped}" role="tab" aria-selected="false" data-repo="${name}" title="${esc(keyed(tip))}"${starting ? ` aria-busy="true"` : ""}>`
    + `${label}${count}${starting ? `<span class="sw">starting…</span>` : !board.running ? `<span class="sw">stopped</span>` : ""}`
    + `${away ? `<span class="away" aria-hidden="true">⧉</span>` : ""}${kbd}</button>`;
}

function repoMenuHTML() {
  const names = Object.fromEntries(knownRepos().map(b => [b.name, [b.name]]));
  const shown = name => !knownRepos().some(b => b.name === name && b.hidden);
  return `<div class="ipop-h">Show on the bar</div>${showRows(names, shown, "data-repo-shown")}`;
}

function openRepoMenu() {
  const pop = el("repo-menu");
  pop.innerHTML = repoMenuHTML();
  pop.hidden = false;
  el("repos-btn").setAttribute("aria-expanded", "true");
  placeMenu(pop, el("repos-btn"));
}

function closeRepoMenu() {
  el("repo-menu").hidden = true;
  el("repos-btn").setAttribute("aria-expanded", "false");
}

/* Puts repo `name` on the bar or takes it off, in every window, until shown again. */
async function showOnBar(name, shown) {
  const board = HOST_BOARDS.find(b => b.name === name);
  if (!board) return;
  board.hidden = !shown;
  drawSysbar();
  if (!FIXTURE) {
    await postJson(`${HOSTED.root}host/api/hidden`, { name, hidden: !shown }, `${name} could not be ${shown ? "shown" : "hidden"}`);
  }
  await readBoards();
}

/* Starts stopped repo `name` through the host and calls `then` once the host lists it running.
   The bar marks it starting meanwhile, and a failure says why in a toast. */
async function whenRunning(name, then) {
  if (STARTING.has(name)) return;
  STARTING.add(name);
  drawSysbar();
  const failed = why => { STARTING.delete(name); drawSysbar(); toast(why, null, true); };
  try {
    const res = await fetchWithin(`${HOSTED.root}host/api/start`, {
      method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ name }),
    }, POLL_TIMEOUT_MS);
    if (!res.ok) {
      const body = await res.json().catch(() => ({}));
      failed(body.error || `${name} could not be started (${res.status})`);
      return;
    }
  } catch (err) {
    failed(`${name} could not be started: ${err}`);
    return;
  }
  for (const until = Date.now() + START_WAIT_MS; Date.now() < until;) {
    await readBoards();
    if (HOST_BOARDS.some(b => b.name === name && b.running)) {
      STARTING.delete(name);
      drawSysbar();
      then();
      return;
    }
    await new Promise(r => setTimeout(r, START_POLL_MS));
  }
  failed(`${name} did not start within ${START_WAIT_MS / 1000} seconds. Its output is in .host/${name}.log under the state root.`);
}

/* Shows repo `name`, on the view `hash` names when given. A stopped one is started first,
   so the bar stays on screen until its board answers, in every window. */
function openRepo(name, hash = "") {
  const board = HOST_BOARDS.find(b => b.name === name);
  if (!FIXTURE && board && !board.running) return whenRunning(name, () => openRepo(name, hash));
  const url = repoUrl(name, hash && `#${hash}`);
  if (!PINNED && poppedRepos().has(name)) { popOut(name, hash); return; }
  // The app keeps each repo's page loaded in the main window, and shows the one asked for.
  if (shellWindows()) { shellWindows().invoke("show_repo", { name, hash }).catch(() => {}); return; }
  if (PINNED) {
    // The main window shows it, so this one keeps its own repo.
    const main = window.opener && !window.opener.closed ? window.opener : null;
    if (main) { main.location.href = url; main.focus(); } else window.open(url, "_blank");
    return;
  }
  handOff(name);
  location.href = url;
}

/* Leaves the last answers read of repo `name` for its page, which draws them before the
   board answers it. */
function handOff(name) {
  const read = REPO_READS.get(name);
  if (!read) return;
  const { at, state, workflow, tags } = read;
  try {
    sessionStorage.setItem(HANDOFF_KEY, JSON.stringify({ repo: name, at, state, workflow, tags }));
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
  STATE = left.state;
  FETCHED_AT = left.at;
  PAGE_VERSION = STATE.page_version || null;
  drawState();
  applyWorkflow(left.workflow, null);
  firstWorkflowDone();
  return true;
}

// Opens `name` in a window of its own, or brings that window forward without reloading it.
function popOut(name, hash = "") {
  const shell = shellWindows();
  if (shell) {
    shell.invoke("pop_out", { name, hash }).then(readShellPopped, () => {}).then(drawSysbar);
    return;
  }
  const win = window.open("", windowName(name), "popup");
  if (!win) return;
  if (win.location.href === "about:blank") win.location.href = repoUrl(name, `?window=pinned${hash && `#${hash}`}`);
  // An open page reads its hash only when it loads, so it is told the view directly.
  else if (hash && typeof win.openViewForHash === "function") win.openViewForHash(hash);
  win.focus();
}
