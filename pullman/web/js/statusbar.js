"use strict";

// ---------------------------------------------------------------------------
// The status bar: one line along the window's bottom edge, under every view. The machine is one
// unit at its left, and each AI provider one unit of the same width at its right, so another
// provider adds a unit and nothing else moves.
// ---------------------------------------------------------------------------
// The provider whose every limit shows above its unit, or null.
let SB_HOVER = null;
let SB_HOVER_TIMER = 0;
const SB_HOVER_DELAY_MS = 120;

function startStatusbar() {
  el("statusbar").hidden = false;
  const accts = el("accounts");
  accts.addEventListener("mouseover", ev => {
    const unit = ev.target.closest("[data-unit]");
    if (!unit || ACCOUNT_OPEN || SB_HOVER === unit.dataset.unit) return;
    clearTimeout(SB_HOVER_TIMER);
    SB_HOVER_TIMER = setTimeout(() => sbHover(unit.dataset.unit), SB_HOVER ? 0 : SB_HOVER_DELAY_MS);
  });
  accts.addEventListener("mouseout", ev => {
    const to = ev.relatedTarget instanceof Element ? ev.relatedTarget.closest("[data-unit]") : null;
    if (!to) { clearTimeout(SB_HOVER_TIMER); sbHover(null); }
  });
  // The list a click opens takes the place of the hover card.
  accts.addEventListener("click", () => { clearTimeout(SB_HOVER_TIMER); sbHover(null); }, true);
  accts.addEventListener("focusin", ev => {
    const unit = ev.target.closest("[data-unit]");
    if (unit && !ACCOUNT_OPEN && ev.target.matches(":focus-visible")) sbHover(unit.dataset.unit);
  });
  accts.addEventListener("focusout", () => sbHover(null));
  window.addEventListener("resize", sbFit);
}

/* Shows provider `id`'s every limit above its unit, or hides the card with null. */
function sbHover(id) {
  SB_HOVER = id;
  const card = el("sb-hover");
  const unit = id && el("accounts").querySelector(`[data-unit="${CSS.escape(id)}"]`);
  const html = unit ? accountHoverHTML(id) : "";
  if (!html) { card.hidden = true; SB_HOVER = null; return; }
  card.innerHTML = html;
  card.hidden = false;
  tickAges();
  const at = unit.getBoundingClientRect(), width = card.getBoundingClientRect().width;
  card.style.bottom = `${innerHeight - at.top + 6}px`;
  card.style.left = `${Math.max(8, Math.min(at.right - width, innerWidth - width - 8))}px`;
}

/* Drops the account names when the units and the machine no longer fit on one line. The marks
   still tell the providers apart, and the names are in the hover card and the list. */
function sbFit() {
  const bar = el("statusbar");
  if (bar.hidden) return;
  bar.classList.remove("tight");
  // The machine's words shrink before the bar overflows, so a cut word counts as out of width too.
  const cut = [...bar.querySelectorAll(".sbmach, .machinesum, .machinesum .alert")].some(n => n.scrollWidth > n.clientWidth + 1);
  if (bar.scrollWidth > bar.clientWidth + 1 || cut) bar.classList.add("tight");
}

/* Fits both halves to the window after either is drawn, and keeps an open hover card current. */
function renderStatusbar() {
  if (SB_HOVER) sbHover(SB_HOVER);
  sbFit();
}
