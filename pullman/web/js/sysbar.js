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
const HOST_POLL_MS = 10000;
// The boards the host knows, as `/host/api/boards` lists them.
let HOST_BOARDS = [];

const repoUrl = (name, query = "") => `${HOSTED.root}b/${encodeURIComponent(name)}/${query}`;
const windowName = name => `pullman-${name}`;

// The repos open in windows of their own, as those windows recorded them.
function poppedRepos() {
  try { return new Set(JSON.parse(localStorage.getItem(POPPED_KEY) || "[]")); } catch { return new Set(); }
}

function notePopped(name, open) {
  const names = poppedRepos();
  if (open) names.add(name); else names.delete(name);
  localStorage.setItem(POPPED_KEY, JSON.stringify([...names]));
}

function startSysbar() {
  if (!HOSTED) return;
  el("deck").classList.add("hosted");
  el("sysbar").hidden = false;
  // The machine's parts move out of the repo's band, so each is drawn once, above every repo.
  el("sysmach").append(el("accounts"), el("machinesum"), el("settingsbtn"));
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
  el("popout").addEventListener("click", () => popOut(HOSTED.name));
  drawSysbar();
  readBoards();
  if (!FIXTURE) setInterval(readBoards, HOST_POLL_MS);
}

async function readBoards() {
  if (FIXTURE) {
    HOST_BOARDS = FIXTURE_STATE ? FIXTURE_STATE.host_boards : [];
  } else {
    try {
      const res = await fetchWithin(`${HOSTED.root}host/api/boards`, { cache: "no-store" }, POLL_TIMEOUT_MS);
      if (!res.ok) return;
      HOST_BOARDS = (await res.json()).boards || [];
    } catch { return; }
  }
  drawSysbar();
}

function drawSysbar() {
  const boards = HOST_BOARDS.some(b => b.name === HOSTED.name)
    ? HOST_BOARDS : [{ name: HOSTED.name, running: true }, ...HOST_BOARDS];
  // A pinned window leads with its own repo, so the one it shows is always first.
  const ordered = PINNED ? [...boards.filter(b => b.name === HOSTED.name), ...boards.filter(b => b.name !== HOSTED.name)] : boards;
  const popped = poppedRepos();
  el("repo-segs").innerHTML = ordered.map(b => segment(b, popped)).join("");
}

function segment(board, popped) {
  const name = esc(board.name);
  const stopped = board.running ? "" : " stopped";
  if (board.name === HOSTED.name) {
    return PINNED
      ? `<span class="seg pinned" aria-current="page" title="This window shows only ${name}.">${name}<span class="this">this window</span></span>`
      : `<span class="seg" aria-current="page">${name}</span>`;
  }
  const away = !PINNED && popped.has(board.name);
  const tip = PINNED ? `Show ${name} in the main window`
    : away ? `${name} is open in its own window. Click to bring it forward.`
    : board.running ? `Show ${name}` : `${name} is not running. Opening it starts it.`;
  return `<button class="seg${PINNED ? " other" : ""}${stopped}" data-repo="${name}" title="${tip}">${name}`
    + `${away ? `<span class="away" aria-hidden="true">⧉</span>` : ""}</button>`;
}

function openRepo(name) {
  if (PINNED) {
    // The main window shows it, so this one keeps its own repo.
    const main = window.opener && !window.opener.closed ? window.opener : null;
    if (main) { main.location.href = repoUrl(name); main.focus(); } else window.open(repoUrl(name), "_blank");
    return;
  }
  if (poppedRepos().has(name)) { popOut(name); return; }
  location.href = repoUrl(name);
}

// Opens `name` in a window of its own, or brings that window forward without reloading it.
function popOut(name) {
  const win = window.open("", windowName(name), "popup");
  if (!win) return;
  if (win.location.href === "about:blank") win.location.href = repoUrl(name, "?window=pinned");
  win.focus();
}
