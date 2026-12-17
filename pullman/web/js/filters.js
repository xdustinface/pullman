"use strict";

// ---------------------------------------------------------------------------
// What the Pull requests and Issues tabs share: the sidebar of filters, and rows of two
// lines beside it
// ---------------------------------------------------------------------------

// How many values a group of filters shows before the rest fold behind "N more".
const FILTER_ROWS = 6;
// The groups that show every value.
const FILTER_ALL = new Set();

// The drawings `PV_GLYPH` lacks.
const FILTER_GLYPH = {
  sort: '<path d="M4.5 3v10M2 10.5 4.5 13 7 10.5M9 4h5M9 8h3.5M9 12h2"/>',
  group: '<path d="M2 3.5h12M5 8h9M5 12.5h9"/>',
  passed: '<circle cx="8" cy="8" r="6.25"/><path d="M5.2 8.2l2 2 3.6-4"/>',
  clock: '<circle cx="8" cy="8" r="6.25"/><path d="M8 4.5V8l2.3 1.6"/>',
  none: '<circle cx="8" cy="8" r="6.25" stroke-dasharray="2.2 2.2"/>',
  conflict: '<path d="M8 2 14.5 13.5h-13z"/><path d="M8 6.5v3.2M8 11.6v.1"/>',
  person: '<circle cx="8" cy="5.5" r="2.75"/><path d="M2.75 13.5c.6-2.6 2.6-4 5.25-4s4.65 1.4 5.25 4"/>',
  people: '<circle cx="6" cy="5.5" r="2.5"/><path d="M1.5 13c.5-2.3 2.2-3.5 4.5-3.5s4 1.2 4.5 3.5"/><path d="M10.5 3.2a2.5 2.5 0 0 1 0 4.6M12.2 9.9c1.2.5 2 1.6 2.3 3.1"/>',
  low: '<path d="M8 2.5v10.5M4.5 9.5 8 13l3.5-3.5"/>',
  medium: '<path d="M3 8h10"/>',
  folder: '<path d="M1.75 3.75h4.5l1.5 1.75h6.5v7h-12.5z"/>',
};
const filterIcon = (glyph, tone = "") =>
  `<span class="fic${tone ? ` t-${tone}` : ""}">${pvIcon(FILTER_GLYPH[glyph] || PV_GLYPH[glyph])}</span>`;
const labelDot = color => `<i class="ldot"${/^[0-9a-f]{6}$/i.test(color || "") ? ` style="background:#${color}"` : ""}></i>`;

/* One group of the sidebar. Each pick is `{attrs, icon, name, count, on}`, where `attrs` says
   what a click does, and a `count` of null is not known yet. A picked one never folds away. */
function filterGroup(id, title, picks) {
  if (!picks.length) return "";
  const all = FILTER_ALL.has(id);
  const shown = all ? picks : picks.filter((p, i) => i < FILTER_ROWS || p.on);
  const folds = all ? picks.length > FILTER_ROWS : picks.length > shown.length;
  return `<section class="fgrp"${title ? ` aria-label="${esc(title)}"` : ""}>${title ? `<h4>${esc(title)}</h4>` : ""}`
    + shown.map(p => `<button class="fpick${p.count === 0 ? " zero" : ""}" ${p.attrs} aria-pressed="${!!p.on}">`
      + `<span class="fslot">${p.icon || ""}</span><span class="nm" title="${esc(p.name)}">${esc(p.name)}</span>`
      + `<span class="n">${p.count == null ? "" : Number(p.count).toLocaleString()}</span></button>`).join("")
    + (folds ? `<button class="fpick more" data-filter-all="${esc(id)}"><span class="fslot"></span><span class="nm">${
      all ? "Show fewer" : `${picks.length - shown.length} more`}</span></button>` : "")
    + `</section>`;
}

/* Draws a sidebar, and gives the focus back to the filter that had it. */
function writeFilters(host, html) {
  const had = document.activeElement && host.contains(document.activeElement) ? { ...document.activeElement.dataset } : null;
  issueWrite(host, html);
  if (!had) return;
  const same = [...host.querySelectorAll("button")].find(b => Object.keys(had).every(k => b.dataset[k] === had[k]));
  if (same) same.focus({ preventScroll: true });
}

/* A button of the bar over the list, such as the sort order. `attrs` says what it does. */
const barButton = (attrs, glyph, text, on = false) =>
  `<button class="fbtn${on ? " on" : ""}" ${attrs}>${filterIcon(glyph)}${esc(text)}</button>`;

/* One pull request or issue. Under its title go its author and `facts`, as HTML, and `side`
   holds what lines up at the right. */
function listRow({ attrs, cls = "", lead, title, full, number, labels, author, bot, facts, side }) {
  return `<div class="irow lrow${cls}" ${attrs}>${lead}
    <div class="lmain"><div class="l1"><span class="ittl" title="${esc(full)}">${title}</span><span class="lnum">#${number}</span>
      <span class="ilabs">${labels.map(issueLabel).join("")}</span></div>
    <div class="l2">${pvAvatar(author, bot, "xs")}<b>${esc(author)}</b>${pvBot(bot)}${facts.filter(Boolean).map(f => `<i>·</i>${f}`).join("")}</div></div>
    ${side}</div>`;
}
const rowComments = n => `<span class="icm"${n ? ` title="${n} comment${n === 1 ? "" : "s"}"` : ""}>${n ? pvIcon(PV_GLYPH.comment) + n : ""}</span>`;

/* Opens or shuts the sidebar of a narrow window, where it lies over the list. */
function showFilterSide(open) {
  document.body.classList.toggle("fsideopen", open);
}

/* Handles a click on what both tabs share, or answers false. */
function filterClick(ev) {
  const all = ev.target.closest("[data-filter-all]");
  if (all) {
    if (!FILTER_ALL.delete(all.dataset.filterAll)) FILTER_ALL.add(all.dataset.filterAll);
    renderPulls();
    renderIssues();
    return true;
  }
  if (ev.target.closest("[data-filter-side]")) {
    showFilterSide(!document.body.classList.contains("fsideopen"));
    return true;
  }
  if (!ev.target.closest(".fside")) showFilterSide(false);
  return false;
}
