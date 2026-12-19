"use strict";

// ---------------------------------------------------------------------------
// An attached picture over the whole window
// ---------------------------------------------------------------------------
const PICTURE = { path: "", list: [], size: null, zoomed: false, drag: null, dragged: false };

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

function pictureFrame(list) {
  const several = list.length > 1;
  return `<div class="picstage"></div>
    <div class="pictools">${picButton("zoom", "Zoom in or out")}${desktopCan("reveal") ? picButton("reveal", "Show the file in its folder") : ""}${picButton("close", "Close")}</div>
    ${several ? picButton("prev", "Previous picture", " side") + picButton("next", "Next picture", " side") : ""}
    <div class="picdock"><div class="piccap" aria-live="polite"></div>${several ? `<div class="picthumbs">${list.map(p =>
      `<button type="button" data-pic="pick" data-path="${esc(p)}" title="${esc(fileLabel(p))}" aria-label="${esc(fileLabel(p))}"><img src="${esc(dropUrl(p))}" alt=""></button>`).join("")}</div>` : ""}</div>`;
}

function openPicture(path, node = null) {
  hidePeek();
  const near = picturesNear(node), box = el("picview");
  PICTURE.list = near.includes(path) ? near : [path];
  box.innerHTML = pictureFrame(PICTURE.list);
  if (!box.open) box.showModal();
  // Else the first button takes the focus, and shows it.
  box.focus();
  return showPicture(path);
}

async function showPicture(path) {
  const box = el("picview");
  Object.assign(PICTURE, { path, size: null, zoomed: false });
  for (const b of box.querySelectorAll("[data-pic=pick]")) {
    b.setAttribute("aria-current", String(b.dataset.path === path));
    if (b.dataset.path === path) b.scrollIntoView({ block: "nearest", inline: "nearest" });
  }
  const [look, size] = await Promise.all([fileLook(path), loadPicture(path)]);
  if (PICTURE.path !== path || !box.open) return;
  PICTURE.size = size;
  box.querySelector(".piccap").innerHTML = `<b>${esc(fileLabel(path))}</b><span>${fileFacts(look, size)}</span>`;
  box.querySelector(".picstage").innerHTML = size
    ? `<img src="${esc(dropUrl(path))}" alt="${esc(fileLabel(path))}" draggable="false">`
    : `<p>${look && look.gone ? FILE_GONE : PICTURE_UNSHOWN}</p>`;
  layPicture();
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
  PICTURE.path = "";
  el("picview").close();
}

// The end of a drag is a click too, so `PICTURE.dragged` keeps it from zooming or closing.
el("picview").addEventListener("click", ev => {
  const b = ev.target.closest("[data-pic]"), act = b && b.dataset.pic;
  if (act === "close") closePicture();
  else if (act === "zoom") zoomPicture();
  else if (act === "prev" || act === "next") stepPicture(act === "next" ? 1 : -1);
  else if (act === "pick") showPicture(b.dataset.path);
  else if (act === "reveal") {
    // A toast that says it failed would sit under the viewer.
    const { path } = PICTURE;
    closePicture();
    revealPath(path);
  } else if (ev.target.matches(".picstage img")) {
    if (!PICTURE.dragged) zoomPicture({ x: ev.offsetX / ev.target.offsetWidth, y: ev.offsetY / ev.target.offsetHeight });
  } else if (!PICTURE.dragged && !ev.target.closest(".picdock, .pictools")) closePicture();
});

el("picview").addEventListener("pointerdown", ev => {
  PICTURE.dragged = false;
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
  const step = { ArrowLeft: -1, ArrowRight: 1 }[ev.key];
  if (ev.key === "Escape" || shortcutIs("close", ev)) closePicture();
  else if (step && !PICTURE.zoomed) stepPicture(step);
  else return;
  ev.preventDefault();
}, true);
