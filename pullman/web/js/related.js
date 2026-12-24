"use strict";

// The side panel sits beside the whole view, outside the panes a tab or terminal replaces.
// Keep the same width when following a link in either direction.
let RELATED_FOLDED = innerWidth <= 1200;
let RELATED = null;
const RELATED_PULL_LIMIT = 5;

function relatedPRs(card) {
  const prs = new Map(((WORK_CARDS[card.id] || {}).prs || []).map(p => [String(p.number), p]));
  for (const number of workPRs(card.id)) {
    const pr = prByNumber(number);
    if (pr && !prs.has(number)) prs.set(number, { number, title: pr.title, state: pullState(pr) });
  }
  return [...prs.values()];
}

function relatedWork(number) {
  return (STATE?.todos || []).filter(t => t.session && !ENDING_WORK.has(t.id)
    && relatedPRs(t).some(p => String(p.number) === String(number)));
}

function relatedRow(tag, attrs, icon, short, title, tone, status, statusHTML = esc(status)) {
  const label = esc(`${title} · ${status}`);
  const hint = tag === "button" ? ` title="${label}"` : "";
  const body = RELATED_FOLDED ? `<span>${esc(short)}</span>`
    : `<span>${esc(title)}<small>${statusHTML}</small></span>${CHEVRON_ICON}`;
  return `<${tag} class="relrow rel-${tone}" ${attrs}${hint} aria-label="${label}">${icon}${body}</${tag}>`;
}

function relatedLink(p) {
  const [tone, status] = p.state === "merged" ? ["merged", "Merged"]
    : p.state === "closed" ? ["idle", "Closed"] : workPRStatus(p);
  const title = `#${p.number} ${bareTitle(p.title || "")}`.trim();
  return relatedRow("a", workPRLink(p), refIcon(p.state), `#${p.number}`, title, tone, status);
}

function relatedSession(t) {
  const { word, label = word, tone } = workState(t), title = cardName(t);
  const short = title.replace(/^[/$]\S+\s+/, "").split(/\s+/).slice(0, 2).join(" ");
  const attrs = `data-todo="opensession" data-id="${esc(t.id)}"`;
  return relatedRow("button", attrs, pvIcon(PR_TABS[1][2]), short, title, tone === "run" ? "ok" : tone, label, word);
}

/* The files of the panel the arrows step through, in the panel's order. The board serves only
   uploads and the files it listed itself. */
function viewableArtifacts({ cards, files }) {
  const folders = [...new Set(files.map(f => f.folder).filter(Boolean))], shared = files.filter(f => !f.folder);
  const saved = folders.flatMap(folder => files.filter(f => f.folder === folder).sort(fileTreeOrder));
  const uploads = cards.flatMap(t => attachedIn(t.prompt || "")).filter(f => DROP_PATH_RE.test(f.path));
  return [...new Set([...saved, ...shared, ...uploads].map(f => f.path))].filter(viewerKind);
}

/* Where the viewer reads the files of `view`, which is `RELATED` when it opens. `look` returns a
   file's `size`, or why it cannot be read as `gone`. It returns the path as `unshown` when the file
   has no preview or the board does not serve it. */
function artifactSource(view) {
  const query = String(view.query), list = viewableArtifacts(view);
  const url = path => showsImage(path) ? dropUrl(path)
    : `${DROP_PATH_RE.test(path) ? dropUrl(path, "artifact") : `${API}artifact?${new URLSearchParams({ path })}`}&${query}`;
  const look = async path => {
    const res = await fetch(url(path), { method: "HEAD" }).catch(() => null);
    if (res && res.ok) return { size: Number(res.headers.get("Content-Length")) };
    if (res && res.status === 404 && DROP_PATH_RE.test(path)) return { gone: FILE_GONE };
    return res && res.status === 415 || !list.includes(path) ? { unshown: path } : { gone: FILE_UNREAD };
  };
  return { list, url, look, name: fileLabel, both: () => false, reveal: true };
}

// How much of a text the popup on a file reads, and how much of a log's end it shows.
const PEEK_TEXT_BYTES = 4000;
const PEEK_LINES = 12;
const PEEK_LINE_MAX = 300;

/* What the popup shows of the file at `path`: the start of a text, the end of a log, a video's
   first frame or a small page. Any other file has only its path, which every file shows. */
async function artifactPeek(path, source) {
  const kind = source.list.includes(path) ? viewerKind(path) : "", src = esc(source.url(path));
  const body = kind === "image" ? `<p>${PICTURE_UNSHOWN}</p>`
    : kind === "video" ? `<video src="${src}#t=0.1" muted playsinline preload="metadata" data-chipact="open"></video>`
    : kind === "html" ? `<div class="peekpage" data-chipact="open"><iframe sandbox="" src="${src}" tabindex="-1" title="${esc(fileLabel(path))}"></iframe></div>`
    : "";
  if (!kind) return { path, body };
  const look = { path, ...await source.look(path) };
  if (look.gone || look.unshown || (kind !== "text" && kind !== "markdown")) return { ...look, body };
  const end = /\.log$/i.test(path);
  // One byte more of an end, so a line that starts right where the preview does stays whole.
  const text = await loadText(source.url(path), end ? `-${PEEK_TEXT_BYTES + 1}` : `0-${PEEK_TEXT_BYTES - 1}`);
  if (!text) return { ...look, body: `<p>${text === null ? FILE_UNREAD : FILE_EMPTY}</p>` };
  if (!end) return { ...look, body: `<pre class="wrap">${esc(text.trimEnd())}</pre>` };
  const lines = text.trimEnd().split(/\r\n?|\n/);
  // The first line of an end is cut where the read began, or empty when that was at a line break.
  if (look.size > PEEK_TEXT_BYTES + 1 && lines.length > 1) lines.shift();
  return { ...look, tail: lines.slice(-PEEK_LINES).map(line => line.slice(0, PEEK_LINE_MAX)) };
}

/* `button`, which opens the file at `path`, with the menu of what else to do with it. */
function relatedFile(path, button) {
  const menu = desktopCan("reveal") || desktopCan("clipboard");
  return `<div class="relitem">${button}${menu ? `<button class="wmore" data-artifact-menu="${esc(path)}" aria-haspopup="menu"
    aria-label="More for ${esc(fileLabel(path))}" title="More">⋯</button>` : ""}</div>`;
}

function relatedFolder(folder, files, label) {
  const open = !RELATED.closed.has(folder);
  const title = desktopCan("reveal") ? "Reveal folder" : "Show path";
  const tree = open ? fileTreeRows(files.sort(fileTreeOrder), {
    isClosed: path => RELATED.closed.has(folder + "/" + path),
    dirAttrs: path => `data-folder="${esc(folder + "/" + path)}"`,
    fileRow: (f, depth) => relatedFile(f.full, `<button class="pvtr file" style="--d:${depth}" data-file="${esc(f.full)}">
      ${pvIcon(FILE_ICONS.file)}<span class="nm">${esc(fileLabel(f.path))}</span>
      <small>${f.size == null ? "Bundle" : fileSize(f.size)}</small></button>`),
  }) : "";
  return `<div class="relfolder"><div class="relfolderhead">
    <button class="pvtr dir${open ? " open" : ""}" data-folder="${esc(folder)}" aria-expanded="${open}" title="${esc(label)}">
      ${pvIcon(FILE_ICONS.chev)}${pvIcon(FILE_ICONS.folder)}<span class="nm">${esc(label)}</span><small>${files.length} ${files.length === 1 ? "file" : "files"}</small>
    </button><button class="rbtn" data-file="${esc(folder)}" title="${esc(folder)}">${title}</button>
    </div><div class="relbranches">${tree}</div></div>`;
}

function relatedArtifacts({ pulls, cards, numbers, files }) {
  const rows = new Map(), folders = new Map(), saved = new Set();
  for (const f of files) {
    if (!f.folder || saved.has(f.path)) continue;
    saved.add(f.path);
    if (!folders.has(f.folder)) folders.set(f.folder, []);
    folders.get(f.folder).push({ ...f, full: f.path, path: f.path.slice(f.folder.length + 1) });
  }
  for (const [folder, entries] of folders) {
    const { pr, work, kind } = entries[0];
    const card = cards.find(t => t.id === work);
    const label = pr ? `PR #${pr}${kind === "main" ? "" : " · " + kind}`
      : card && !pulls ? cardName(card) : "Session files";
    rows.set(folder, relatedFolder(folder, entries, label));
  }
  const add = (path, source) => {
    if (saved.has(path) || rows.has(path)) return;
    rows.set(path, relatedFile(path, `<button class="relrow relfile" data-file="${esc(path)}">${chipIcon(path)}
      <span>${esc(fileLabel(path))}<small>${esc(source)}</small></span></button>`));
  };
  for (const f of files) {
    if (f.folder) continue;
    const source = f.work && cards.find(t => t.id === f.work);
    const origin = f.pr ? `PR #${f.pr}` : source && !pulls ? cardName(source) : "";
    const speaker = f.role === "user" ? "Your upload" : "Agent reply";
    add(f.path, origin ? `${origin} · ${speaker}` : speaker);
  }
  for (const t of cards) {
    for (const { path } of attachedIn(t.prompt || "")) add(path, "Your upload");
  }
  for (const number of numbers) {
    for (const c of viewPull(number)?.check_list || []) {
      if (c.state !== "failed" || !safeHref(c.url)) continue;
      rows.set(c.url, extLink(c.url, 'class="relrow relfile rel-bad"',
        `${CHIP_FILE_SVG}<span>${esc(checkLabel(c))}<small>#${number} · Failed check log ↗</small></span>`));
    }
  }
  return [...rows.values()];
}

function relatedGroup(key, label, rows) {
  if (!rows.length) return "";
  let list = rows.join("");
  if (key === "links" && RELATED.pulls && rows.length > RELATED_PULL_LIMIT) {
    const all = !!RELATED.allPulls;
    if (!all) list = rows.slice(0, RELATED_PULL_LIMIT).join("");
    list += `<button class="relhead relmore" data-rel="pulls" aria-expanded="${all}">${all ? "Show less" : "Show all " + rows.length}</button>`;
  }
  if (RELATED_FOLDED && key === "links") return list;
  const rail = RELATED_FOLDED && key === "files";
  const open = rail ? !!RELATED.peek : !RELATED.closed.has(key);
  const head = rail ? CHIP_FILE_SVG : CHEVRON_ICON + label;
  return `<section><button class="relhead" data-rel="${key}" aria-label="${label} (${rows.length})" aria-expanded="${open}">
    ${head}<span class="pvcount">${rows.length}</span></button>
    <div class="rellist" ${open ? "" : "hidden"}>${list}</div></section>`;
}

function drawRelated() {
  const box = el("pv-related"), toggle = el("pv-fold");
  if (!RELATED) {
    box.hidden = toggle.hidden = true;
    settlePeek();
    return;
  }
  drawFacts();
  const { pulls, cards } = RELATED;
  const links = pulls ? pulls.map(relatedLink) : cards.map(relatedSession);
  const files = relatedArtifacts(RELATED);
  box.hidden = toggle.hidden = false;
  box.classList.toggle("folded", RELATED_FOLDED);
  toggle.setAttribute("aria-expanded", String(!RELATED_FOLDED));
  toggle.title = RELATED_FOLDED ? "Show the side panel" : "Fold the side panel";
  patchHTML(el("pv-links"), relatedGroup("links", pulls ? "Pull requests" : "Tasks", links)
    + relatedGroup("files", "Artifacts", files));
  settlePeek();
}

// Query only the current view and its direct neighbours. The workflow poll also
// ticks when no card changes, so a new reply can add a file without a status change.
async function refreshArtifacts() {
  const view = RELATED;
  if (!view || FIXTURE || document.hidden || view.busy || performance.now() < view.next) return;
  view.busy = true;
  try {
    const res = await fetchWithin(`${API}artifacts?${view.query}`, { cache: "no-store" }, POLL_TIMEOUT_MS);
    if (!res.ok) return;
    const body = await res.json();
    if (view !== RELATED || !Array.isArray(body.files)) return;
    view.files = body.files;
    drawRelated();
  } catch (err) { /* Keep the last list until the next poll. */ }
  finally { view.busy = false; view.next = performance.now() + 10000; }
}

function renderRelated(work, card) {
  if (work && !card) { RELATED = null; drawRelated(); return; }
  const pulls = work ? relatedPRs(card) : null;
  const cards = work ? [card] : relatedWork(PRVIEW);
  const numbers = pulls ? pulls.map(p => p.number) : [PRVIEW];
  const query = new URLSearchParams();
  for (const t of cards) query.append("work", t.id);
  for (const number of numbers) query.append("pr", number);
  const key = PRVIEW + "?" + query;
  if (RELATED?.key !== key) {
    const same = RELATED?.view === PRVIEW;
    RELATED = { key, query, view: PRVIEW, closed: same ? RELATED.closed : new Set(),
      allPulls: same && RELATED.allPulls, files: [], next: 0 };
    el("pv-related").scrollTop = 0;
  }
  Object.assign(RELATED, { pulls, cards, numbers });
  drawRelated();
  refreshArtifacts();
}

function foldRelated() {
  if (asideClose()) return;
  if (!RELATED) return;
  RELATED_FOLDED = !RELATED_FOLDED;
  RELATED.peek = false;
  drawRelated();
}

el("pv-fold").addEventListener("click", foldRelated);

// The file whose menu is open.
let ARTIFACT_MENU = null;

function closeArtifactMenu() {
  if (!ARTIFACT_MENU) return false;
  ARTIFACT_MENU = null;
  el("artifact-menu").hidden = true;
  return true;
}

function openArtifactMenu(button) {
  const path = button.dataset.artifactMenu, again = ARTIFACT_MENU === path;
  closeArtifactMenu();
  if (again) return;
  ARTIFACT_MENU = path;
  const pop = el("artifact-menu");
  pop.innerHTML = (desktopCan("reveal") ? `<button role="menuitem" data-artifact-act="reveal">${KEY_MAC ? "Show in Finder" : "Show in its folder"}</button>` : "")
    + (desktopCan("clipboard") ? `<button role="menuitem" data-artifact-act="copy">Copy path</button>` : "");
  pop.hidden = false;
  placeMenu(pop, button, true);
}

el("artifact-menu").addEventListener("click", ev => {
  const act = ev.target.closest("[data-artifact-act]")?.dataset.artifactAct, path = ARTIFACT_MENU;
  if (!act) return;
  closeArtifactMenu();
  if (act === "reveal") revealPath(path);
  else copySelection(path, "path");
});

/* Opens a file in the viewer, or shows it in its folder when it has no preview. */
async function openArtifact(path) {
  const view = RELATED, source = artifactSource(view);
  if (!source.list.includes(path) && desktopCan("reveal")) {
    const look = await source.look(path);
    if (RELATED !== view) return;
    if (look.unshown) { revealPath(path); return; }
  }
  openPicture(path, null, source);
}

el("pv-related").addEventListener("click", ev => {
  hidePeek();
  if (ev.target.closest("[data-view-fold]")) { foldRelated(); return; }
  if (ev.target.closest("[data-pv-history]")) { showPRTab("commits"); return; }
  if (ev.target.closest("[data-pv-past]")) { togglePastSessions(); return; }
  // The converge card has the buttons of the session's own run.
  if (ev.target.closest("[data-agact]")) {
    // The folded tile asks in the same place, so a double click must not confirm.
    if (!(ev.detail > 1)) agentClick(ev);
    drawFacts();
    return;
  }
  const more = ev.target.closest("[data-artifact-menu]");
  if (more) { openArtifactMenu(more); return; }
  const folder = ev.target.closest("[data-folder]")?.dataset.folder;
  if (folder) {
    if (!RELATED.closed.delete(folder)) RELATED.closed.add(folder);
    drawRelated();
    return;
  }
  const group = ev.target.closest("[data-rel]")?.dataset.rel;
  if (group === "pulls") {
    RELATED.allPulls = !RELATED.allPulls;
    drawRelated();
    const box = el("pv-related");
    const target = RELATED.allPulls ? box.querySelectorAll("a[data-mention]")[RELATED_PULL_LIMIT]
      : box.querySelector(".relmore");
    target?.focus();
    return;
  }
  if (group) {
    if (RELATED_FOLDED) RELATED.peek = !RELATED.peek;
    else if (!RELATED.closed.delete(group)) RELATED.closed.add(group);
    drawRelated();
    return;
  }
  const node = ev.target.closest("button[data-file]");
  if (node) openArtifact(node.dataset.file);
});

function closeRelatedFiles() {
  if (!RELATED?.peek) return false;
  RELATED.peek = false;
  drawRelated();
  return true;
}

document.addEventListener("click", ev => {
  if (ev.target.closest?.("#artifact-menu, #picview, #filepeek, [data-artifact-menu]")) return;
  closeArtifactMenu();
  if (RELATED?.peek && !el("pv-related").contains(ev.target)) closeRelatedFiles();
});
