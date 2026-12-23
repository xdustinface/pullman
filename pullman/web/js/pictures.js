"use strict";

// ---------------------------------------------------------------------------
// A file over the whole window: a picture attached to a prompt, one a pull request changes, or
// a file from the Artifacts panel
// ---------------------------------------------------------------------------
// Where the viewer reads the files attached to prompts. Another source also has the `list` to
// step through, and `both` for a picture with a version before and after a change. Its other
// functions are handed the side to read.
const ATTACHED_FILES = { url: path => dropUrl(path), name: path => fileLabel(path), look: path => fileLook(path), both: () => false, reveal: true };
// How the viewer shows a file, by its suffix. One with no kind here is shown as a text when the
// server finds it is one, but the arrows skip it.
const VIEWER_KINDS = {
  ...PREVIEW_KINDS,
  html: /\.html?$/i,
  markdown: /\.(?:md|markdown)$/i,
  text: new RegExp(String.raw`\.(?:txt|log|csv|tsv|jsonl?|ya?ml|toml|xml|diff|patch|sha256|ini|cfg|conf|properties|gradle`
    + String.raw`|py|sh|bash|zsh|m?js|tsx?|jsx|css|rs|go|[ch]|[ch]pp|java|kts?|swift|rb|sql)$`, "i"),
};
const viewerKind = path => Object.keys(VIEWER_KINDS).find(kind => VIEWER_KINDS[kind].test(path)) || "";
// How much of a text is read. The rest is left out, and the caption says so.
const VIEWER_TEXT_BYTES = 1e6;
const PICTURE = { path: "", list: [], source: ATTACHED_FILES, side: "after", size: null, zoomed: false, drag: null, dragged: false };

const picSvg = d => `<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${d}</svg>`;
const PIC_ICONS = {
  prev: picSvg(`<path d="M10 3.5L5.5 8l4.5 4.5"/>`),
  next: picSvg(`<path d="M6 3.5L10.5 8 6 12.5"/>`),
  zoom: picSvg(`<circle cx="7" cy="7" r="4.5"/><path d="M10.4 10.4l3.1 3.1M5.2 7h3.6M7 5.2v3.6"/>`),
  reveal: picSvg(`<path d="M2 12V4.2c0-.6.4-1 1-1h3l1.5 1.6H13c.6 0 1 .4 1 1V12c0 .6-.4 1-1 1H3c-.6 0-1-.4-1-1z"/>`),
  close: picSvg(`<path d="M4 4l8 8M12 4l-8 8"/>`),
};
const picButton = (act, label, cls = "") =>
  `<button type="button" class="picbtn${cls}" data-pic="${act}" title="${label}" aria-label="${label}">${PIC_ICONS[act]}</button>`;

/* The pictures named near `node`, each once and in reading order. Those of the New task dialog
   for one written there, else those of the session on screen. */
function picturesNear(node) {
  const scope = (node && node.closest(".composecard")) || (AGENT_VIEW && AGENT_VIEW.host);
  const chips = scope ? [...scope.querySelectorAll(".filechip")] : [];
  return [...new Set(chips.map(n => n.dataset.file).filter(showsImage))];
}

function pictureFrame(list, source) {
  const name = p => esc(source.name(p));
  const several = list.length > 1;
  return `<div class="picstage"></div>
    <div class="pictools">${picButton("zoom", "Zoom in or out")}${source.reveal && desktopCan("reveal") ? picButton("reveal", "Show the file in its folder") : ""}${picButton("close", "Close")}</div>
    ${several ? picButton("prev", "Previous file", " side") + picButton("next", "Next file", " side") : ""}
    <div class="picdock"><div class="piccap" aria-live="polite"></div>${several ? `<div class="picthumbs">${list.map(p =>
      `<button type="button" data-pic="pick" data-path="${esc(p)}" title="${name(p)}" aria-label="${name(p)}">${viewerKind(p) === "image" ? `<img src="${esc(source.url(p, "after"))}" alt="" loading="lazy">` : CHIP_FILE_SVG}</button>`).join("")}</div>` : ""}
      <span class="pvseg picsides" hidden>${SIDES.map(([to, label]) => `<button type="button" class="rbtn tiny" data-pic="${to}">${label}</button>`).join("")}</span></div>`;
}

function openPicture(path, node = null, source = ATTACHED_FILES, side = "after") {
  hidePeek();
  const near = source.list || picturesNear(node), box = el("picview");
  Object.assign(PICTURE, { source, side, list: near.includes(path) ? near : [path] });
  box.innerHTML = pictureFrame(PICTURE.list, source);
  if (!box.open) box.showModal();
  // Else the first button takes the focus, and shows it.
  box.focus();
  return showPicture(path);
}

/* The part of the text at `url` that `range` names, by default its start. Null when it could not be read. */
async function loadText(url, range = `0-${VIEWER_TEXT_BYTES - 1}`) {
  const res = await fetch(url, { headers: { Range: `bytes=${range}` } }).catch(() => null);
  if (!res) return null;
  // An empty file has no first byte to ask for.
  if (res.status === 416) return "";
  return res.ok ? res.text().catch(() => null) : null;
}

// Whether `text` is quick to draw as Markdown. The link patterns take quadratic time on a line.
const drawable = text => text.split("\n").reduce((sum, line) => sum + line.length ** 2, 0) < 1e8;

// A relative link would open against the board's address, not beside the file, so it is drawn as text.
const viewerMarkdown = text => mdBlocks(text).replace(/<a href="(?!(?:https?|mailto):)[^"]*"[^>]*>/gi, "<a>");

/* What the stage holds for a file of `kind`. `loaded` is a picture's size in pixels or a text,
   and null when it could not be read. */
function viewerBody(kind, url, name, look, loaded) {
  const src = esc(url), title = esc(name);
  if (look && look.gone && !loaded) return `<p>${look.gone === true ? FILE_GONE : look.gone}</p>`;
  if (look && look.unshown) return `<div class="picnone"><p>There is no preview for this file.</p><p class="mono">${esc(look.unshown)}</p></div>`;
  if (kind === "video") return `<video class="picfile" src="${src}" controls playsinline preload="metadata"></video>`;
  if (kind === "pdf") return `<iframe class="picfile sheet" src="${src}" title="${title}"></iframe>`;
  // The empty `sandbox` keeps a page from running script. The board's own policy has no `frame-src`,
  // so a link in the page cannot open another site.
  if (kind === "html") return `<iframe class="picfile sheet" sandbox="" src="${src}" title="${title}"></iframe>`;
  if (loaded === null && kind === "image" && !look) return `<p class="mono">${esc(PICTURE.path)}</p>`;
  if (loaded === null) return `<p>${kind === "image" ? PICTURE_UNSHOWN : FILE_UNREAD}</p>`;
  if (kind === "image") return `<img src="${src}" alt="${title}" draggable="false">`;
  if (!loaded) return `<p>${FILE_EMPTY}</p>`;
  return kind === "markdown" && drawable(loaded) ? `<article class="picfile sheet md" tabindex="0">${viewerMarkdown(loaded)}</article>`
    : `<pre class="picfile sheet" tabindex="0">${esc(loaded)}</pre>`;
}

async function showPicture(path) {
  const box = el("picview"), { source, side } = PICTURE, kind = viewerKind(path) || "text", url = source.url(path, side);
  Object.assign(PICTURE, { path, size: null, zoomed: false });
  box.dataset.kind = kind;
  for (const b of box.querySelectorAll("[data-pic=pick]")) {
    b.setAttribute("aria-current", String(b.dataset.path === path));
    if (b.dataset.path === path) b.scrollIntoView({ block: "nearest", inline: "nearest" });
  }
  const [look, loaded] = await Promise.all([source.look(path, side),
    kind === "image" ? loadPicture(url) : kind === "markdown" || kind === "text" ? loadText(url) : null]);
  if (PICTURE.path !== path || PICTURE.side !== side || !box.open) return;
  if (kind === "image") PICTURE.size = loaded;
  pictureCaption(look);
  const stage = box.querySelector(".picstage");
  stage.className = "picstage";
  stage.innerHTML = viewerBody(kind, url, source.name(path), look, loaded);
  layPicture();
  // Focused, so the keys that scroll reach it.
  const text = stage.querySelector("[tabindex]");
  if (text) text.focus();
}

function pictureCaption(look) {
  const box = el("picview"), { path, source, side, size } = PICTURE;
  box.querySelector(".piccap").innerHTML = `<b>${esc(source.name(path))}</b><span>${fileFacts(look, size)}${
    look && look.size > VIEWER_TEXT_BYTES && /^(?:markdown|text)$/.test(box.dataset.kind) ? ` · only the first ${fileSize(VIEWER_TEXT_BYTES)} is shown` : ""}</span>`;
  const sides = box.querySelector(".picsides");
  if (!sides) return;
  sides.hidden = !source.both(path);
  for (const b of sides.children) b.setAttribute("aria-pressed", String(b.dataset.pic === side));
}

/* Shows the version on `side` in place of the other, at the same spot and zoom. */
async function flipPicture(side) {
  const { path, source, size: was } = PICTURE, box = el("picview");
  if (!source.both(path) || side === PICTURE.side) return;
  PICTURE.side = side;
  const url = source.url(path, side);
  const [look, size] = await Promise.all([source.look(path, side), loadPicture(url)]);
  if (PICTURE.path !== path || PICTURE.side !== side || !box.open) return;
  const stage = box.querySelector(".picstage"), img = stage.querySelector("img");
  if (!img || !was || !size) {
    await showPicture(path);
    return;
  }
  const at = { x: (stage.scrollLeft + stage.clientWidth / 2 - img.offsetLeft) / img.offsetWidth,
    y: (stage.scrollTop + stage.clientHeight / 2 - img.offsetTop) / img.offsetHeight };
  PICTURE.size = size;
  img.src = url;
  pictureCaption(look);
  layPicture(at);
}

/* Sizes the picture. Zoomed, it is at its own size, or twice the fitted one where that is
   larger. `at` is the point of the picture to keep in the middle, as a share of each side. */
function layPicture(at = { x: .5, y: .5 }) {
  const stage = el("picview").querySelector(".picstage"), { size, zoomed } = PICTURE;
  const img = size && stage && stage.querySelector("img");
  if (!img) return;
  stage.classList.toggle("zoomed", zoomed);
  const css = getComputedStyle(stage);
  const fit = fitPicture(size, stage.clientWidth - parseFloat(css.paddingLeft) - parseFloat(css.paddingRight),
    stage.clientHeight - parseFloat(css.paddingTop) - parseFloat(css.paddingBottom));
  const width = zoomed ? Math.max(size.w, fit.w * 2) : fit.w;
  img.style.width = `${width}px`;
  img.style.height = `${Math.round(width * size.h / size.w)}px`;
  if (!zoomed) return;
  stage.scrollLeft = img.offsetLeft + at.x * img.offsetWidth - stage.clientWidth / 2;
  stage.scrollTop = img.offsetTop + at.y * img.offsetHeight - stage.clientHeight / 2;
}

function zoomPicture(at) {
  if (!PICTURE.size) return;
  PICTURE.zoomed = !PICTURE.zoomed;
  layPicture(at);
}

function stepPicture(by) {
  const { list, path } = PICTURE;
  if (list.length > 1) showPicture(list[(list.indexOf(path) + by + list.length) % list.length]);
}

function closePicture() {
  const box = el("picview"), video = box.querySelector("video");
  PICTURE.path = "";
  if (video) video.pause();
  box.close();
}

// The end of a drag is a click too, so `PICTURE.dragged` keeps it from zooming or closing. A press
// begun in a file, or in the text shown when it has no preview, counts as one, since selected text
// can be let go beside it.
el("picview").addEventListener("click", ev => {
  const b = ev.target.closest("[data-pic]"), act = b && b.dataset.pic;
  if (act === "close") closePicture();
  else if (act === "zoom") zoomPicture();
  else if (act === "prev" || act === "next") stepPicture(act === "next" ? 1 : -1);
  else if (act === "before" || act === "after") flipPicture(act);
  else if (act === "pick") showPicture(b.dataset.path);
  else if (act === "reveal") {
    // A toast that says it failed would sit under the viewer.
    const { path } = PICTURE;
    closePicture();
    revealPath(path);
  } else if (ev.target.matches(".picstage img")) {
    if (!PICTURE.dragged) zoomPicture({ x: ev.offsetX / ev.target.offsetWidth, y: ev.offsetY / ev.target.offsetHeight });
  } else if (!PICTURE.dragged && !ev.target.closest(".picfile, .picnone, .picdock, .pictools")) closePicture();
});

/* Puts the reason in place of a video that cannot be played. */
function videoFailed(ev) {
  if (ev.target.tagName === "VIDEO") ev.target.outerHTML = `<p>${VIDEO_UNSHOWN}</p>`;
}
// Capture phase, since a media error does not bubble.
for (const id of ["picview", "filepeek"]) el(id).addEventListener("error", videoFailed, true);

el("picview").addEventListener("pointerdown", ev => {
  PICTURE.dragged = !!ev.target.closest(".picfile, .picnone");
  const stage = ev.target.closest(".picstage.zoomed");
  if (stage && ev.pointerType === "mouse" && ev.target.tagName === "IMG") PICTURE.drag = { stage, x: ev.clientX, y: ev.clientY, left: stage.scrollLeft, top: stage.scrollTop };
});
window.addEventListener("pointermove", ev => {
  const d = PICTURE.drag;
  if (!d) return;
  if (Math.hypot(ev.clientX - d.x, ev.clientY - d.y) > 4) PICTURE.dragged = true;
  d.stage.scrollLeft = d.left - (ev.clientX - d.x);
  d.stage.scrollTop = d.top - (ev.clientY - d.y);
});
for (const type of ["pointerup", "pointercancel"]) window.addEventListener(type, () => { PICTURE.drag = null; });
window.addEventListener("resize", () => { if (el("picview").open) layPicture(); });

// Capture phase, so no key reaches the board behind, where Escape stops the agent's turn.
document.addEventListener("keydown", ev => {
  if (!el("picview").open) return;
  ev.stopPropagation();
  // A video seeks with them, and with a modifier they select text.
  const held = ev.shiftKey || ev.altKey || ev.ctrlKey || ev.metaKey;
  const step = ev.target.tagName !== "VIDEO" && !held && { ArrowLeft: -1, ArrowRight: 1 }[ev.key];
  if (ev.key === "Escape" || shortcutIs("close", ev)) closePicture();
  else if (step && !PICTURE.zoomed) stepPicture(step);
  else if (ev.key === " " && PICTURE.source.both(PICTURE.path)) flipPicture(PICTURE.side === "after" ? "before" : "after");
  else return;
  ev.preventDefault();
}, true);
