"use strict";

// ---------------------------------------------------------------------------
// Adding a repo under a host: the dialog that picks one, the tab that shows how far it got,
// and the Repos page of Settings. The board on screen checks the repo out and starts its
// board, and says how far it got in its snapshot, which every repo's page reads.
// ---------------------------------------------------------------------------

const OFFER_POLL_MS = 1000;
const PLACE_DELAY_MS = 300;
const FOLDER_SVG = BAR_ICON("M2 4.5c0-.6.4-1 1-1h3.2l1.4 1.5H13c.6 0 1 .4 1 1V12c0 .6-.4 1-1 1H3c-.6 0-1-.4-1-1z");
const PRIVATE_MARK = `<span class="lock" title="Private">${BAR_ICON("M4 7.5h8V13H4zM5.7 7.5V5.3a2.3 2.3 0 0 1 4.6 0v2.2")}</span>`;

// What the board offers to add, as `GET /api/repos` has it, or null before its first answer.
let ADD_OFFER = null;
let ADD_ERROR = "";
// The picked repo and its folder, as `{ repo, path, new }`, or null. Once the board has answered
// for `path`, it also has `lands`, the folder the repo really uses, or `error`, why it cannot.
// It is `guessed` when the board had not looked through this computer yet, and cannot be added.
let ADD_PICK = null;
let ADD_TIMER = 0;
let PLACE_TIMER = 0;
// The last try and step the page saw of each repo, by its name in lower case, so it says each once.
const ADD_STEPS = new Map();
// The repos whose answer is on its way to a board, by name in lower case.
const ADD_ANSWERING = new Set();

/* ---- the repos on their way in ---- */

const underWay = one => ["cloning", "asking", "starting"].includes(one.step);

/* Every try to add a repo that a board this page reads still lists. `by` names that board, or is
   "" for the one on screen. */
const allTries = () => ["", ...REPO_READS.keys()].flatMap(by => ((repoState(by) || {}).adding || []).map(one => ({ ...one, by })));

/* Every repo being added or added lately, once each. The latest try counts. */
function repoAdds() {
  const adds = new Map();
  for (const one of allTries()) {
    const key = one.repo.toLowerCase(), held = adds.get(key);
    if (!held || one.at > held.at) adds.set(key, one);
  }
  return [...adds.values()];
}

const addingWord = one => (one.step === "failed" ? "not added" : one.step === "asking" ? "waits for you" : one.step === "starting" ? "starting…" : one.new ? "checking out…" : "setting up…");
const beingAdded = name => repoAdds().some(one => one.name === name && one.step === "starting");
// A stopped board whose checkout is gone does not count, since its repo can be added again.
const boardsHere = () => HOST_BOARDS.filter(b => !b.gone);
const boardOfRepo = repo => boardsHere().find(b => sameName(repoSlug(b), repo));
// By the board's name too, since the config of a fork can name the repo it was forked from.
const hasBoard = one => Boolean(boardOfRepo(one.repo)) || boardsHere().some(b => b.name === one.name);

/* A tab for each repo on its way in, until its board has one of its own. One that waits for an
   answer opens its question. One that failed stays until it is dismissed or tried again. */
function addingTabs() {
  const tab = one => {
    const repo = esc(one.repo), failed = one.step === "failed";
    const does = failed ? `tabindex="0" data-add-again="${repo}" title="${esc(`${one.repo} could not be added: ${one.error}`)}"`
      : one.step === "asking" ? `tabindex="0" data-add-answer="${repo}"` : `aria-busy="true"`;
    return `<span class="seg adding${failed ? " failed" : ""}" role="tab" aria-selected="false" ${does}><span class="id">${repoIdent({ name: one.repo, repo: one.repo })}</span>`
      + `<span class="sw">${addingWord(one)}</span>`
      + `${failed ? `<button class="tb" data-add-dismiss="${repo}" aria-label="Dismiss" title="Dismiss">${CLOSE_SVG}</button>` : ""}</span>`;
  };
  return repoAdds().filter(one => ["asking", "failed"].includes(one.step) || (underWay(one) && !hasBoard(one))).map(tab).join("");
}

/* Says once that a repo is there, why it is not, or that it waits for an answer. */
function noteAdding() {
  for (const one of repoAdds()) {
    const key = one.repo.toLowerCase(), step = `${one.at} ${one.step}`, known = ADD_STEPS.has(key);
    if (ADD_STEPS.get(key) === step) continue;
    ADD_STEPS.set(key, step);
    if (one.step === "asking") toast(`${one.repo} brings its own settings. Look at them before its board starts`, () => askAdding(one.repo), false, "Look");
    else if (known && one.step === "failed") toast(`${one.repo} could not be added: ${one.error}`, () => openAddRepo(one), true, "Try again");
    else if (known && one.step === "ready") readBoards().then(() => toast(`${one.repo} is ready`, () => openRepo(one.name), false, "Open"));
  }
}

/* Shows what a repo's own config sets, and starts its board only once the user agrees. */
async function askAdding(repo) {
  const one = repoAdds().find(add => add.step === "asking" && sameName(add.repo, repo));
  if (!one) return;
  const file = `${one.path}/.pullman.toml`;
  const op = await askChoice(`${one.repo} brings its own settings in ${file}. Once its board starts, they can run commands as you or change how its sessions start, some of them without a click.`,
    [{ label: "Don't add it", value: "drop" }, { label: "Start its board", value: "start" }], { cancel: "Later", list: one.settings });
  if (op) await answerAdd(one, op);
}

const failedAdd = repo => repoAdds().find(one => one.step === "failed" && sameName(one.repo, repo));

/* Takes a dropped try out of the last snapshot of its board, which lists it until the next one. */
function forgetTry({ repo, by, at }) {
  const state = repoState(by);
  if (state && state.adding) state.adding = state.adding.filter(add => add.repo !== repo || add.at !== at);
}

/* Drops the failed tries of `repo` from every board, except the one `by` lists under that name.
   The page shows only the latest try, so an older one would come back once that is gone. */
async function dropOtherTries({ repo, by }) {
  for (const old of allTries()) {
    if (old.step !== "failed" || !sameName(old.repo, repo) || (old.by === by && old.repo === repo)) continue;
    try {
      await askRepos({ op: "drop", repo: old.repo }, old.by);
    } catch { continue; } // Its tab can still be dismissed.
    forgetTry(old);
  }
}

/* Sends `op`, `start` or `drop`, for the repo `one` to the board that adds it. Does nothing
   without `one`, or while another answer for that repo is on its way. */
async function answerAdd(one, op) {
  if (!one) return;
  if (FIXTURE) { toast("Fixture, so nothing ran."); return; }
  const key = one.repo.toLowerCase();
  if (ADD_ANSWERING.has(key)) return;
  ADD_ANSWERING.add(key);
  try {
    if (op === "drop") await dropOtherTries(one);
    toast((await askRepos({ op, repo: one.repo, ...(op === "start" && { settings: one.settings }) }, one.by)).message);
    if (op === "drop") {
      forgetTry(one);
      drawSysbar();
    }
  } catch (err) {
    toast(err.message, null, true);
  } finally {
    ADD_ANSWERING.delete(key);
  }
  if (one.by) readBoards(); else poll();
}

/* ---- the dialog ---- */

/* Asks the board on screen, or the one called `board`. */
async function askRepos(payload, board = "") {
  const res = await fetch(`${board ? repoUrl(board, "api/") : API}repos`, {
    method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(payload),
  });
  const body = await res.json().catch(() => ({}));
  if (!res.ok || !body.ok) throw new Error(body.error || `that did not work (${res.status})`);
  return body;
}

/* Opens the dialog, with the repo, folder and tab choice of `again`, a failed try, when given. */
function openAddRepo(again = null) {
  ADD_PICK = null;
  ADD_ERROR = "";
  el("addrepo-find").value = again ? again.repo : "";
  el("addrepo-bar").checked = !again || again.on_bar !== false;
  el("addrepo").hidden = false;
  if (again) {
    const pick = { repo: again.repo, path: again.path, new: again.new };
    takePick(pick);
    placePick(pick);
  } else drawAddRepo();
  el("addrepo-find").focus();
  readOffer();
}

function closeAddRepo() {
  clearTimeout(ADD_TIMER);
  clearTimeout(PLACE_TIMER);
  el("addrepo").hidden = true;
}

const offerWaits = () => !ADD_OFFER || !ADD_OFFER.looked || ADD_OFFER.reading || ADD_OFFER.github.state === "loading"
  || (ADD_OFFER.github.state === "ok" && ADD_OFFER.repos.state === "loading");

/* Reads what can be added, again and again while the board still looks. */
async function readOffer() {
  clearTimeout(ADD_TIMER);
  if (FIXTURE) ADD_OFFER = FIXTURE_STATE.repo_offer;
  else {
    try {
      const res = await fetchWithin(`${API}repos`, { cache: "no-store" }, POLL_TIMEOUT_MS);
      const body = await res.json();
      if (!res.ok) throw new Error(body.error || `the board answered ${res.status}`);
      ADD_OFFER = body;
      ADD_ERROR = "";
    } catch (err) {
      ADD_ERROR = err.message || String(err);
    }
  }
  if (el("addrepo").hidden) return;
  if (ADD_PICK && ADD_PICK.guessed && ADD_OFFER && ADD_OFFER.looked) pickRepo(ADD_PICK.repo);
  drawAddRepo();
  if (!ADD_ERROR && offerWaits()) ADD_TIMER = setTimeout(readOffer, OFFER_POLL_MS);
}

/* What the field names: a `repo` as owner/name or a GitHub link, a `folder`, or the `words` to find. */
function typedRepo() {
  const text = el("addrepo-find").value.trim();
  if (/^[~/]/.test(text)) return { folder: text };
  const repo = text.replace(/^(?:(?:https?:\/\/)?(?:www\.)?github\.com\/|(?:ssh:\/\/)?git@github\.com[:\/])([\w-]+\/[\w.-]+).*$/i, "$1").replace(/\.git$/, "");
  return { words: repo.toLowerCase(), repo: /^[\w-]+\/[\w.-]+$/.test(repo) ? repo : "" };
}

function addRow(r) {
  const on = ADD_PICK && sameName(ADD_PICK.repo, r.repo), [org, name] = r.repo.split("/");
  return `<button class="xrow xgo" data-add-pick="${esc(r.repo)}" aria-pressed="${Boolean(on)}">`
    + `<span class="xpn"><span class="org">${esc(org)}/</span><span class="nm">${esc(name)}</span></span>${r.private ? PRIVATE_MARK : ""}<span class="sp"></span>`
    + `<small class="mono">${esc(r.at[0] || "")}</small><small class="when">${r.pushed_at ? issueAge(Date.parse(r.pushed_at) / 1000) : ""}</small></button>`;
}

function addListHTML() {
  const { folder, repo, words } = typedRepo();
  if (folder) return `<button class="xrow xgo" data-add-folder="${esc(folder)}">${FOLDER_SVG}<span class="xpn">Use the checkout in <b>${esc(folder)}</b></span></button>`;
  const all = ADD_OFFER ? ADD_OFFER.repos.list : [];
  const known = r => boardOfRepo(r) || all.some(one => one.added && sameName(one.repo, r)) || repoAdds().some(one => underWay(one) && sameName(one.repo, r));
  const list = all.filter(r => !known(r.repo) && r.repo.toLowerCase().includes(words));
  const group = (title, rows) => (rows.length ? `<div class="ipop-h">${title}</div>${rows.map(addRow).join("")}` : "");
  const unlisted = repo && !known(repo) && !all.some(r => sameName(r.repo, repo));
  const rows = group("On this computer", list.filter(r => r.at.length).sort((a, b) => b.sessions - a.sessions))
    + group("On GitHub", list.filter(r => !r.at.length))
    + group("By its name", unlisted ? [{ repo, at: [] }] : []);
  if (rows) return rows + (offerWaits() ? waitBlock("Reading your repos") : "");
  if (ADD_ERROR) return "";
  if (repo && known(repo)) return `<div class="empty">${esc(repo)} is in Pullman already.</div>`;
  return offerWaits() ? waitBlock("Reading your repos")
    : `<div class="empty">${words ? "No repo matches. Type a full owner/name to add any repo you can read." : "Every repo GitHub lists is in Pullman already."}</div>`;
}

/* Why the list may lack repos, or "". */
function offerProblem() {
  if (ADD_ERROR || !ADD_OFFER) return ADD_ERROR;
  const { github, repos } = ADD_OFFER;
  // The list keeps its old error until it is read again.
  if (github.state === "loading") return "";
  if (github.state === "missing") return "GitHub's repos are not listed, since its command line tool gh is not installed.";
  if (github.state === "out") return "GitHub's repos are not listed, since gh is not signed in. Run gh auth login in a terminal.";
  const why = github.error || repos.error;
  return why ? `GitHub's repos could not be listed: ${why}` : "";
}

function drawAddRepo() {
  if (el("addrepo").hidden) return;
  patchHTML(el("addrepo-list"), addListHTML());
  const problem = offerProblem(), pick = ADD_PICK;
  el("addrepo-problem").hidden = !problem;
  el("addrepo-why").textContent = problem;
  el("addrepo-where").hidden = el("addrepo-keep").hidden = !pick;
  el("addrepo-hint").hidden = Boolean(pick);
  el("addrepo-go").disabled = !pick || Boolean(pick.guessed);
  if (pick) sayWhere(pick);
}

/* Says beside the folder field what the picked folder means, and names the one the repo really
   uses when the field holds another. */
function sayWhere({ path, lands, error, new: missing }) {
  const other = lands && lands !== path ? lands : "";
  el("addrepo-says").textContent = error
    || (missing ? `Gets checked out to ${other}`.trim() : `Already here${other && ` in ${other}`}, and stays as it is`);
  el("addrepo-says").className = error ? "bad" : other ? "lands" : "";
}

function takePick(pick) {
  ADD_PICK = pick;
  el("addrepo-path").value = pick.path;
  drawAddRepo();
}

async function pickRepo(repo) {
  const row = ADD_OFFER && ADD_OFFER.repos.list.find(r => sameName(r.repo, repo));
  const at = row && row.at[0];
  const pick = { repo, path: at || `${(ADD_OFFER && ADD_OFFER.base) || "~"}/${repo.split("/")[1]}`, new: !at, guessed: !(ADD_OFFER && ADD_OFFER.looked) };
  takePick(pick);
  if (!at && await placePick(pick) && pick.lands) takePick({ ...pick, path: pick.lands });
}

/* Asks the board which folder `pick` really uses, or why it cannot use the one it names.
   Returns whether the answer was still wanted. */
async function placePick(pick) {
  if (FIXTURE) return false;
  const { repo, path } = pick;
  let answer;
  try {
    const at = await askRepos({ op: "place", repo, path });
    answer = { lands: at.path, new: at.new };
  } catch (err) {
    answer = { error: err.message };
  }
  if (ADD_PICK !== pick || pick.path !== path) return false;
  Object.assign(pick, answer);
  drawAddRepo();
  return true;
}

/* Reads which repo is checked out in the folder the field names, and picks it. */
async function pickFolder(path) {
  if (FIXTURE) { toast("Fixture, so nothing ran."); return; }
  try {
    const { repo, path: at } = await askRepos({ op: "place", path });
    takePick({ repo, path: at, new: false });
  } catch (err) {
    toast(err.message, null, true);
  }
}

/* Asks what a changed folder would mean, once the typing pauses. */
function placeSoon() {
  clearTimeout(PLACE_TIMER);
  const pick = ADD_PICK;
  if (!pick) return;
  Object.assign(pick, { path: el("addrepo-path").value.trim(), lands: "", error: "", guessed: false });
  el("addrepo-go").disabled = false;
  sayWhere(pick);
  PLACE_TIMER = setTimeout(() => placePick(pick), PLACE_DELAY_MS);
}

async function addPicked() {
  const pick = ADD_PICK;
  if (!pick || el("addrepo-go").disabled) return;
  if (FIXTURE) { closeAddRepo(); toast("Fixture, so nothing ran."); return; }
  el("addrepo-go").disabled = true;
  try {
    await askRepos({ op: "add", repo: pick.repo, path: pick.path, on_bar: el("addrepo-bar").checked });
    const key = pick.repo.toLowerCase();
    if (!ADD_STEPS.has(key)) ADD_STEPS.set(key, "");
    closeAddRepo();
    poll();
    await dropOtherTries({ repo: pick.repo, by: "" });
  } catch (err) {
    toast(err.message, null, true);
    drawAddRepo();
  }
}

async function refreshOffer() {
  try {
    if (!FIXTURE) await askRepos({ op: "refresh" });
  } catch (err) {
    ADD_ERROR = err.message;
  }
  readOffer();
}

el("addrepo").addEventListener("click", ev => {
  const row = ev.target.closest("[data-add-pick]"), folder = ev.target.closest("[data-add-folder]");
  if (row) pickRepo(row.dataset.addPick);
  else if (folder) pickFolder(folder.dataset.addFolder);
  else if (ev.target.closest("#addrepo-go")) addPicked();
  else if (ev.target.closest("#addrepo-again")) refreshOffer();
  else if (ev.target === el("addrepo") || ev.target.closest("#addrepo-cancel")) closeAddRepo();
});
el("addrepo-find").addEventListener("input", () => { ADD_PICK = null; drawAddRepo(); });
el("addrepo-path").addEventListener("input", placeSoon);
for (const field of ["addrepo-find", "addrepo-path"]) {
  el(field).addEventListener("keydown", ev => {
    if (ev.key !== "Enter" || ev.isComposing) return;
    ev.preventDefault();
    if (ADD_PICK) { addPicked(); return; }
    // A full name picks that repo or none, since the first row can be one whose name only contains it.
    const { repo } = typedRepo(), rows = [...el("addrepo-list").querySelectorAll("button")];
    (repo ? rows.find(row => sameName(row.dataset.addPick, repo)) : rows[0])?.click();
  });
}

/* ---- Settings, Repos ---- */

function reposPane() {
  const row = board => {
    const name = esc(board.name), here = board.name === HOSTED.name;
    const pick = (on, label) => `<button class="rtab" role="radio" data-on-bar="${on}" data-name="${name}" aria-checked="${on === !board.hidden}" aria-selected="${on === !board.hidden}">${label}</button>`;
    return `<div class="srow prepo"><div><div class="lbl"><span class="xpn">${repoIdent(board)}</span>${repoMarks(board)}</div><div class="help mono">${esc(board.root || "")}</div></div>`
      + `<div class="ctl">${here ? `<span class="detail">open now</span>` : `<button class="linkbtn" data-repo-open="${name}">Open</button>`}`
      + `<div class="choices" role="radiogroup" aria-label="${name} on the bar">${pick(true, "On the bar")}${pick(false, "Off")}</div></div></div>`;
  };
  return `<div class="paddbar"><button class="btn primary" data-addrepo>${PLUS_SVG}Add a repo</button></div><div class="rows">${knownRepos().map(row).join("")}</div>`;
}

el("settings-pane").addEventListener("click", ev => {
  const open = ev.target.closest("[data-repo-open]"), bar = ev.target.closest("[data-on-bar]");
  if (ev.target.closest("[data-addrepo]")) openAddRepo();
  else if (open) openFromList(open.dataset.repoOpen);
  else if (bar && bar.getAttribute("aria-checked") !== "true") showOnBar(bar.dataset.name, bar.dataset.onBar === "true");
});
