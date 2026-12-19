"use strict";

/* --- changed files shown as they look ------------------------------------------
   Pictures, videos and PDFs in the Files changed tab. A file carries `before` and `after`,
   the versions on either side of the change, as `{ path, blob, size }`. */

// The suffixes the server's `PREVIEW_TYPES` knows, by how the page shows them.
const PREVIEW_KINDS = {
  image: /\.(?:png|jpe?g|gif|webp|avif|bmp|ico|svg|hei[cf]|tiff?)$/i,
  video: /\.(?:mp4|m4v|mov|webm)$/i,
  pdf: /\.pdf$/i,
};
// The server's `BLOB_MAX_BYTES`.
const PREVIEW_MAX_BYTES = 40e6;
// The tallest a picture is drawn in a card.
const PREVIEW_MAX_H = 560;
// A file in Git LFS holds only this pointer in the repository, so its text diff is shown.
const LFS_POINTER = /^[ +-]version https:\/\/git-lfs\.github\.com\/spec\//m;
// Each version's size in pixels once it loaded, by blob, so a redraw keeps its room.
const PREVIEW_SIZES = new Map();

const kindOf = path => Object.keys(PREVIEW_KINDS).find(kind => PREVIEW_KINDS[kind].test(path)) || "";
const sameContent = f => !!(f.before && f.after && f.before.blob === f.after.blob);

/* The versions of `f` to show, each with its `side`. Only the new one when both hold the same,
   and none for a file that is not shown as it looks. */
function previewSides(f) {
  const kind = kindOf(f.path);
  if (!kind || (f.patch && LFS_POINTER.test(f.patch))) return [];
  return ["before", "after"].filter(side => f[side] && f[side].size && kindOf(f[side].path) === kind && !(side === "before" && sameContent(f)))
    .map(side => ({ ...f[side], side }));
}
const showsCode = f => !!f.rows && FILES_UI.code.has(f.path);
const showsPreview = f => previewSides(f).length > 0 && !showsCode(f);
const shownSide = path => FILES_UI.side.get(path) || "after";

const versionUrl = v => v.url || `${API}pr-file?${new URLSearchParams({ number: PR_FILES.number, path: v.path, blob: v.blob })}`;

function filesOnGitHub() {
  const pr = prByNumber(PRVIEW);
  return extLink(pr && safeHref(pr.url) ? `${pr.url}/files` : "", "", "Open it on GitHub ↗");
}

/* What happened to `f`, as a word and its tone. */
function fileWord(f) {
  if (f.status === "added" || f.status === "copied") return ["New", "ok"];
  if (f.status === "removed") return ["Deleted", "bad"];
  if (sameContent(f)) return [f.status === "renamed" ? "Renamed" : "Mode changed", "mut"];
  return ["Changed", "mut"];
}

/* The size of `f` in pixels, as far as it loaded, and in bytes. Both sides where they differ. */
function fileChange(f) {
  const sides = sameContent(f) ? [f.after] : [f.before, f.after].filter(Boolean);
  const change = of => [...new Set(sides.map(of).filter(Boolean))].join(" → ");
  const pixels = v => (PREVIEW_SIZES.has(v.blob) ? `${PREVIEW_SIZES.get(v.blob).w} × ${PREVIEW_SIZES.get(v.blob).h}` : "");
  return [change(pixels), change(v => fileSize(v.size))].filter(Boolean).join(" · ");
}

/* A card's line counts, or for a file shown without them what happened to it and its size. */
function fileStat(f) {
  if (!(f.before || f.after) || (f.rows && !showsPreview(f))) return diffStat(f) + diffBlocks(f);
  const [word, tone] = fileWord(f);
  return `<span class="pvfword t-${tone}">${word}</span><span class="pvfsize">${esc(fileChange(f))}</span>`;
}
function fileTreeStat(f) {
  if (f.rows || !(f.before || f.after)) return diffStat(f);
  const [word, tone] = fileWord(f);
  return `<span class="pvfword t-${tone}">${word.toLowerCase()}</span>`;
}

function previewSwitch(path, act, now, choices) {
  return `<span class="pvseg">${choices.map(([to, label]) => `<button class="rbtn tiny" data-pvf="${act}" data-path="${esc(path)}" data-to="${to}"
    aria-pressed="${to === now}">${label}</button>`).join("")}</span>`;
}
const SIDES = [["before", "Before"], ["after", "After"]];

/* The switches in a card's header: an SVG's Picture and Code, and Before and After where one
   lies on the other. */
function previewTools(f) {
  const sides = previewSides(f);
  if (!sides.length) return "";
  const code = f.rows ? previewSwitch(f.path, "code", showsCode(f) ? "code" : "look", [["look", kindOf(f.path) === "pdf" ? "Document" : "Picture"], ["code", "Code"]]) : "";
  return code + (sides.length > 1 && !showsCode(f) && FILES_UI.mode !== "split" ? previewSwitch(f.path, "side", shownSide(f.path), SIDES) : "");
}

/* The style that gives a picture of `size` its room, within the card and never above its own size. */
function previewRoom(size) {
  const { w } = fitPicture(size, Infinity, PREVIEW_MAX_H);
  return `width:min(100%, ${w}px);aspect-ratio:${size.w}/${size.h}`;
}

function previewMedia(v) {
  const kind = kindOf(v.path), url = esc(versionUrl(v)), name = esc(v.path);
  if (v.size > PREVIEW_MAX_BYTES) return `<p class="pvunshown">${fileSize(v.size)} is too large to show here. ${filesOnGitHub()}</p>`;
  if (kind === "pdf") return `<iframe class="pvpdf" src="${url}" title="${name}" loading="lazy"></iframe>`;
  const size = PREVIEW_SIZES.get(v.blob);
  return `<div class="pvmedia${size ? "" : " waiting"}" data-blob="${esc(v.blob)}" data-media="${esc(`${v.side} ${v.blob} ${v.path}`)}"${size ? ` style="${previewRoom(size)}"` : ""}>${
    kind === "video" ? `<video src="${url}" controls playsinline preload="metadata"></video>`
      : `<img src="${url}" alt="${name}, ${v.side} the change" loading="lazy" draggable="false" data-pvf="picture" data-side="${v.side}">`}</div>`;
}

/* The versions of `f`: one on the other in the unified view, so switching moves nothing, and
   next to each other in the split view. */
function previewBody(f) {
  const sides = previewSides(f), one = sides.length < 2;
  if (!one && FILES_UI.mode === "split") {
    return `<div class="pvpair">${sides.map(v => `<figure><figcaption class="t-${v.side === "before" ? "bad" : "ok"}">${v.side === "before" ? "Before" : "After"}</figcaption>
      <div class="pvstage">${previewMedia(v)}</div></figure>`).join("")}</div>`;
  }
  return `<div class="pvstage">${sides.map(v => `<div class="pvlayer${one || v.side === shownSide(f.path) ? " on" : ""}" data-side="${v.side}">${previewMedia(v)}</div>`).join("")}</div>`;
}

/* Why `f` has no diff and is not shown either. */
function fileNote(f) {
  if (f.status === "renamed" && !f.additions && !f.deletions && (!f.after || sameContent(f))) return "Renamed without changes.";
  if (!(f.before || f.after)) return "GitHub shows no diff for this file. It is binary or too large.";
  if (f.additions + f.deletions) return "This diff is too large to show here.";
  if (sameContent(f)) return "Only the file's mode changed.";
  return (f.after || f.before).size ? "This file is binary, so it has no diff to show." : "This file is empty.";
}

/* Runs `change` on something in a card of the diff column. What the reader looks at stays where
   it is when the card starts above it. */
function holdDiffScroll(node, change) {
  const card = node.closest(".pvfile"), diffs = node.closest(".pvdiffs");
  const above = card && diffs && card.offsetTop - diffs.offsetTop < diffs.scrollTop;
  const was = above ? card.offsetHeight : 0;
  change();
  if (above) diffs.scrollTop += card.offsetHeight - was;
}

/* A picture or video loaded, so its card gives it its room and says its size. */
function previewLoaded(ev) {
  const media = ev.target.closest && ev.target.closest(".pvmedia");
  if (!media) return;
  const { blob } = media.dataset, el = ev.target;
  // An SVG that names no size has none in some browsers.
  const size = { w: el.naturalWidth || el.videoWidth || 300, h: el.naturalHeight || el.videoHeight || 300 };
  if (media.classList.contains("waiting")) {
    holdDiffScroll(media, () => {
      media.classList.remove("waiting");
      media.style.cssText = previewRoom(size);
    });
  }
  if (PREVIEW_SIZES.has(blob)) return;
  PREVIEW_SIZES.set(blob, size);
  const card = media.closest(".pvfile");
  const f = PR_FILES && PR_FILES.files && PR_FILES.files.find(x => x.path === card.dataset.file);
  if (f) card.querySelector(".pvfsize").textContent = fileChange(f);
}

function previewFailed(ev) {
  const media = ev.target.closest && ev.target.closest(".pvmedia");
  if (!media) return;
  holdDiffScroll(media, () => {
    media.outerHTML = `<p class="pvunshown">This ${ev.target.tagName === "VIDEO" ? "video" : "picture"} could not be shown. GitHub did not send it, or this browser does not know its format. ${filesOnGitHub()}</p>`;
  });
}

/* Runs `redraw`, which replaces the cards, and puts the pictures and videos they held back, so
   none blinks and a video plays on. */
function keepPreviews(pane, redraw) {
  const held = new Map([...pane.querySelectorAll(".pvmedia:not(.waiting)")].map(n => [n.dataset.media, n]));
  const playing = [...held.values()].map(n => n.querySelector("video")).filter(v => v && !v.paused);
  redraw();
  for (const n of pane.querySelectorAll(".pvmedia")) if (held.has(n.dataset.media)) n.replaceWith(held.get(n.dataset.media));
  for (const video of playing) if (video.isConnected) video.play().catch(() => {});
}

/* Shows the other side of `path` where it lies, without a redraw. */
function flipPreview(card, path, side) {
  FILES_UI.side.set(path, side);
  for (const n of card.querySelectorAll(".pvlayer")) {
    n.classList.toggle("on", n.dataset.side === side);
    const video = side !== n.dataset.side && n.querySelector("video");
    if (video) video.pause();
  }
  for (const b of card.querySelectorAll("[data-pvf=side]")) b.setAttribute("aria-pressed", String(b.dataset.to === side));
}

/* Opens a changed picture over the whole window, with the other ones of the pull request. */
function openChangedPicture(path, side) {
  const sides = new Map(PR_FILES.files.filter(f => kindOf(f.path) === "image" && fileMatches(f))
    .map(f => [f.path, previewSides(f).filter(v => v.size <= PREVIEW_MAX_BYTES)]).filter(([, found]) => found.length));
  const version = (p, want) => sides.get(p).find(v => v.side === want) || sides.get(p)[0];
  return openPicture(path, null, {
    list: [...sides.keys()],
    url: (p, want) => versionUrl(version(p, want)),
    name: p => p.split("/").pop(),
    look: async (p, want) => ({ size: version(p, want).size }),
    both: p => sides.get(p).length > 1,
  }, side);
}
