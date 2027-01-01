"use strict";

// ---------------------------------------------------------------------------
// Adding a repo under a host: the dialog that picks one, and the tab that shows how far it got.
// The board on screen checks the repo out and starts its board, and says how far it got in its
// snapshot, which every repo's page reads.
// ---------------------------------------------------------------------------

const OFFER_POLL_MS = 1000;
const PLACE_DELAY_MS = 300;
const FOLDER_SVG = BAR_ICON("M2 4.5c0-.6.4-1 1-1h3.2l1.4 1.5H13c.6 0 1 .4 1 1V12c0 .6-.4 1-1 1H3c-.6 0-1-.4-1-1z");
const PRIVATE_MARK = `<span class="lock" title="Private">${BAR_ICON("M4 7.5h8V13H4zM5.7 7.5V5.3a2.3 2.3 0 0 1 4.6 0v2.2")}</span>`;

// What the board offers to add, as `GET /api/repos` has it, or null before its first answer.
let ADD_OFFER = null;
let ADD_ERROR = "";
// The picked repo and its folder, as `{ repo, path, new }`, or null. Once the board has answered
// for `path`, it also has `lands`, the folder the repo really uses, the `settings` the repo brings
// and `seen`, which stands for them, or `error`, why it cannot be added there.
let ADD_PICK = null;
let ADD_TIMER = 0;
let PLACE_TIMER = 0;
// The last try and step the page saw of each repo, by its name in lower case, so it says each once.
const ADD_STEPS = new Map();

/* ---- the repos on their way in ---- */

const underWay = one => ["cloning", "starting"].includes(one.step);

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

const addingWord = one => (one.step === "failed" ? "not added" : one.step === "starting" ? "starting…" : one.new ? "checking out…" : "setting up…");
const beingAdded = name => repoAdds().some(one => one.name === name && one.step === "starting");
const hasBoard = one => HOST_BOARDS.some(b => b.name === one.name);

/* A tab for each repo on its way in, until its board has one of its own. One that failed stays
   until it is dismissed or tried again. */
function addingTabs() {
  const tab = one => {
    const repo = esc(one.repo), failed = one.step === "failed";
    const does = failed ? `tabindex="0" data-add-again="${repo}" title="${esc(`${one.repo} could not be added: ${one.error}`)}"` : `aria-busy="true"`;
    return `<span class="seg adding${failed ? " failed" : ""}" role="tab" aria-selected="false" ${does}><span class="id">${repoIdent({ name: one.repo, repo: one.repo })}</span>`
      + `<span class="sw">${addingWord(one)}</span>`
      + `${failed ? `<button class="tb" data-add-dismiss="${repo}" aria-label="Dismiss" title="Dismiss">${CLOSE_SVG}</button>` : ""}</span>`;
  };
  return repoAdds().filter(one => one.step === "failed" || (underWay(one) && !hasBoard(one))).map(tab).join("");
}

/* Says once that a repo is there, or why it is not. */
function noteAdding() {
  for (const one of repoAdds()) {
    const key = one.repo.toLowerCase(), step = `${one.at} ${one.step}`, known = ADD_STEPS.has(key);
    if (ADD_STEPS.get(key) === step) continue;
    ADD_STEPS.set(key, step);
    if (known && one.step === "failed") toast(`${one.repo} could not be added: ${one.error}`, () => openAddRepo(one), true, "Try again");
    else if (known && one.step === "ready") readBoards().then(() => toast(`${one.repo} is ready`, () => openRepo(one.name), false, "Open"));
  }
}

const failedAdd = repo => repoAdds().find(one => one.step === "failed" && sameName(one.repo, repo));

/* Forgets every failed try of `repo`, on each board that lists one. */
async function dismissAdd(repo) {
  if (FIXTURE) return;
  const tries = allTries().filter(one => one.step === "failed" && sameName(one.repo, repo));
  for (const { by } of tries) {
    const state = repoState(by);
    state.adding = state.adding.filter(one => one.step !== "failed" || !sameName(one.repo, repo));
  }
  drawSysbar();
  try {
    for (const one of tries) await askRepos({ op: "drop", repo: one.repo }, one.by);
  } catch (err) {
    toast(err.message, null, true);
  }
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

const offerWaits = () => !ADD_OFFER || ADD_OFFER.reading;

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
  // Until the board has looked through this computer, a repo that is here would look missing.
  if (!ADD_OFFER || !ADD_OFFER.looked) return ADD_ERROR ? "" : waitBlock("Reading your repos");
  const all = ADD_OFFER.repos.list;
  // One that is in Pullman can have another checkout without a board.
  const known = r => (ADD_OFFER.added.includes(r.toLowerCase()) && !all.some(one => one.at.length && sameName(one.repo, r)))
    || repoAdds().some(one => underWay(one) && sameName(one.repo, r));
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
  if (ADD_ERROR || offerWaits()) return ADD_ERROR;
  const { github, repos } = ADD_OFFER;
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
  el("addrepo-brings").hidden = !(pick && pick.settings);
  el("addrepo-go").disabled = !(pick && pick.seen);
  el("addrepo-go").textContent = pick && pick.settings ? "Agree and add" : "Add repo";
  if (pick) sayWhere(pick);
  if (pick && pick.settings) {
    const text = readable(pick.settings), lines = text.trimEnd().split("\n").length;
    el("addrepo-warns").textContent = `${pick.repo} brings its own settings in .pullman.toml, ${lines} line${lines === 1 ? "" : "s"}. They can run commands as you and change how its sessions start, some of them without a click.`;
    el("addrepo-settings").textContent = text;
  }
}

/* `text` with every invisible character spelled out, since one could hide or reorder a command. */
const readable = text => text.replace(/\r\n/g, "\n").replace(/[^\P{C}\n\t]|[\u2028\u2029]/gu, c => `\\u{${c.codePointAt(0).toString(16)}}`);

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
  const row = ADD_OFFER.repos.list.find(r => sameName(r.repo, repo));
  const at = row && row.at[0];
  const pick = { repo, path: at || `${ADD_OFFER.base}/${repo.split("/")[1]}`, new: !at };
  takePick(pick);
  if (await placePick(pick) && pick.lands) takePick({ ...pick, path: pick.lands });
}

/* Asks the board which folder `pick` really uses and which settings it brings, or why it cannot
   be added there. Returns whether the answer was still wanted. */
async function placePick(pick) {
  const { repo, path } = pick;
  let answer;
  try {
    const at = FIXTURE ? { path, new: pick.new, seen: "fixture", settings: ADD_OFFER.settings[repo] } : await askRepos({ op: "place", repo, path });
    answer = { lands: at.path, new: at.new, settings: at.settings, seen: at.seen };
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
    const { repo, path: at, settings, seen } = await askRepos({ op: "place", path });
    takePick({ repo, path: at, new: false, settings, seen });
  } catch (err) {
    toast(err.message, null, true);
  }
}

/* Asks what a changed folder would mean, once the typing pauses. */
function placeSoon() {
  clearTimeout(PLACE_TIMER);
  const pick = ADD_PICK;
  if (!pick) return;
  Object.assign(pick, { path: el("addrepo-path").value.trim(), lands: "", error: "", settings: "", seen: "" });
  drawAddRepo();
  PLACE_TIMER = setTimeout(() => placePick(pick), PLACE_DELAY_MS);
}

async function addPicked() {
  const pick = ADD_PICK;
  if (!pick || el("addrepo-go").disabled) return;
  if (FIXTURE) { closeAddRepo(); toast("Fixture, so nothing ran."); return; }
  el("addrepo-go").disabled = true;
  try {
    await dismissAdd(pick.repo);
    await askRepos({ op: "add", repo: pick.repo, path: pick.path, seen: pick.seen, on_bar: el("addrepo-bar").checked });
    const key = pick.repo.toLowerCase();
    if (!ADD_STEPS.has(key)) ADD_STEPS.set(key, "");
    closeAddRepo();
    poll();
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
