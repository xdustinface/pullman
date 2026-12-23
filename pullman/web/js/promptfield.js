"use strict";

// ---------------------------------------------------------------------------
// The prompt field: text with files in it.
//
// `<prompt-field>` stands in for a `<textarea>` where a prompt is written. It has the same
// `value`, `selectionStart` and `setSelectionRange`, and shows a file as a chip in the line.
// In `value` a chip is the quoted path the agent reads. A file still on its way has no path
// yet, so it counts as nothing until it lands.
// ---------------------------------------------------------------------------

// Where `store_drop` puts a file. Its names hold no character a shell would need quoted.
const DROP_PATH = String.raw`\/drops\/\d+-[0-9a-f]{8}\/[\w.-]*\w`;
const DROP_PATH_RE = new RegExp(`${DROP_PATH}$`);
const DROP_IN_TEXT_RE = new RegExp(String.raw`'[^'\n]*${DROP_PATH}'|[~/][^\s'"\x60()<>\[\]]*${DROP_PATH}`, "g");
const CHIP_IMAGE_RE = /\.(?:png|jpe?g|gif|webp|hei[cf]|tiff?)$/i;
// How long a file may take before its chip says how far along it is.
const CHIP_SLOW_MS = 250;
// A file this large counts its megabytes, since a percent would hardly move.
const CHIP_LARGE_BYTES = 20e6;
const UNDO_PAUSE_MS = 1000;
const UNDO_MAX = 100;

// Files attached from where they are, such as one copied in the Finder. Remembered, because
// nothing in such a path says it was attached rather than typed.
const ATTACHED_KEY = "board.attached";
const ATTACHED_MAX = 200;
let ATTACHED = null;
function attachedPaths() {
  if (!ATTACHED) {
    try { ATTACHED = JSON.parse(localStorage.getItem(ATTACHED_KEY) || "[]"); } catch (e) { /* no memory, then */ }
    if (!Array.isArray(ATTACHED)) ATTACHED = [];
  }
  return ATTACHED;
}

function noteAttached(path) {
  if (DROP_PATH_RE.test(path)) return;
  ATTACHED = [...attachedPaths().filter(p => p !== path), path].slice(-ATTACHED_MAX);
  try { localStorage.setItem(ATTACHED_KEY, JSON.stringify(ATTACHED)); } catch (e) { /* forgotten on reload */ }
}

/* The attached files `text` names, in order, as `{ start, end, path }`. The bounds take in
   the quotes around a path. */
function attachedIn(text) {
  const found = [...text.matchAll(DROP_IN_TEXT_RE)].map(m => (
    { start: m.index, end: m.index + m[0].length, path: m[0].replace(/^'|'$/g, "") }));
  for (const path of attachedPaths()) {
    const raw = shellQuote(path);
    for (let at = text.indexOf(raw); at >= 0; at = text.indexOf(raw, at + raw.length)) {
      const end = at + raw.length;
      // Part of a longer path is another file.
      if (!/[\w/.~-]/.test(text[at - 1] || "") && !/^(?:[\w/-]|\.\w)/.test(text.slice(end))) found.push({ start: at, end, path });
    }
  }
  found.sort((a, b) => a.start - b.start || b.end - a.end);
  return found.filter((f, i) => !found.slice(0, i).some(o => o.end > f.start));
}

/* A file's name as its chip shows it. A pasted picture's name says only when that was. */
function fileLabel(path) {
  const name = path.slice(path.lastIndexOf("/") + 1);
  const pasted = /^pasted-\d{4}-\d\d-\d\d-(\d\d)(\d\d)\d\d\.\w+$/.exec(name);
  return pasted ? `Screenshot ${pasted[1]}:${pasted[2]}` : name;
}

const chipSvg = d => `<svg class="fcicon" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.3" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${d}</svg>`;
const CHIP_FILE_SVG = chipSvg(`<path d="M9.2 1.8H4.5c-.6 0-1 .4-1 1v10.4c0 .6.4 1 1 1h7c.6 0 1-.4 1-1V5.1z"/><path d="M9.2 1.8v3.3h3.3M5.8 8.2h4.4M5.8 10.8h3"/>`);
const CHIP_IMAGE_SVG = chipSvg(`<rect x="2" y="3" width="12" height="10" rx="1.2"/><circle cx="5.6" cy="6.4" r="1.1"/><path d="M2.4 11.6l3.3-2.7 2.2 1.7 2.7-2.9 3 3.1"/>`);

// Only a picture the board stored can be shown in a chip.
const showsImage = path => !FIXTURE && DROP_PATH_RE.test(path) && CHIP_IMAGE_RE.test(path);

/* The address of `route` for the file at `path`, on the board that stored it. A prompt written on
   one repo's page can go to another's, and its files stay in the first one's state directory. */
function dropUrl(path, route = "drop") {
  const name = path.split("/drops/")[0].split("/").pop();
  const other = HOSTED && name !== HOSTED.name && knownRepos().some(b => b.name === name && b.running);
  return `${other ? repoUrl(name, "api/") : API}${route}?${new URLSearchParams({ path })}`;
}

const chipIcon = name => (CHIP_IMAGE_RE.test(name) ? CHIP_IMAGE_SVG : CHIP_FILE_SVG);

/* The inside of a chip. A long name is cut in the middle, since its end tells two files apart. */
function chipInner(label, path = "", note = "") {
  const cut = Math.max(0, label.length - 10);
  const icon = showsImage(path) ? `<img src="${esc(dropUrl(path))}" alt="">` : chipIcon(path || label);
  return `${icon}<span class="fcname"><span>${esc(label.slice(0, cut))}</span><span>${esc(label.slice(cut))}</span></span>${note}`;
}

/* `html` with every attached file it names drawn as a chip. `html` must be built from
   `esc`-ed text, as for `linkPaths`. With `open` a click on a chip opens its picture, or shows
   any other file where it lies. */
function chipPaths(html, open = false) {
  const acts = path => {
    const act = !open ? "" : showsImage(path) ? "picture" : desktopCan("reveal") ? "reveal" : "";
    return act && ` role="${act === "picture" ? "button" : "link"}" tabindex="0" data-agact="${act}" data-path="${esc(path)}"`;
  };
  return html.split(/(<[^>]*>)/).map((part, i) => {
    if (i % 2 || !part) return part;
    const text = unesc(part), files = attachedIn(text);
    if (!files.length) return part;
    let at = 0, out = "";
    for (const { start, end, path } of files) {
      out += `${esc(text.slice(at, start))}<span class="filechip" data-file="${esc(path)}"${acts(path)}>${chipInner(fileLabel(path), path)}</span>`;
      at = end;
    }
    return out + esc(text.slice(at));
  }).join("");
}

/* `text` with each attached file it names as its label, for a place that can hold no chip. */
function labelPaths(text) {
  let at = 0, out = "";
  for (const { start, end, path } of attachedIn(text)) {
    out += text.slice(at, start) + fileLabel(path);
    at = end;
  }
  return out + text.slice(at);
}

// ---------------------------------------------------------------------------
// The field's contents
// ---------------------------------------------------------------------------
// `raw` is what the chip stands for in `value`, so reading a text back never changes it.
const chipHTML = (path, raw, id = "") =>
  `<span class="filechip" contenteditable="false" data-chip="${esc(id)}" data-file="${esc(path)}" data-raw="${esc(raw)}">${chipInner(fileLabel(path), path)}</span>`;

/* `text` as a field shows it, with the files it names as chips. With `uploads` only the files
   the board stored are chips, and any other path stays text. */
function promptHTML(text, uploads = false) {
  // An element for each line break. WebKit puts no caret after one that is part of a text.
  const plain = part => esc(part).replace(/\n/g, "<br>");
  let at = 0, out = "";
  for (const { start, end, path } of attachedIn(text)) {
    if (uploads && !DROP_PATH_RE.test(path)) continue;
    out += plain(text.slice(at, start)) + chipHTML(path, text.slice(start, end));
    at = end;
  }
  return out + plain(text.slice(at));
}

// A file put in here on this page, as a step of the undo history holds it. Its path can come later.
const CHIP_MARK_RE = /\u0001(\d+)\u0002/;
const chipMark = id => `\u0001${id}\u0002`;

const isChip = node => !!node.dataset && node.dataset.chip !== undefined;

/* What `node` holds, as text. With `marks` a file with a chip id is that id's mark, whether or
   not it has landed. */
function fieldText(node, marks = false) {
  let out = "";
  for (const n of node.childNodes) {
    if (n.nodeType === 3) out += n.data;
    else if (isChip(n)) out += marks && n.dataset.chip ? chipMark(n.dataset.chip) : n.dataset.raw || "";
    else if (n.nodeName === "BR") out += "\n";
    else {
      // The browser starts a block only for a new line.
      if (out && !out.endsWith("\n") && /^(?:DIV|P)$/.test(n.nodeName)) out += "\n";
      out += fieldText(n, marks);
    }
  }
  return out.replace(/\u00a0/g, " ");
}

/* The place in `node` that `offset` characters of its text come before, as a range's
   container and offset. `offset` is an object counted down as the text passes. */
function fieldPoint(node, offset) {
  for (let i = 0; i < node.childNodes.length; i++) {
    const n = node.childNodes[i];
    if (n.nodeType === 3 && offset.left <= n.data.length) return [n, offset.left];
    if (n.nodeType === 3) { offset.left -= n.data.length; continue; }
    if (!offset.left) return [node, i];
    if (isChip(n) || n.nodeName === "BR") {
      offset.left = Math.max(0, offset.left - (isChip(n) ? (n.dataset.raw || "").length : 1));
      if (!offset.left) return [node, i + 1];
      continue;
    }
    const inside = fieldPoint(n, offset);
    if (inside) return inside;
  }
  return null;
}

/* Returns the row on screen that each of the caret positions `points` in `field` sits on,
   counting the rows a long line wraps into. */
function textRowTops(field, points) {
  const line = parseFloat(getComputedStyle(field).lineHeight), size = field.value.length;
  return points.map(p => {
    // The character after the caret says its row, since the browser draws a caret where a line
    // wraps on the lower one. The last character says it at the end.
    const from = p < size ? p : Math.max(0, p - 1), range = field.rangeOf(from, from + 1);
    // Both ends fall after a chip that ends the text, and an empty range has no box.
    const chip = range.collapsed && range.startContainer.childNodes[range.startOffset - 1];
    if (chip) range.selectNode(chip);
    const box = range.getBoundingClientRect();
    return Math.floor((box.top + box.bottom) / 2 / line);
  });
}

// ---------------------------------------------------------------------------
// Files on their way
// ---------------------------------------------------------------------------
// The files put into a field on this page, by chip id, as `{ file, field, state, done, error, path }`.
// `state` is "sending", "failed" or "landed". A chip an undo brings back finds its file here.
const CHIPS = new Map();
let CHIP_SEQ = 0;

function chipNote(c) {
  if (c.state === "failed") return `<span class="fcnote">Did not arrive</span><button type="button" class="fcretry" data-chipact="retry">Retry</button>`;
  if (c.state !== "sending" || !c.slow) return "";
  // Never all of it, since the board still has to write the file.
  const share = Math.min(.99, c.done);
  return `<span class="fcnote">${c.file.size > CHIP_LARGE_BYTES
    ? `${Math.floor(share * c.file.size / 1e6)} of ${fileSize(c.file.size)}` : `${Math.floor(share * 100)}%`}</span>`;
}

function fileSize(bytes) {
  if (bytes < 1000) return `${bytes} B`;
  if (bytes < 1e6) return `${Math.round(bytes / 1000)} KB`;
  return `${(bytes / 1e6).toFixed(bytes < 1e7 ? 1 : 0)} MB`;
}

const chipName = file => (!file.name || file.name === "image.png" ? "Screenshot" : file.name);

/* Brings the file of chip `id` to the board. */
async function sendChip(id) {
  const c = CHIPS.get(id);
  const stop = new AbortController();
  Object.assign(c, { state: "sending", done: 0, error: "", slow: false, stop });
  setTimeout(() => { c.slow = true; c.field.drawChip(id); }, CHIP_SLOW_MS);
  c.field.drawChip(id);
  try {
    const path = await sendFile(c.file, { signal: stop.signal, onProgress: done => { c.done = done; c.field.drawChip(id); } });
    landChip(id, path);
  } catch (err) {
    Object.assign(c, { state: "failed", error: err.message });
    c.field.drawChip(id);
    c.field.filesMoved();
  }
}

function landChip(id, path) {
  const c = CHIPS.get(id);
  noteAttached(path);
  Object.assign(c, { state: "landed", path, file: null });
  c.field.drawChip(id);
  // The text has the file's path now, so whatever keeps or reads the text looks again.
  // `landed` tells this from typing, and is what the text has for the file.
  if (c.field.chip(id)) c.field.dispatchEvent(Object.assign(new Event("input", { bubbles: true }), { landed: shellQuote(path) }));
  c.field.filesMoved();
}

class PromptField extends HTMLElement {
  connectedCallback() {
    if (this.wired) { document.addEventListener("selectionchange", this.onSelection); return; }
    this.wired = true;
    this.caret = null;
    this.held = null;
    this.past = [];
    this.future = [];
    this.setAttribute("contenteditable", "true");
    this.setAttribute("role", "textbox");
    this.setAttribute("aria-multiline", "true");
    this.placeholder = this.placeholder;
    this.value = this.textContent;
    // What it was drawn with, as a text box has it.
    this.defaultValue = this.value;
    this.addEventListener("beforeinput", ev => this.beforeInput(ev));
    this.addEventListener("input", ev => { if (!ev.isComposing) this.settle(ev.inputType); });
    this.addEventListener("compositionstart", () => { this.keepCaret(); this.composing = true; });
    this.addEventListener("compositionend", () => { this.composing = false; this.settle("insertText"); });
    this.addEventListener("keydown", ev => this.undoKey(ev));
    this.addEventListener("copy", ev => this.copyOut(ev));
    this.addEventListener("cut", ev => { if (this.copyOut(ev)) this.insertHTML(""); });
    this.addEventListener("click", ev => this.chipClick(ev));
    mountPathTarget(this, () => {});
    this.addEventListener("paste", ev => {
      // Files were taken by the path target.
      if (ev.defaultPrevented) return;
      ev.preventDefault();
      this.insert(ev.clipboardData.getData("text/plain").replace(/\r\n?/g, "\n"));
    });
    this.onSelection = () => { this.range(); this.markCaret(); };
    document.addEventListener("selectionchange", this.onSelection);
  }

  disconnectedCallback() {
    document.removeEventListener("selectionchange", this.onSelection);
    // A redraw can take the field out and put it back at once, which must not stop its files.
    queueMicrotask(() => {
      if (this.isConnected) return;
      // Before the uploads stop, since a stopped one would send what was held.
      this.release();
      this.stopSending(() => true);
    });
  }

  // The last line break only holds the caret's line open.
  contents(marks) {
    const text = fieldText(this, marks);
    return this.lastChild && this.lastChild.nodeName === "BR" ? text.slice(0, -1) : text;
  }

  get placeholder() { return this.getAttribute("placeholder") || ""; }

  // Also the field's name to a screen reader.
  set placeholder(words) {
    this.setAttribute("placeholder", words);
    this.setAttribute("aria-label", words);
  }

  get value() { return this.contents(false); }

  // Starts a new undo history, as a text box does.
  set value(text) {
    const here = this.selected();
    this.show(String(text == null ? "" : text));
    this.dropHistory();
    // At the end, as in a text box. The browser would leave it at the start. A selection elsewhere
    // stays there, since moving it here would take the focus along.
    if (here) this.setSelectionRange(this.value.length, this.value.length);
  }

  /* Puts `text` and a blank line ahead of what is in here, and keeps the files that are not in
     the text yet. Starts a new undo history. */
  putAhead(text) {
    const rest = this.contents(true), here = this.selected(), caret = this.range() && this.selectionStart;
    const ahead = rest.trim() ? `${text}\n\n` : text;
    this.show(rest.trim() ? ahead + rest : text);
    this.dropHistory();
    if (caret === null) return;
    const moved = this.rangeOf(ahead.length + caret, ahead.length + caret);
    if (here) this.select(moved); else this.caret = moved;
  }

  /* Draws `text`, which can hold the marks of `contents(true)`. */
  show(text) {
    const uploads = this.hasAttribute("data-upload-only");
    this.innerHTML = text.split(CHIP_MARK_RE).map((part, i) => (i % 2 ? chipHTML("", "", part) : promptHTML(part, uploads))).join("")
      + (text.endsWith("\n") ? "<br>" : "");
    this.caret = null;
    this.now = null;
    this.settle();
  }

  // -- the caret ----------------------------------------------------------

  /* Whether the page's selection is in here. It can be elsewhere while `caret` is remembered. */
  selected() {
    const at = getSelection();
    return !!at && !!at.rangeCount && this.contains(at.anchorNode);
  }

  /* The caret's range: where it is, or where it last was while the focus is elsewhere. Null
     when it was never in here or its place is gone. */
  range() {
    if (this.selected()) {
      this.caret = getSelection().getRangeAt(0).cloneRange();
      // A selection that ends inside a chip takes all of it.
      const chipAt = node => (node.nodeType === 3 ? node.parentNode : node).closest("[data-chip]");
      const from = chipAt(this.caret.startContainer), to = chipAt(this.caret.endContainer);
      if (from) this.caret.setStartBefore(from);
      if (to) this.caret.setEndAfter(to);
    }
    return this.caret && this.contains(this.caret.startContainer) ? this.caret : null;
  }

  offsetOf(container, offset) {
    const before = document.createRange();
    before.setStart(this, 0);
    before.setEnd(container, offset);
    return fieldText(before.cloneContents()).length;
  }

  get selectionStart() { const r = this.range(); return r ? this.offsetOf(r.startContainer, r.startOffset) : this.value.length; }

  get selectionEnd() { const r = this.range(); return r ? this.offsetOf(r.endContainer, r.endOffset) : this.value.length; }

  rangeOf(start, end) {
    const range = document.createRange();
    range.setStart(...(fieldPoint(this, { left: start }) || [this, this.childNodes.length]));
    range.setEnd(...(fieldPoint(this, { left: end }) || [this, this.childNodes.length]));
    return range;
  }

  setSelectionRange(start, end) { this.select(this.rangeOf(start, end)); }

  // Only remembered while the caret is elsewhere, so the reader keeps typing there.
  select(range) {
    this.caret = range;
    const at = getSelection();
    if (document.activeElement === this || (at.rangeCount && this.contains(at.anchorNode))) {
      at.removeAllRanges();
      at.addRange(range);
    }
    this.markCaret();
  }

  /* Marks the chip the caret is beside when no text is there to hold it. WebKit draws a caret
     in the wrong place without text, so the marked chip draws it instead. */
  markCaret() {
    for (const node of this.chips()) delete node.dataset.caret;
    const at = getSelection(), r = at && at.rangeCount ? at.getRangeAt(0) : null;
    if (!r || !r.collapsed || !this.contains(r.startContainer)) return;
    const nodes = [...this.childNodes], empty = n => n.nodeType === 3 && !n.data;
    let to = r.startOffset;
    if (r.startContainer !== this) {
      if (!empty(r.startContainer)) return;
      to = nodes.indexOf(r.startContainer);
    }
    const before = nodes.slice(0, to).reverse().find(n => !empty(n)), after = nodes.slice(to).find(n => !empty(n));
    if ([before, after].some(n => n && n.nodeType === 3)) return;
    // Between two chips the second one draws it, since it can be on the next row.
    if (after && isChip(after)) after.dataset.caret = "before";
    else if (before && isChip(before)) before.dataset.caret = "after";
  }

  /* Has the caret drawn again where it is. WebKit leaves it behind when a chip before it
     changes its width. Selecting anew would end a composition or take the focus. */
  redrawCaret() {
    const at = getSelection();
    if (this.composing || document.activeElement !== this || !at.rangeCount || !this.contains(at.anchorNode)) return;
    const range = at.getRangeAt(0);
    if (range.collapsed) this.select(range);
  }

  // The browser would put the caret at the start, where a text box puts it back.
  focus(options) {
    const size = this.value.length, range = (this.range() || this.rangeOf(size, size)).cloneRange();
    super.focus(options);
    this.select(range);
  }

  // -- editing ------------------------------------------------------------

  /* Types `text` over the selection, with the files it names as chips. */
  insert(text) { this.insertHTML(promptHTML(text, this.hasAttribute("data-upload-only"))); }

  /* Puts `html` in place of the selection. An undo puts the caret back at `caret`. */
  insertHTML(html, caret = this.selectionStart) {
    this.keepCaret(caret);
    if (document.activeElement !== this) this.focus();
    const size = this.value.length, range = this.range() || this.rangeOf(size, size);
    range.deleteContents();
    const added = range.createContextualFragment(html);
    const last = added.lastChild;
    range.insertNode(added);
    range.collapse(false);
    // Joins the text around it again, and drops empty pieces.
    this.normalize();
    // A line break at the end opens a line only with something after it.
    if (last && last.nodeName === "BR" && last === this.lastChild) last.after(document.createElement("br"));
    this.select(range);
    this.dispatchEvent(new Event("input", { bubbles: true }));
  }

  /* Notes where an undo of the edit about to happen puts the caret back. */
  keepCaret(caret = this.selectionStart) { if (this.now) this.now.caret = caret; }

  /* Keeps the field to plain text and chips. */
  beforeInput(ev) {
    // A composition is one edit, noted where it started.
    if (!this.composing) this.keepCaret();
    if (/^(?:format|history|insertFromDrop$|insertParagraph$|insertLineBreak$)/.test(ev.inputType)) ev.preventDefault();
    // WebKit asks once for each of its own steps, and all of them are one press here.
    if (/^history/.test(ev.inputType) && !this.stepped) {
      this.stepped = true;
      setTimeout(() => { this.stepped = false; });
      this.step(ev.inputType === "historyUndo");
    }
    if (/^insert(?:Paragraph|LineBreak)$/.test(ev.inputType)) this.insert("\n");
    // Chrome would take a line break along with a chip at the start of its line.
    const chip = ev.inputType === "deleteContentBackward" ? this.chipBefore() : null;
    if (chip) { ev.preventDefault(); this.removeChip(chip); }
    if (ev.inputType === "insertFromDrop" && ev.dataTransfer) {
      const at = ev.getTargetRanges()[0];
      if (at) this.setSelectionRange(this.offsetOf(at.startContainer, at.startOffset), this.offsetOf(at.endContainer, at.endOffset));
      this.insert(ev.dataTransfer.getData("text/plain"));
    }
  }

  copyOut(ev) {
    const range = this.range();
    if (!range || range.collapsed) return false;
    ev.preventDefault();
    ev.clipboardData.setData("text/plain", fieldText(range.cloneContents()));
    return true;
  }

  /* Puts what follows from the contents right after they changed. `kind` is the input event's. */
  settle(kind) {
    for (const node of this.chips()) if (node.dataset.chip) this.drawChip(node.dataset.chip);
    this.toggleAttribute("data-empty", !this.chips().length && !this.value);
    if (this.stopSending(id => !this.chip(id))) this.release();
    this.markCaret();
    this.record(kind);
  }

  /* Keeps the field's own undo history. The browser's cannot tell a chip that changed while its
     file was sent from one the writer edited. Typing without a pause is one step. */
  record(kind) {
    const text = this.contents(true), at = Date.now(), was = this.now;
    if (was && was.text === text) { was.caret = this.selectionStart; return; }
    this.now = { text, caret: this.selectionStart, kind, at };
    if (!was) return;
    const typing = /^(?:insertText|delete)/.test(kind || "") && kind === was.kind && at - was.at < UNDO_PAUSE_MS;
    if (!typing) this.past = [...this.past, was].slice(-UNDO_MAX);
    this.future = [];
  }

  /* Makes the text as it is now the oldest one an undo goes back to. */
  dropHistory() {
    this.past = [];
    this.future = [];
  }

  /* Goes one step back in the history, or forward again. */
  step(back) {
    const from = back ? this.past : this.future, to = back ? this.future : this.past;
    if (!from.length) return;
    to.push(this.now);
    const next = from.pop();
    this.show(next.text);
    this.now = { ...next, kind: "" };
    this.setSelectionRange(next.caret, next.caret);
    this.dispatchEvent(new Event("input", { bubbles: true }));
  }

  // A desktop window's Edit menu would otherwise undo in the browser's own history.
  undoKey(ev) {
    if (String(ev.key).toLowerCase() !== "z" || ev.altKey || !(ev.metaKey || ev.ctrlKey)) return;
    ev.preventDefault();
    this.step(!ev.shiftKey);
  }

  // -- files --------------------------------------------------------------

  chips() { return [...this.querySelectorAll("[data-chip]")]; }

  chip(id) { return this.chips().find(node => node.dataset.chip === id) || null; }

  /* The files in here that are in `state`. */
  files(state) { return this.chips().map(node => CHIPS.get(node.dataset.chip)).filter(c => c && c.state === state); }

  /* Takes the files of a drop or a paste. Each shows at once, at the caret, and then goes to
     the board. */
  async attach(dt, pasted) {
    // Chat attachments must be board uploads. A Finder path alone stays text.
    const uploads = this.hasAttribute("data-upload-only");
    const named = uriListPaths(dt);
    // Prefer the bytes for Chat. A drag with just a URL can still insert the path
    // as text, without granting access to a local file.
    if (named.length && (!uploads || !dt.files?.length)) {
      if (!uploads) named.forEach(noteAttached);
      insertAtCaret(this, named.map(shellQuote).join(" ") + " ");
      return;
    }
    // Before any wait: the browser empties a paste's data once its event has ended.
    const ids = Array.from(dt.files || []).map(file => {
      const id = String(++CHIP_SEQ);
      CHIPS.set(id, { file, field: this, state: "sending", done: 0 });
      return id;
    });
    if (!ids.length) { toast("that drop had no file in it", null, true); return; }
    const at = this.selectionStart, apart = at && !/\s/.test(this.value[at - 1]) ? " " : "";
    this.insertHTML(apart + ids.map(id => chipHTML("", "", id)).join(" ") + " ");
    if (pasted) {
      try {
        const copied = await clipboardPaths(uploads);
        if (copied.length) { this.landCopied(ids, copied); return; }
      } catch (err) {
        this.release();
        this.landCopied(ids, []);
        toast(err.message, null, true);
        return;
      }
    }
    for (const id of ids) if (CHIPS.get(id).state === "sending") await sendChip(id);
  }

  /* Gives the chips of a paste the paths the board found. The page can have been handed
     fewer files than were copied, or more. */
  landCopied(ids, paths) {
    const last = this.chip(ids[ids.length - 1]);
    if (last) last.insertAdjacentHTML("afterend", paths.slice(ids.length).map(p => ` ${chipHTML(p, shellQuote(p))}`).join(""));
    paths.slice(ids.length).forEach(noteAttached);
    ids.forEach((id, i) => {
      if (paths[i]) { landChip(id, paths[i]); return; }
      const node = this.chip(id);
      if (node) node.remove();
    });
    this.settle();
  }

  drawChip(id) {
    const node = this.chip(id), c = CHIPS.get(id);
    if (!node || !c) return;
    if (c.state === "landed") Object.assign(node.dataset, { file: c.path, raw: shellQuote(c.path) });
    node.dataset.state = c.state;
    node.title = c.error || "";
    node.style.setProperty("--done", c.state === "sending" ? c.done : 1);
    const html = chipInner(c.path ? fileLabel(c.path) : chipName(c.file), c.path, chipNote(c));
    if (node.dataset.drawn === html) return;
    node.dataset.drawn = html;
    node.innerHTML = html;
    this.redrawCaret();
  }

  chipClick(ev) {
    const node = ev.target.closest("[data-chip]");
    if (node && ev.target.closest("[data-chipact=retry]")) sendChip(node.dataset.chip);
  }

  // The chip the caret is right after.
  chipBefore() {
    const r = this.range();
    if (!r || !r.collapsed) return null;
    const { startContainer: at, startOffset } = r;
    const before = at.nodeType === 3 ? (startOffset ? null : at.previousSibling) : at.childNodes[startOffset - 1];
    return before && isChip(before) ? before : null;
  }

  /* Whether the caret is before everything. An offset of 0 alone does not say so, since a file
     on its way has no text yet. */
  atStart() {
    const r = this.range();
    return !!r && r.collapsed && !this.selectionStart && !this.chipBefore();
  }

  removeChip(node) {
    const range = document.createRange(), caret = this.selectionStart;
    range.selectNode(node);
    this.focus();
    this.select(range);
    this.insertHTML("", caret);
  }

  /* Stops bringing the files `gone` picks by id, and says whether there were any. */
  stopSending(gone) {
    let stopped = false;
    for (const [id, c] of CHIPS) {
      if (c.field !== this || c.state !== "sending" || !gone(id)) continue;
      stopped = true;
      c.state = "failed";
      if (c.stop) c.stop.abort();
    }
    return stopped;
  }

  // -- sending a prompt whose files are on their way ------------------------

  /* Whether the prompt has to wait. `go` is called once every file has landed, and until then
     `button` says so. Pressed again, it calls the wait off. Without a button a toast says so,
     and only leaving the field or its files calls the wait off. */
  holdFor(button, go) {
    const waiting = !!this.held, again = !!button && waiting && this.held.button === button;
    this.release();
    if (again) return true;
    if (this.files("failed").length) {
      toast("A file did not arrive. Retry it or remove it first.", null, true);
      return true;
    }
    const left = this.files("sending").length;
    if (!left) return false;
    this.held = { button, go, label: button && button.innerHTML };
    if (!button) {
      if (!waiting) toast(`This goes on once ${left === 1 ? "the file has" : "the files have"} arrived`);
      return true;
    }
    button.textContent = `Waiting for ${left === 1 ? "the file" : `${left} files`}. Cancel`;
    return true;
  }

  release() {
    if (this.held && this.held.button) this.held.button.innerHTML = this.held.label;
    this.held = null;
  }

  /* Moves the wait onto `button`, drawn again in place of the one pressed. */
  holdOn(button) {
    const was = this.held && this.held.button;
    if (!was || !button || was === button) return;
    this.held.button = button;
    this.held.label = button.innerHTML;
    button.textContent = was.textContent;
  }

  // A file landed or failed, so a prompt held back for it may go.
  filesMoved() {
    if (!this.held || this.files("sending").length) return;
    const { go } = this.held;
    this.release();
    go();
  }
}
customElements.define("prompt-field", PromptField);

/* Whether `go` has to wait for files on their way into `field`, which can be missing or a plain
   input. It is called once they have landed. */
const awaitsFiles = (field, go) => !!field && !!field.holdFor && field.holdFor(null, go);

/* Whether `field` has a file on its way or one that did not arrive. Its text leaves such a file
   out, and writing the field takes the file out. */
const unfinishedFiles = field => ["sending", "failed"].some(state => !!field?.files?.(state).length);

/* The chip ids of those files. */
const unfinishedChips = field => field.chips().map(node => node.dataset.chip)
  .filter(id => ["sending", "failed"].includes(CHIPS.get(id)?.state));

/* Writes `text` in `field`, followed by the files `ids` names, which can come from another field.
   Any other file that is not in the text yet is dropped. */
function writeFieldText(field, text, ids = unfinishedChips(field)) {
  // The spaces keep the text before and after a file apart from its path.
  const marks = ids.map(id => `${chipMark(id)} `).join("");
  // Before the write, which stops the uploads of `field` that it does not find in the text.
  for (const id of ids) CHIPS.get(id).field = field;
  field.value = marks && /\S$/.test(text) ? `${text} ${marks}` : text + marks;
}

/* Runs `draw`, which draws `box` again, and keeps each prompt field in it that has a `data-keep`
   key. One the redraw took out goes back where the same key is drawn, with its text, caret and
   files on their way. */
function keepFields(box, draw) {
  const fields = () => [...box.querySelectorAll("prompt-field[data-keep]")];
  const kept = fields().map(field => ({ field, caret: document.activeElement === field && [field.selectionStart, field.selectionEnd] }));
  draw();
  for (const { field, caret } of kept) {
    if (field.isConnected) continue;
    const fresh = fields().find(f => f.dataset.keep === field.dataset.keep);
    if (!fresh) continue;
    Object.assign(field.dataset, fresh.dataset);
    fresh.replaceWith(field);
    // `data-empty` came along from the fresh field.
    field.settle();
    if (!caret) continue;
    field.focus();
    field.setSelectionRange(...caret);
  }
}

// A click beside the field of an answer row puts the caret in it.
document.addEventListener("click", ev => {
  const row = ev.target.closest && ev.target.closest(".agopt.own"), field = row && row.querySelector("prompt-field, input");
  if (field && !field.contains(ev.target)) field.focus();
});

/* Opens the file picker for `field`. */
function pickFiles(field) {
  const input = document.createElement("input");
  input.type = "file";
  input.multiple = true;
  input.addEventListener("change", () => field.attach({ files: input.files }, false));
  input.click();
}

// A picture the board no longer has, since it deletes a dropped file after a while, or one in a
// format this browser cannot show.
document.addEventListener("error", ev => {
  const img = ev.target;
  if (img.tagName !== "IMG") return;
  if (!img.closest(".filechip, .picthumbs")) return;
  const field = img.closest("prompt-field");
  img.outerHTML = CHIP_IMAGE_SVG;
  if (field) field.redrawCaret();
}, true);

// ---------------------------------------------------------------------------
// A look at a file, on hover: one in a prompt or a message, or one in the Artifacts panel
// ---------------------------------------------------------------------------
const PEEK_OPEN_MS = 350;
const PEEK_CLOSE_MS = 150;
// `path` is the file of `node` when the pointer reached it, since a redraw can give a row another.
// `rests` is the row of the panel the pointer has to stop on before the popup opens for it.
// `at` is where `node` was when the popup was placed beside it.
const PEEK = { node: null, path: "", timer: 0, rests: null, at: null };
// What the board said of each file, by path. Such a file never changes. `gone` is the board's own
// word, so a failed answer is not kept and says nothing about the file.
const FILE_LOOKS = new Map();

async function fileLook(path) {
  if (FIXTURE || !DROP_PATH_RE.test(path)) return null;
  if (!FILE_LOOKS.has(path)) {
    const res = await fetch(dropUrl(path, "drop/look")).catch(() => null);
    const look = res && res.ok ? await res.json().catch(() => null) : null;
    if (!look) return null;
    FILE_LOOKS.set(path, look);
  }
  return FILE_LOOKS.get(path);
}

const FILE_GONE = "The board no longer has this file. Settings, under Sessions, sets how long it keeps dropped files.";
const FILE_UNREAD = "This file could not be read. It may have been moved or deleted.";
const FILE_EMPTY = "This file is empty.";
const PICTURE_UNSHOWN = "This browser cannot show this picture.";
const VIDEO_UNSHOWN = "This video could not be shown. It may have been moved, or this browser does not know its format.";
const PEEK_EXPAND_SVG = chipSvg(`<path d="M9.5 2.5h4v4M13.5 2.5L9 7M6.5 13.5h-4v-4M2.5 13.5L7 9"/>`);

/* The size in pixels of the picture at `url`, or null when the browser cannot show it. */
function loadPicture(url) {
  return new Promise(done => {
    const img = new Image();
    img.onload = () => done({ w: img.naturalWidth, h: img.naturalHeight });
    img.onerror = () => done(null);
    img.src = url;
  });
}

/* The size to draw a picture at within `width` by `height`, never above its own. */
function fitPicture(pic, width, height) {
  const scale = Math.min(1, width / pic.w, height / pic.h);
  return { w: Math.round(pic.w * scale), h: Math.round(pic.h * scale) };
}

const fileFacts = (look, pic = null) => (!look || look.gone || look.size == null ? "" : [
  pic ? `${pic.w} × ${pic.h}` : "",
  look.lines != null ? `${look.lines.toLocaleString("en")} line${look.lines === 1 ? "" : "s"}` : "",
  fileSize(look.size)].filter(Boolean).join(" · "));

const lookLine = line =>
  `<span class="${/\b(?:E\/|error|fatal|panic)/i.test(line) ? "t-bad" : /\b(?:W\/|warn)/i.test(line) ? "t-warn" : ""}">${esc(line)}</span>`;

/* The popup's contents. `look` is null for a chip's file that the board did not store. A row of the
   panel always has one, with the `path` to show under the name. Its `body`, when set, is shown as it
   is. `pic` is the size of a picture the browser can show, and `url` its address. */
function peekHTML(path, look, inField, pic = null, url = dropUrl(path)) {
  const name = `<b>${esc(fileLabel(path))}</b><span>${fileFacts(look, pic)}</span>${
    inField ? `<button type="button" data-chipact="remove">Remove</button>` : ""}`;
  const where = look && look.path ? `<p class="peekpath mono">${esc(look.path)}</p>` : "";
  if (pic) {
    return `<img src="${esc(url)}" alt="" data-chipact="open"><div class="top">${name}<button type="button" data-chipact="open"
      title="Open the picture" aria-label="Open the picture">${PEEK_EXPAND_SVG}</button></div>${where}`;
  }
  const body = look && look.gone ? `<p>${look.gone === true ? FILE_GONE : look.gone}</p>`
    : look && look.body != null ? look.body
    : look && showsImage(path) ? `<p>${PICTURE_UNSHOWN}</p>`
    : look && look.tail ? `<pre>${look.tail.map(lookLine).join("\n")}</pre>`
    : look ? "" : `<p class="mono">${esc(path)}</p>`;
  return `<div class="top">${name}</div>${where}${body}`;
}

const PEEK_EDGE = 10;
const PEEK_GAP = 8;
const PEEK_PICTURE_W = 760;
// Room for the name and the buttons beside a narrow picture.
const PEEK_MIN_W = 340;

async function showPeek(node) {
  const path = node.dataset.file, source = node.closest("#pv-related") ? artifactSource(RELATED) : null;
  const url = source ? source.url(path) : dropUrl(path);
  const picture = source ? source.list.includes(path) && viewerKind(path) === "image" : showsImage(path);
  const [look, pic] = await Promise.all([source ? artifactPeek(path, source) : fileLook(path), picture ? loadPicture(url) : null]);
  if (PEEK.node !== node || !node.isConnected) return;
  const box = el("filepeek"), at = node.getBoundingClientRect();
  box.innerHTML = peekHTML(path, look, isChip(node), pic, url);
  box.classList.toggle("pic", !!pic);
  box.style.width = box.style.maxHeight = "";
  box.hidden = false;
  const room = { above: at.top - PEEK_GAP - PEEK_EDGE, below: innerHeight - at.bottom - PEEK_GAP - PEEK_EDGE };
  // Above when it fits there, else below. When it fits on neither side, where there is more room.
  let above = room.above >= Math.min(box.offsetHeight, room.below);
  // Left of the panel when the popup fits there, so it does not cover the rows around this one.
  const left = at.left - PEEK_GAP - PEEK_EDGE, beside = source && left >= box.offsetWidth;
  if (pic) {
    // What the popup holds around the picture: its padding, the line with the name and the path.
    // Measured at the least width, where a long path takes the most lines.
    box.style.width = `${PEEK_MIN_W}px`;
    const img = box.querySelector("img"), rest = box.offsetHeight - img.offsetHeight, pad = box.offsetWidth - img.offsetWidth;
    const width = Math.min(PEEK_PICTURE_W, beside ? left : innerWidth - 2 * PEEK_EDGE) - pad;
    const [up, down] = [room.above, room.below].map(h => fitPicture(pic, width, Math.max(0, h - rest)));
    // Above, as for any file, unless the picture is clearly larger below.
    above = down.w <= up.w * 1.1;
    const fit = beside ? fitPicture(pic, width, innerHeight - 2 * PEEK_EDGE - rest) : above ? up : down;
    img.style.width = `${fit.w}px`;
    img.style.height = `${fit.h}px`;
    box.style.width = `${Math.max(PEEK_MIN_W, fit.w + pad)}px`;
  }
  PEEK.at = at;
  if (beside) {
    box.style.left = `${at.left - PEEK_GAP - box.offsetWidth}px`;
    box.style.top = `${Math.max(PEEK_EDGE, Math.min(at.top, innerHeight - box.offsetHeight - PEEK_EDGE))}px`;
    return;
  }
  if (!pic) box.style.maxHeight = `${above ? room.above : room.below}px`;
  box.style.left = `${Math.max(PEEK_EDGE, Math.min(at.left, innerWidth - box.offsetWidth - PEEK_EDGE))}px`;
  box.style.top = `${above ? at.top - box.offsetHeight - PEEK_GAP : at.bottom + PEEK_GAP}px`;
}

function hidePeek() {
  clearTimeout(PEEK.timer);
  Object.assign(PEEK, { node: null, path: "", rests: null, at: null });
  el("filepeek").hidden = true;
}

/* Closes the popup when a redraw of the panel removed its row, gave it another file or moved it.
   A popup the pointer is in stays open when its row only moved. */
function settlePeek() {
  const { node, path, at } = PEEK;
  if (!node) return;
  const box = at && !el("filepeek").matches(":hover") ? node.getBoundingClientRect() : at;
  if (!node.isConnected || node.dataset.file !== path || (!RELATED && node.closest("#pv-related"))
    || (box && (Math.abs(box.top - at.top) > 2 || Math.abs(box.left - at.left) > 2))) hidePeek();
}

function awaitPeek(node) {
  clearTimeout(PEEK.timer);
  PEEK.timer = setTimeout(() => {
    // Closed first, so a click on another row's popup cannot open this row's file.
    if (PEEK.node !== node) hidePeek();
    Object.assign(PEEK, { node, path: node.dataset.file, rests: null });
    showPeek(node);
  }, PEEK_OPEN_MS);
}

/* Drops a pending popup, or closes an open one shortly, once the pointer is off its file. */
function leavePeek() {
  if (!PEEK.node) return;
  clearTimeout(PEEK.timer);
  PEEK.rests = null;
  PEEK.timer = setTimeout(hidePeek, PEEK_CLOSE_MS);
}

document.addEventListener("mouseover", ev => {
  const node = ev.target.closest && ev.target.closest(".filechip, #pv-related button[data-file]:not(.rbtn)");
  const shown = !el("filepeek").hidden;
  if (shown && (el("filepeek").contains(ev.target) || (node && node === PEEK.node))) {
    clearTimeout(PEEK.timer);
    PEEK.rests = null;
    return;
  }
  if (node && node.dataset.file) {
    const row = node.matches(".filechip") ? null : node;
    // The way to a row's popup can cross other rows, so it stays open until the pointer rests on one.
    if (!shown || !row || !PEEK.node.closest("#pv-related")) {
      hidePeek();
      Object.assign(PEEK, { node, path: node.dataset.file });
    }
    PEEK.rests = row;
    awaitPeek(node);
  } else leavePeek();
});
// No `mouseover` follows when the pointer goes straight out of the window.
document.documentElement.addEventListener("mouseleave", leavePeek);
// A row is wide, so a pointer on its way across one opens nothing.
document.addEventListener("mousemove", () => { if (PEEK.rests) awaitPeek(PEEK.rests); });
// Typing, or scrolling what the chip is in, moves it from under the popup.
document.addEventListener("keydown", () => { if (PEEK.node) hidePeek(); }, true);
document.addEventListener("scroll", ev => { if (PEEK.node && ev.target.contains(PEEK.node)) hidePeek(); }, true);
el("filepeek").addEventListener("click", ev => {
  const node = PEEK.node, act = node && ev.target.closest("[data-chipact]");
  if (!act) return;
  if (node.closest("#pv-related")) { node.click(); return; }
  if (act.dataset.chipact === "open") { openPicture(node.dataset.file, node); return; }
  hidePeek();
  node.closest("prompt-field").removeChip(node);
});
// A chip in a sent message opens through `agentAct`, where Enter works too.
document.addEventListener("click", ev => {
  const node = ev.target.closest && ev.target.closest("prompt-field .filechip");
  if (node && showsImage(node.dataset.file)) openPicture(node.dataset.file, node);
});
