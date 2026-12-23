// Drives the page's `<prompt-field>` and its file chips, loaded by load-page.js, on a DOM just
// large enough for a field: text, line breaks and chips in one row of children.
let fails = 0;
function check(name, cond, detail) {
  if (cond) { console.log("  ok  " + name); return; }
  fails++;
  console.log("  FAIL " + name + (detail === undefined ? "" : ": " + JSON.stringify(detail)));
}
const turn = () => new Promise(done => setTimeout(done, 2));

// --- the DOM ------------------------------------------------------------------
class TextNode {
  constructor(data) { this.nodeType = 3; this.nodeName = "#text"; this.data = data; this.parentNode = null; }
  get textContent() { return this.data; }
  cloneNode() { return new TextNode(this.data); }
}

class Elem {
  constructor(name) {
    this.nodeType = 1;
    this.nodeName = this.tagName = (name || "prompt-field").toUpperCase();
    this.childNodes = [];
    this.parentNode = null;
    this.attributes = {};
    this.dataset = {};
    this.listeners = {};
    this.style = { setProperty(k, v) { this[k] = v; } };
  }
  get lastChild() { return this.childNodes[this.childNodes.length - 1] || null; }
  get textContent() { return this.childNodes.map(n => n.textContent).join(""); }
  get index() { return this.parentNode.childNodes.indexOf(this); }
  put(at, nodes) { nodes.forEach(n => { n.parentNode = this; }); this.childNodes.splice(at, 0, ...nodes); }
  set innerHTML(html) { this.childNodes = []; this.put(0, parse(html)); }
  after(node) { this.parentNode.put(this.index + 1, [node]); }
  insertAdjacentHTML(where, html) { this.parentNode.put(this.index + 1, parse(html)); }
  remove() { this.parentNode.childNodes.splice(this.index, 1); }
  setAttribute(k, v) { this.attributes[k] = String(v); if (k.startsWith("data-")) this.dataset[k.slice(5)] = String(v); }
  getAttribute(k) { return k in this.attributes ? this.attributes[k] : null; }
  hasAttribute(k) { return k in this.attributes; }
  toggleAttribute(k, on) { if (on) this.attributes[k] = ""; else delete this.attributes[k]; }
  cloneNode() {
    const copy = new Elem(this.nodeName);
    Object.entries(this.attributes).forEach(([k, v]) => copy.setAttribute(k, v));
    Object.assign(copy.dataset, this.dataset);
    copy.put(0, this.childNodes.map(n => n.cloneNode()));
    return copy;
  }
  contains(node) { for (let n = node; n; n = n.parentNode) if (n === this) return true; return false; }
  closest(sel) {
    const [, name, want] = /^\[data-([\w-]+?)(?:=(\w+))?\]$/.exec(sel);
    for (let n = this; n; n = n.parentNode) if (n.dataset[name] !== undefined && (!want || n.dataset[name] === want)) return n;
    return null;
  }
  querySelectorAll(sel) { return this.childNodes.filter(n => n.nodeType === 1 && n.closest(sel) === n); }
  normalize() {
    for (let i = this.childNodes.length - 1; i >= 0; i--) {
      if (this.childNodes[i].nodeType !== 3 || this.childNodes[i].data) continue;
      if (SELECTED) SELECTED.dropped(this, i);
      this.childNodes.splice(i, 1);
    }
    for (let i = this.childNodes.length - 1; i > 0; i--) {
      const [a, b] = [this.childNodes[i - 1], this.childNodes[i]];
      if (a.nodeType !== 3 || b.nodeType !== 3) continue;
      // The browser moves a range along with the text it joins.
      if (SELECTED) SELECTED.joined(a, b, i);
      a.data += b.data;
      this.childNodes.splice(i, 1);
    }
  }
  addEventListener(type, fn) { (this.listeners[type] = this.listeners[type] || []).push(fn); }
  dispatchEvent(ev) { (this.listeners[ev.type] || []).forEach(fn => fn(ev)); return true; }
  focus() { document.activeElement = this; }
}

function parse(html) {
  const top = new Elem("div"), open = [top];
  for (const [, tag, text] of html.matchAll(/(<[^>]*>)|([^<]+)/g)) {
    const into = open[open.length - 1];
    if (text) { into.put(into.childNodes.length, [new TextNode(unesc(text))]); continue; }
    if (tag.startsWith("</")) { open.pop(); continue; }
    const node = new Elem(/^<([\w-]+)/.exec(tag)[1]);
    for (const [, k, v] of tag.matchAll(/([\w-]+)="([^"]*)"/g)) node.setAttribute(k, unesc(v));
    into.put(into.childNodes.length, [node]);
    if (!/^(?:BR|IMG)$/.test(node.nodeName) && !tag.endsWith("/>")) open.push(node);
  }
  return top.childNodes;
}

// The last range the page made, which `normalize` keeps in place.
let SELECTED = null;
class FakeRange {
  constructor() { SELECTED = this; }
  setStart(node, at) { [this.startContainer, this.startOffset] = [node, at]; if (!this.endContainer) this.setEnd(node, at); }
  setEnd(node, at) { [this.endContainer, this.endOffset] = [node, at]; }
  setStartBefore(node) { this.setStart(node.parentNode, node.index); }
  setEndAfter(node) { this.setEnd(node.parentNode, node.index + 1); }
  selectNode(node) { this.setStartBefore(node); this.setEndAfter(node); }
  get collapsed() { return this.startContainer === this.endContainer && this.startOffset === this.endOffset; }
  collapse(start) { if (start) this.setEnd(this.startContainer, this.startOffset); else this.setStart(this.endContainer, this.endOffset); }
  cloneRange() { return Object.assign(new FakeRange(), this); }
  createContextualFragment(html) { const f = new Elem("fragment"); f.innerHTML = html; return f; }
  // Splits the text at both ends, so the range covers whole children of the field.
  split() {
    const field = this.startContainer.nodeType === 3 ? this.startContainer.parentNode : this.startContainer;
    const cut = (node, at) => {
      if (node.nodeType !== 3) return at;
      const i = field.childNodes.indexOf(node);
      field.put(i + 1, [new TextNode(node.data.slice(at))]);
      node.data = node.data.slice(0, at);
      return i + 1;
    };
    const end = cut(this.endContainer, this.endOffset), size = field.childNodes.length;
    const start = cut(this.startContainer, this.startOffset);
    this.setStart(field, start);
    this.setEnd(field, end + field.childNodes.length - size);
    return field;
  }
  deleteContents() {
    const field = this.split();
    field.childNodes.splice(this.startOffset, this.endOffset - this.startOffset);
    this.collapse(true);
  }
  insertNode(fragment) {
    const nodes = fragment.childNodes;
    this.startContainer.put(this.startOffset, nodes);
    this.setEnd(this.startContainer, this.startOffset + nodes.length);
  }
  cloneContents() {
    const out = new Elem("fragment"), whole = this.startContainer.nodeType === 3 ? this.startContainer.parentNode : this.startContainer;
    const at = (node, offset) => (node.nodeType === 3 ? [whole.childNodes.indexOf(node), offset] : [offset, 0]);
    const [from, fromChar] = at(this.startContainer, this.startOffset), [to, toChar] = at(this.endContainer, this.endOffset);
    whole.childNodes.forEach((n, i) => {
      if (i < from || i > to || (i === to && !toChar)) return;
      const copy = n.cloneNode();
      if (n.nodeType === 3) copy.data = n.data.slice(i === from ? fromChar : 0, i === to ? toChar : undefined);
      out.put(out.childNodes.length, [copy]);
    });
    return out;
  }
  dropped(field, i) {
    for (const end of ["start", "end"]) if (this[`${end}Container`] === field && this[`${end}Offset`] > i) this[`${end}Offset`]--;
  }
  joined(a, b, i) {
    const field = a.parentNode;
    for (const end of ["start", "end"]) {
      const node = this[`${end}Container`], at = this[`${end}Offset`];
      if (node === b) [this[`${end}Container`], this[`${end}Offset`]] = [a, a.data.length + at];
      else if (node === field && at === i) [this[`${end}Container`], this[`${end}Offset`]] = [a, a.data.length];
      else if (node === field && at > i) this[`${end}Offset`] = at - 1;
    }
  }
}

let shown = null;
getSelection = () => ({
  get rangeCount() { return shown ? 1 : 0; },
  get anchorNode() { return shown && shown.startContainer; },
  getRangeAt: () => shown,
  removeAllRanges() { shown = null; },
  addRange(range) { shown = range; },
});
document.createRange = () => new FakeRange();
document.createElement = name => new Elem(name);
Object.setPrototypeOf(PromptField, Elem);
Object.setPrototypeOf(PromptField.prototype, Elem.prototype);
const newField = () => { shown = null; const f = new PromptField(); f.connectedCallback(); return f; };

// --- the board ----------------------------------------------------------------
let toasts = [], uploads = [], copied = [];
toast = msg => { toasts.push(msg); };
let clipboardRequest = "";
fetch = async (url, options) => {
  clipboardRequest = `${options.method} ${url} store=${JSON.parse(options.body).store}`;
  return copied === null ? { ok: false, json: async () => ({ error: "too large" }) }
    : { ok: true, json: async () => ({ paths: copied }) };
};
XMLHttpRequest = class {
  constructor() { this.upload = {}; }
  open() {}
  setRequestHeader() {}
  send(file) { this.file = file; uploads.push(this); }
  abort() { this.aborted = true; this.onabort(); }
  sent(share) { this.upload.onprogress({ lengthComputable: true, loaded: share, total: 1 }); }
  answer(status, body) { this.status = status; this.responseText = JSON.stringify(body); this.onload(); }
};
const DROP = "/Users/me/board/drops/1797500002-a1b2c3d4/";
const LOG = `${DROP}drive.log`, SHOT = `${DROP}pasted-2026-12-17-200135.png`;
const PHOTO = `${DROP}IMG_8440.HEIC`, PICTURES = [SHOT, PHOTO, `${DROP}scan.heif`, `${DROP}pasted-2026-12-17-200135.tiff`, `${DROP}scan.tif`];
const file = (name, size = 10) => ({ name, size });
const drop = (f, ...files) => f.attach({ files, getData: () => "" }, false);
const states = f => f.chips().map(n => n.dataset.state || "landed").join(" ");

(async () => {
  shown = null;
  const saved = new PromptField();
  saved.innerHTML = "run the tests";
  saved.connectedCallback();
  saved.value = "run them twice";
  check("a field remembers the text it was drawn with", saved.defaultValue === "run the tests" && saved.value === "run them twice", saved.defaultValue);
  const worded = newField();
  worded.placeholder = "Continue the conversation.";
  check("a new placeholder shows and names the field",
    ["placeholder", "aria-label"].every(k => worded.getAttribute(k) === "Continue the conversation."), worded.placeholder);

  // --- files named in a text ---
  const named = text => attachedIn(text).map(a => text.slice(a.start, a.end));
  check("a path in the board's drop directory is an attached file",
    JSON.stringify(named(`see ${LOG}, and ${SHOT}.`)) === JSON.stringify([LOG, SHOT]), named(`see ${LOG}, and ${SHOT}.`));
  const spaced = `'/Users/me/My Files/drops/1797500002-a1b2c3d4/drive.log'`;
  check("a quoted one is taken with its quotes", named(`see ${spaced} ok`)[0] === spaced, named(`see ${spaced} ok`));
  check("a path anywhere else is text", !named("see /Users/me/drops/notes.txt and src/main.rs").length);
  noteAttached("/Users/me/notes one.txt");
  check("a file attached from where it lies is remembered",
    named("see '/Users/me/notes one.txt' ok")[0] === "'/Users/me/notes one.txt'" && localStorage.getItem("board.attached").includes("notes one"));
  noteAttached("/a/b");
  check("but not as part of a longer path", !named("/a/b/c /x/a/b /a/b.txt").length && named("in /a/b.").length === 1);
  check("a pasted picture is named after its time", fileLabel(SHOT) === "Screenshot 20:01" && fileLabel(LOG) === "drive.log");
  check("a size reads short", ["512", "11000", "2200000", "148000000"].map(n => fileSize(Number(n))).join() === "512 B,11 KB,2.2 MB,148 MB");

  // --- a sent message ---
  const sent = chipPaths(`<b>see</b> ${esc(LOG)} &lt;b&gt; <code>x</code>`);
  check("a sent message draws its file as a chip and keeps the rest",
    sent.startsWith(`<b>see</b> <span class="filechip" data-file="${LOG}">`) && sent.endsWith("</span> &lt;b&gt; <code>x</code>"), sent);
  check("a tag's own attributes are left alone", chipPaths(`<a title="${LOG}">x</a>`) === `<a title="${LOG}">x</a>`);
  const drawn = path => chipInner(fileLabel(path), path).startsWith(`<img src="/api/drop?path=${encodeURIComponent(path)}" alt="">`);
  check("a stored picture's chip shows it, in any format the board serves", PICTURES.every(drawn) && !drawn(LOG), PICTURES.filter(p => !drawn(p)));
  check("and a picture still on its way has a picture's icon", chipInner("IMG_8440.HEIC").startsWith(CHIP_IMAGE_SVG) && chipInner("drive.log").startsWith(CHIP_FILE_SVG));

  // --- the text ---
  const f = newField();
  const text = `fix\n\nsee ${LOG} and\n${spaced}\n`;
  f.value = text;
  check("a text reads back as it was set", f.value === text, f.value);
  check("with a chip for each file", f.chips().length === 2);
  const places = [0, 3, 4, 5, 9, 9 + LOG.length, text.length];
  check("a caret place reads back as it was set",
    places.every(n => { f.setSelectionRange(n, n); return f.selectionStart === n && f.selectionEnd === n; }));
  // The reader's caret is in another field meanwhile.
  const active = document.activeElement, elsewhereNode = {}, theirs = { startContainer: elsewhereNode };
  document.activeElement = elsewhereNode;
  shown = theirs;
  f.value = text;
  f.setSelectionRange(4, 4);
  check("a change to a field without the focus keeps the caret where the reader types",
    shown === theirs && f.selectionStart === 4, f.selectionStart);
  document.activeElement = active;
  shown = null;
  f.setSelectionRange(0, 3);
  f.insert("look at\nthis");
  check("typing goes over the selection, with the caret after it",
    f.value === text.replace("fix", "look at\nthis") && f.selectionStart === 12, [f.value, f.selectionStart]);
  f.step(true);
  check("and is undone in one step", f.value === text, f.value);
  f.step(false);
  check("and done again", f.value.startsWith("look at\nthis\n\nsee"), f.value);
  const kept = f.value;
  f.dropHistory();
  f.step(true);
  check("but not once the history was dropped", f.value === kept, f.value);
  f.value = "a";
  f.insert("\n");
  check("a line break at the end opens a line", f.value === "a\n" && f.childNodes.length === 3, f.value);
  f.value = "";
  check("an emptied field shows its placeholder", "data-empty" in f.attributes);
  f.value = `see ${LOG}`;
  f.setSelectionRange(f.value.length, f.value.length);
  f.dispatchEvent({ type: "beforeinput", inputType: "deleteContentBackward", preventDefault() {} });
  check("Backspace after a chip takes the whole file", f.value === "see " && !f.chips().length, f.value);
  const refused = data => {
    let stopped = false;
    const ev = { type: "beforeinput", inputType: "insertText", data, target: f, preventDefault() { stopped = true; } };
    (document.listeners.beforeinput || []).forEach(fn => fn(ev));
    return stopped;
  };
  const strays = ["\x00", "\x16", "\x1f", "\x7f", "\x16\x16"], typeable = ["a", "\t", "\n", "\r", "a\x16", "", null];
  check("a control character is not typed", strays.every(refused), strays.filter(d => !refused(d)));
  check("and anything else is", !typeable.some(refused), typeable.filter(refused));

  const before = inputType => f.dispatchEvent({ type: "beforeinput", inputType, preventDefault() {} });
  const typed = (text, at) => { f.childNodes[0].data = text; f.setSelectionRange(at, at); };
  const clip = type => f.dispatchEvent({ type, preventDefault() {}, clipboardData: { getData: () => "X", setData() {} } });
  // The caret after an undo of `edit`, made with `start` to `end` selected.
  const undone = (value, start, end, edit) => {
    f.value = value;
    f.setSelectionRange(start, end);
    edit();
    const edited = f.value !== value;
    f.step(true);
    return edited && f.value === value ? f.selectionStart : f.value;
  };
  const carets = [
    undone("fix it", 3, 3, () => { before("insertText"); typed("fixx it", 4); f.dispatchEvent({ type: "input", inputType: "insertText" }); }),
    undone("fix it", 0, 0, () => clip("paste")),
    undone("fix it now", 4, 6, () => clip("cut")),
    undone(spaced, spaced.length, spaced.length, () => before("deleteContentBackward")),
    undone("fix it", 3, 3, () => {
      f.dispatchEvent({ type: "compositionstart" });
      before("insertCompositionText");
      typed("fix´ it", 4);
      before("insertCompositionText");
      typed("fixé it", 4);
      f.dispatchEvent({ type: "compositionend" });
    }),
  ];
  check("undo puts the caret back where the edit was", carets.join() === [3, 0, 4, spaced.length, 3].join(), carets);

  // --- the caret beside a file ---
  const caretAt = (node, at) => {
    const r = new FakeRange();
    r.setStart(node, at);
    r.setEnd(node, at);
    shown = r;
    document.listeners.selectionchange.forEach(fn => fn());
    return f.chips().map(n => n.dataset.caret || "-").join(" ");
  };
  const marks = (value, at) => { f.value = value; return caretAt(f, at); };
  const beside = [[`see ${spaced}`, 2], [`${spaced} see`, 0], [spaced, 1], [`${spaced}${spaced}`, 1], [`${spaced}\nsee`, 1],
    [`see ${spaced} and`, 1], [`see ${spaced} and`, 2]].map(c => marks(...c));
  check("a file draws the caret beside it where no text holds it, and the second of two does",
    JSON.stringify(beside) === JSON.stringify(["after", "before", "after", "- before", "after", "-", "-"]), beside);
  f.value = spaced;
  f.put(1, [new TextNode("")]);
  check("an empty text holds no caret", caretAt(f, 1) === "after" && caretAt(f.childNodes[1], 0) === "after", caretAt(f.childNodes[1], 0));
  check("a caret that left the field is drawn nowhere", caretAt(new TextNode(""), 0) === "-");
  f.value = spaced;
  f.setSelectionRange(0, f.value.length);
  check("and a selection has none", f.chips()[0].dataset.caret === undefined, f.chips()[0].dataset);
  f.setSelectionRange(f.value.length, f.value.length);
  f.insert("x");
  check("typing beside the file gives the caret back to the text", f.chips()[0].dataset.caret === undefined, f.chips()[0].dataset);

  // --- a file on its way ---
  const button = { innerHTML: "Start", textContent: "" };
  let gone = 0;
  // As the page's own senders do, it asks again before it sends.
  const go = () => { if (!f.holdFor(button, go)) gone++; };
  f.value = "see";
  drop(f, file("drive.log"));
  check("a dropped file shows at once, and the text has no path yet", states(f) === "sending" && f.value.trim() === "see", f.value);
  uploads[0].sent(.42);
  CHIPS.get(f.chips()[0].dataset.chip).slow = true;
  uploads[0].sent(.42);
  check("a slow one says how far along it is", f.chips()[0].textContent === "drive.log42%" && f.chips()[0].style["--done"] === .42, f.chips()[0].textContent);
  uploads[0].sent(1);
  check("and never all of it before the board has the file", f.chips()[0].textContent === "drive.log99%", f.chips()[0].textContent);
  check("a large one counts its megabytes",
    chipNote({ state: "sending", slow: true, done: .5, file: file("a", 148e6) }) === `<span class="fcnote">74 of 148 MB</span>`);
  check("sending waits for it", f.holdFor(button, go) && button.textContent === "Waiting for the file. Cancel" && !gone, button.textContent);
  check("pressed again it waits no longer", f.holdFor(button, go) && !f.held && button.innerHTML === "Start");
  f.holdFor(button, go);
  const again = { innerHTML: "Save", textContent: "" };
  f.holdOn(again);
  check("a button drawn again takes over the wait", again.textContent === "Waiting for the file. Cancel" && !!f.held, again.textContent);
  check("and pressing it calls the wait off", f.holdFor(again, go) && !f.held && again.innerHTML === "Save" && !gone, again.innerHTML);
  f.holdFor(null, go);
  f.holdOn(again);
  check("a wait without a button stays without one", f.held.button === null && again.innerHTML === "Save");
  f.release();
  toasts = [];
  f.holdFor(button, go);
  uploads[0].answer(200, { path: LOG });
  await turn();
  check("it goes once the file has landed, with its path", gone === 1 && !f.held && f.value.trim() === `see ${LOG}`, [gone, f.value]);
  check("and nothing holds the next one", !f.holdFor(button, go));
  let selected = 0;
  const select = f.select, id = f.chips()[0].dataset.chip;
  f.select = range => { selected++; select.call(f, range); };
  const redraw = () => { selected = 0; delete f.chips()[0].dataset.drawn; f.drawChip(id); return selected; };
  const whenFocused = redraw(), unchanged = (selected = 0, f.drawChip(id), selected);
  f.dispatchEvent({ type: "compositionstart" });
  const composing = redraw();
  f.dispatchEvent({ type: "compositionend" });
  document.activeElement = null;
  const elsewhere = redraw();
  f.focus();
  delete f.select;
  check("a redrawn file has the caret drawn again, but not while composing or with the focus elsewhere",
    [whenFocused, unchanged, composing, elsewhere].join() === "1,0,0,0", [whenFocused, unchanged, composing, elsewhere]);
  f.step(true);
  check("undo takes the file out", !f.chips().length && f.value === "see", f.value);
  f.step(false);
  check("and redo brings it back landed", states(f) === "landed" && f.value.trim() === `see ${LOG}`, [states(f), f.value]);

  // --- a file that does not arrive ---
  f.value = "";
  uploads = [];
  drop(f, file("big.bin"));
  const sentBefore = gone;
  f.holdFor(button, go);
  uploads[0].answer(413, { error: "that file is too large" });
  await turn();
  check("a refused file says so on its chip, with the reason and a Retry",
    states(f) === "failed" && f.chips()[0].textContent === "big.binDid not arriveRetry" && f.chips()[0].title === "that file is too large",
    [f.chips()[0].textContent, f.chips()[0].title]);
  const atStart = (from, to) => {
    const r = new FakeRange();
    r.setStart(f, from);
    r.setEnd(f, to);
    f.select(r);
    return f.atStart();
  };
  const starts = [atStart(0, 0), atStart(1, 1), atStart(0, 1)];
  check("the caret is at the start before a file with no path yet, not after it or with it selected", starts.join() === "true,false,false", starts);
  check("and what waited for it is not sent", !f.held && toasts.length === 1 && gone === sentBefore, [toasts, gone]);
  f.dispatchEvent({ type: "click", target: f.chips()[0].childNodes[f.chips()[0].childNodes.length - 1] });
  uploads[1].answer(200, { path: LOG });
  await turn();
  check("Retry sends it again", states(f) === "landed" && f.value.trim() === LOG && gone === sentBefore, f.value);

  f.value = "";
  uploads = [];
  drop(f, file("slow.log"));
  f.holdFor(button, go);
  f.removeChip(f.chips()[0]);
  await turn();
  check("removing a file stops its upload and the wait for it",
    uploads[0].aborted && !f.held && gone === sentBefore && !f.chips().length, [uploads[0].aborted, gone]);

  // --- a refused message put back ahead of files ---
  const back = newField();
  uploads = [];
  drop(back, file("lost.log"));
  uploads[0].answer(413, { error: "that file is too large" });
  await turn();
  drop(back, file("late.log"));
  back.putAhead("first ask");
  check("a text put ahead of files alone keeps both the failed one and the one on its way",
    states(back) === "failed sending" && !uploads[1].aborted && /^first ask\n\n\s*$/.test(back.value), [states(back), back.value]);
  uploads[1].answer(200, { path: LOG });
  await turn();
  check("which still lands", states(back) === "failed landed" && back.value.trim().endsWith(LOG), [states(back), back.value]);
  back.value = "typed since";
  back.setSelectionRange(5, 5);
  back.putAhead("first ask");
  check("typed text keeps its caret", back.value === "first ask\n\ntyped since" && back.selectionStart === 16, [back.value, back.selectionStart]);
  back.value = "";
  back.putAhead("first ask");
  check("and an empty field gets the text alone", back.value === "first ask", back.value);

  // --- a field written while another one has the caret ---
  const away = newField();
  // Leaves the caret of `away` at 5 and moves the selection to another field.
  const leave = () => {
    away.value = "typed since";
    away.setSelectionRange(5, 5);
    const other = new PromptField();
    other.connectedCallback();
    other.setSelectionRange(0, 0);
    return shown;
  };
  let elsewhereNow = leave();
  const remembered = away.selectionStart;
  away.value = "written meanwhile";
  check("writing a field that only remembers its caret leaves the selection where it is, and the caret goes to the end",
    remembered === 5 && shown === elsewhereNow && away.selectionStart === away.value.length, [remembered, away.selectionStart]);
  elsewhereNow = leave();
  away.putAhead("first ask");
  check("so does putting a text ahead, which moves the remembered caret along",
    shown === elsewhereNow && away.value === "first ask\n\ntyped since" && away.selectionStart === 16, [away.value, away.selectionStart]);

  // --- the text of a prompt that was sent taken out ---
  const sentIn = newField();
  sentIn.value = `see ${SHOT} `;
  uploads = [];
  drop(sentIn, file("lost.log"));
  uploads[0].answer(413, { error: "that file is too large" });
  await turn();
  drop(sentIn, file("late.log"));
  writeFieldText(sentIn, "");
  check("taking the text out keeps the failed file and the one on its way", states(sentIn) === "failed sending"
    && !uploads[1].aborted && !sentIn.value.trim(), [states(sentIn), sentIn.value]);
  uploads[1].answer(200, { path: LOG });
  await turn();
  check("which still lands, alone", states(sentIn) === "failed landed" && sentIn.value.trim() === LOG, [states(sentIn), sentIn.value]);
  writeFieldText(sentIn, "");
  sentIn.removeChip(sentIn.chips()[0]);
  writeFieldText(sentIn, "");
  check("and without such a file the field ends up empty", sentIn.value === "" && !sentIn.chips().length, [states(sentIn), sentIn.value]);

  // --- several at once, and a paste ---
  f.value = "";
  uploads = [];
  drop(f, file("a.log"), file("b.log"));
  check("two dropped files both show, one sent after the other", states(f) === "sending sending" && uploads.length === 1);
  let called = 0;
  f.holdFor(button, () => { called++; });
  check("and the button counts them", button.textContent === "Waiting for 2 files. Cancel", button.textContent);
  f.disconnectedCallback();
  await turn();
  check("a field taken off the page sends nothing more", uploads[0].aborted && uploads.length === 1 && !called && !f.held,
    [uploads.length, called]);

  // --- a redraw around the field ---
  {
    const m = newField(), fresh = newField();
    m.dataset.keep = fresh.dataset.keep = "q1";
    m.value = "look at ";
    uploads = [];
    drop(m, file("shot.png"));
    m.isConnected = false;
    let went = 0;
    toasts = [];
    check("without a button a toast says that the file is waited for", m.holdFor(null, () => { went += 10; }) && toasts.length === 1, toasts);
    check("and asking again waits on without saying so twice", m.holdFor(null, () => { went++; }) && !!m.held && toasts.length === 1, toasts);
    let inBox = [m];
    const redrawn = { querySelectorAll: () => inBox };
    fresh.replaceWith = field => { inBox = [field]; field.isConnected = true; field.connectedCallback(); };
    document.activeElement = m;
    m.setSelectionRange(2, 4);
    keepFields(redrawn, () => { m.disconnectedCallback(); shown = null; document.activeElement = null; inBox = [fresh]; });
    await turn();
    check("a field a redraw took out goes back with its text, its caret and the file on its way",
      inBox[0] === m && document.activeElement === m && m.selectionStart === 2 && m.selectionEnd === 4
      && states(m) === "sending" && !uploads[0].aborted && !!m.held, [m.value, states(m), m.selectionStart, m.selectionEnd]);
    uploads[0].answer(200, { path: SHOT });
    await turn();
    check("and what waited for the file goes once", went === 1 && m.value.includes(SHOT), [went, m.value]);
    uploads = [];
    drop(m, file("more.png"));
    keepFields(redrawn, () => { m.isConnected = false; m.disconnectedCallback(); inBox = []; });
    await turn();
    check("one that is inBox no more stops its upload", uploads[0].aborted, m.value);
    check("a missing field or a plain input has no files to wait for", !awaitsFiles(null) && !awaitsFiles({}));
    check("a file reads as its label where no chip fits", labelPaths(`see ${SHOT} and ${LOG}.`) === "see Screenshot 20:01 and drive.log.", labelPaths(`see ${SHOT} and ${LOG}.`));
  }

  const p = newField();
  uploads = [];
  copied = ["/Users/me/notes one.txt", "/Users/me/two.txt"];
  await p.attach({ files: [file("notes one.txt")], getData: () => "" }, true);
  check("files copied in the Finder are named where they lie, with no upload",
    clipboardRequest === "POST /api/clipboard/files store=false" && !uploads.length && p.value.trim() === "'/Users/me/notes one.txt' /Users/me/two.txt", p.value);
  p.value = "see";
  await p.attach({ files: [], getData: type => (type === "text/uri-list" ? "file:///Users/me/notes%20one.txt" : "") }, false);
  check("so is a dropped file that comes with its path", p.value === "see '/Users/me/notes one.txt' " && p.chips().length === 1, p.value);

  const LOCAL = "/Users/me/two.txt", both = `see ${LOCAL} and ${LOG}`;
  noteAttached(LOCAL);
  const chipsIn = (uploadOnly, put) => {
    const field = newField();
    field.toggleAttribute("data-upload-only", uploadOnly);
    put(field);
    return [field.value === both, ...field.chips().map(n => n.dataset.file)].join();
  };
  const ways = [field => { field.value = both; }, field => field.insert(both)];
  check("a remembered local path stays text in a field that takes only uploads, and an upload is still a chip",
    ways.every(put => chipsIn(true, put) === `true,${LOG}`), ways.map(put => chipsIn(true, put)));
  check("and any other field draws both as chips",
    ways.every(put => chipsIn(false, put) === `true,${LOCAL},${LOG}`), ways.map(put => chipsIn(false, put)));

  uploads = [];
  const chat = newField();
  chat.toggleAttribute("data-upload-only", true);
  const pasteImage = async paths => {
    copied = paths;
    toasts = [];
    chat.dispatchEvent({ type: "paste", clipboardData: { files: [file("image.png")], getData: () => "" },
      preventDefault() { this.defaultPrevented = true; }, stopPropagation() {} });
    await turn();
  };
  await pasteImage([SHOT]);
  check("Chat attaches a screenshot the board already stored without uploading it again",
    states(chat) === "landed" && chat.chips()[0].dataset.file === SHOT && chat.value.trim() === SHOT
    && !uploads.length && !toasts.length, [chat.value, toasts]);
  chat.value = "";
  await pasteImage([LOG, PHOTO]);
  check("Chat asks for copies of Finder files and attaches each copy in place of the icon",
    clipboardRequest === "POST /api/clipboard/files store=true" && chat.value.trim() === `${LOG} ${PHOTO}`
    && chat.chips().length === 2 && !uploads.length && !toasts.length, [clipboardRequest, chat.value, toasts]);
  chat.value = "";
  await pasteImage(null);
  check("a failed copy reports the error without uploading the icon",
    !chat.chips().length && !uploads.length && toasts[0] === "too large", [chat.value, toasts]);

  chat.value = "";
  const namedDrop = { getData: type => type === "text/uri-list" ? "file:///Users/me/drive.log" : "" };
  const dragged = file("drive.log");
  const landings = [];
  chat.addEventListener("input", ev => landings.push(!!ev.landed));
  const pending = chat.attach({ ...namedDrop, files: [dragged] }, false);
  check("Chat uploads the dragged file even when its local path is also present",
    uploads.length === 1 && uploads[0].file === dragged);
  uploads[0]?.answer(200, { path: LOG });
  await pending;
  check("the dropped file lands as a Chat attachment", chat.chips()[0]?.dataset.file === LOG, chat.value);
  check("and only its landing is marked as one", landings.pop() === true && !landings.includes(true), landings);
  chat.value = "";
  await chat.attach(namedDrop, false);
  check("a drag carrying only a file URL inserts its path as text",
    chat.value.trim() === "/Users/me/drive.log" && !chat.chips().length, chat.value);

  // --- the files of a Chat box ---
  {
    const had = { STATE, PRVIEW };
    STATE = makeFixture(false);
    const asked = `${sessionNames().ask}-abababababab`;
    const questions = [{ session: asked, title: "Why?", at: 1000, replies: 1, agent: "claude", model: "" }];
    let taken = null;
    askRequest = action => (action === "send" ? new Promise(done => { taken = () => done({ session: asked, questions }); })
      : Promise.resolve({ questions }));
    followAsk = enterView = () => {};
    closeTerminal = closeAskTab;
    const chatField = () => {
      const field = newField();
      field.toggleAttribute("data-upload-only", true);
      field.addEventListener("input", ev => field.oninput(ev));
      return field;
    };
    // Its markup brings a new prompt field each time, and takes the old one off the page.
    const chatHost = id => {
      const host = el(id);
      let field = null;
      host.querySelector = sel => (sel === "prompt-field" ? field ||= chatField() : el(id + sel));
      host.close = () => {};
      Object.defineProperty(host, "innerHTML", { configurable: true, get: () => "", set() { if (field) field.disconnectedCallback(); field = null; } });
      return host;
    };
    const openTab = key => { chatHost("ask-log"); mountAskTab(key, questions); return ASK_TAB; };
    const openPopup = key => { QUICK_ASK = new AskPane(chatHost("ask-popup"), true); QUICK_ASK.show(key, questions); return QUICK_ASK; };
    const freshChat = () => {
      closeAskTab();
      QUICK_ASK = null;
      ASK_DRAFTS.clear();
      ASK_SYNCED.clear();
      localStorage.removeItem(ASK_DRAFT_KEY);
      uploads = [];
    };
    // Puts a file that does not arrive in `field`, then one still on its way.
    const addFiles = async field => {
      drop(field, file("lost.log"));
      uploads[0].answer(413, { error: "that file is too large" });
      await turn();
      drop(field, file("late.log"));
    };

    for (const quick of [false, true]) {
      freshChat();
      const from = (quick ? openPopup : openTab)(askNew());
      from.field.insert("Why?");
      from.sendButton.disabled = false;
      const sending = from.send();
      await addFiles(from.field);
      taken();
      await sending;
      await turn();
      const pane = quick ? QUICK_ASK : ASK_TAB;
      const kept = [pane.key === asked, states(pane.field), !uploads[1].aborted, pane.field.value.trim()].join();
      uploads[1].answer(200, { path: LOG });
      await turn();
      check(`files added while a new question is sent from the ${quick ? "popup" : "tab"} go along to its conversation`,
        kept === "true,failed sending,true," && states(pane.field) === "failed landed" && askDraft(asked).text.trim() === LOG,
        [kept, states(pane.field), pane.field.value]);
    }

    freshChat();
    const tab = openTab(asked);
    tab.field.insert("Typed here");
    await addFiles(tab.field);
    localStorage.setItem(ASK_DRAFT_KEY, JSON.stringify({ [repoKey(asked)]: { text: "Newer elsewhere" } }));
    refreshAskBoxes();
    const newer = [states(tab.field), !uploads[1].aborted, tab.field.value.trim()].join();
    uploads[1].answer(200, { path: LOG });
    await turn();
    tab.field.insert("!");
    check("a box shows a newer draft of its question beside its files, and a key typed after one landed keeps all of it",
      newer === "failed sending,true,Newer elsewhere" && states(tab.field) === "failed landed"
      && ["Newer elsewhere", LOG, "!"].every(part => askDraft(asked).text.includes(part)) && !askDraft(asked).text.includes("Typed here"),
      [newer, askDraft(asked)]);

    freshChat();
    const under = openTab(asked);
    under.field.insert("With a file");
    drop(under.field, file("late.log"));
    openPopup(asked).field.insert("typed in the popup");
    uploads[0].answer(200, { path: LOG });
    await turn();
    closeQuickAsk();
    under.field.insert("!");
    check("a file landing under the popup joins what was typed there, also after the next key",
      states(under.field) === "landed" && /^With a file +typed in the popup /.test(under.field.value) && under.field.value.endsWith(`${LOG}!`)
      && askDraft(asked).text === under.field.value, [under.field.value, askDraft(asked)]);

    for (const key of [askNew(), asked]) {
      freshChat();
      const from = openTab(key);
      from.field.insert("Why?");
      from.sendButton.disabled = false;
      const sending = from.send();
      drop(from.field, file("drive.log"));
      uploads[0].answer(200, { path: LOG });
      await turn();
      taken();
      await sending;
      check(`a file landing while a ${key === asked ? "reply" : "new question"} is sent is left as the draft of its conversation`,
        ASK_TAB.key === asked && ASK_TAB.field.value.trim() === LOG && askDraft(asked).text.trim() === LOG && !askDraft(askNew()),
        [ASK_TAB.field.value, askDraft(asked), askDraft(askNew())]);
    }
    freshChat();
    ({ STATE, PRVIEW } = had);
  }

  // --- the popup ---
  check("the popup shows a log's last lines with its errors marked",
    peekHTML(LOG, { size: 2200000, lines: 3000, tail: ["ok", "E/drive: 401"] }, true).includes("3,000 lines · 2.2 MB")
    && peekHTML(LOG, { size: 5, lines: 1, tail: ["E/drive: <401>"] }, true).includes(`<span class="t-bad">E/drive: &lt;401&gt;</span>`));
  check("with Remove only where the file can be removed",
    peekHTML(LOG, { size: 5 }, true).includes("Remove") && !peekHTML(LOG, { size: 5 }, false).includes("Remove"));
  check("and says when the board no longer has it", peekHTML(SHOT, { gone: true }, false).includes(FILE_GONE)
    && !peekHTML(SHOT, { gone: true }, false).includes("<img"));
  const reply = (status, body) => ({ ok: status < 400, status, json: async () => JSON.parse(body) });
  const answers = [
    () => { throw new Error("no board"); }, () => reply(404, `{"error":"no such endpoint"}`), () => reply(401, "{}"),
    () => reply(500, "{}"), () => reply(200, "<html>"), () => reply(200, `{"size":5}`),
  ];
  const fetched = globalThis.fetch, looks = [];
  globalThis.fetch = async () => answers.shift()();
  while (answers.length) looks.push(await fileLook(LOG));
  looks.push(await fileLook(LOG));
  globalThis.fetch = fetched;
  check("only the board's own word says a file is gone, and a failed answer is asked again",
    JSON.stringify(looks) === JSON.stringify([null, null, null, null, null, { size: 5 }, { size: 5 }]), looks);
  check("a picture the board said nothing about shows its path", peekHTML(PHOTO, null, false).includes(`<p class="mono">`));
  const SIZE = { w: 3024, h: 1890 };
  check("it shows a stored picture with its measures, and opens it", PICTURES.every(p => {
    const html = peekHTML(p, { size: 5000 }, false, SIZE);
    return html.includes(`<img src="/api/drop?`) && html.includes("3024 × 1890 · 5 KB") && html.includes(`data-chipact="open"`);
  }) && !peekHTML(LOG, { size: 5 }, false).includes("<img"), peekHTML(SHOT, { size: 5000 }, false, SIZE));
  check("and says when the browser cannot show one", peekHTML(PHOTO, { size: 5 }, false).includes("cannot show this picture"));
  check("a picture is fitted to its room and never drawn above its own size",
    JSON.stringify([fitPicture(SIZE, 756, 900), fitPicture(SIZE, 5000, 189), fitPicture({ w: 60, h: 30 }, 756, 900)])
      === JSON.stringify([{ w: 756, h: 473 }, { w: 302, h: 189 }, { w: 60, h: 30 }]));
  // A picture that fails to load, as the browser reports it. `inside` is the one selector it sits in,
  // and `field` the prompt field around that.
  const failed = (inside, field = null) => {
    const img = { tagName: "IMG", closest: sel => (sel === inside ? {} : sel === "prompt-field" && !img.left ? field : null), remove() { img.left = "removed"; }, set outerHTML(html) { img.left = html; } };
    document.listeners.error.forEach(fn => fn({ target: img }));
    return img.left;
  };
  check("a picture that does not load leaves its icon in a chip and in the viewer's row",
    failed(".filechip, .picthumbs") === CHIP_IMAGE_SVG && failed(".other") === undefined, failed(".filechip, .picthumbs"));
  let redrawn = 0;
  failed(".filechip, .picthumbs", { redrawCaret() { redrawn++; } });
  check("and has the field draw its caret again", redrawn === 1, redrawn);

  // --- the viewer ---
  const acts = path => (/data-agact="(\w+)"/.exec(chipPaths(path, true)) || [])[1];
  check("a click on a sent picture opens it, and on another file shows where it lies", acts(SHOT) === "picture" && acts(LOG) === "reveal", [acts(SHOT), acts(LOG)]);
  globalThis.Image = class { set src(v) { [this.naturalWidth, this.naturalHeight] = [SIZE.w, SIZE.h]; setTimeout(() => this.onload(), 0); } };
  fileLook = async () => ({ size: 5000 });
  const box = el("picview"), parts = { ".piccap": {}, ".picstage": { querySelector: () => null } };
  Object.assign(box, { open: false, showModal() { box.open = true; }, close() { box.open = false; }, querySelector: sel => parts[sel] });
  const chip = path => ({ dataset: { file: path } });
  // The coordinator's hidden briefing is an `.agview` too, ahead of the session's own.
  document.querySelector = sel => (sel === ".agview" ? { querySelectorAll: () => [] } : null);
  AGENT_VIEW = { host: { querySelectorAll: () => [chip(SHOT), chip(LOG), chip(PHOTO), chip(SHOT), chip(undefined)] } };
  const shows = label => parts[".piccap"].innerHTML.includes(`<b>${label}</b>`);
  await openPicture(PHOTO);
  check("the viewer opens on the picture, with each other one of the session beside it",
    box.open && shows("IMG_8440.HEIC") && PICTURE.list.join() === [SHOT, PHOTO].join(), PICTURE.list);
  const press = (key, held = {}) => {
    const ev = { key, ...held, target: {}, kept: true, preventDefault() { ev.stopped = true; }, stopPropagation() { ev.kept = false; } };
    document.listeners.keydown.forEach(fn => { if (ev.kept) fn(ev); });
    return ev;
  };
  press("ArrowRight");
  await turn();
  check("an arrow key goes to the next one, and from the last to the first", shows(fileLabel(SHOT)), parts[".piccap"].innerHTML);
  PICTURE.zoomed = true;
  press("ArrowRight");
  check("but not while it is zoomed in", PICTURE.path === SHOT);
  const interrupts = [];
  closeInnermostView = escape => interrupts.push(escape);
  check("Escape closes the viewer alone, and never reaches the agent's turn", !press("Escape").kept && !box.open && !interrupts.length, interrupts);
  const card = { querySelectorAll: () => [chip(PHOTO)] };
  await openPicture(PHOTO, { closest: () => card });
  check("from the New task dialog it holds only the card's pictures", PICTURE.list.join() === PHOTO, PICTURE.list);
  const stage = { scrollLeft: 0, scrollTop: 0, closest: () => null, matches: () => false };
  const zoomedImg = { tagName: "IMG", closest: sel => (sel === ".picstage.zoomed" ? stage : null) };
  const pointer = (type, target, clientX) => {
    const ev = { type, target, pointerType: "mouse", clientX, clientY: 0 };
    box.dispatchEvent(ev);
    (windowListeners[type] || []).forEach(fn => fn(ev));
  };
  pointer("pointerdown", zoomedImg, 100);
  pointer("pointermove", zoomedImg, 60);
  pointer("pointerup", stage, 60);
  pointer("click", stage, 60);
  check("a drag of the zoomed picture let go beside it pans and keeps the viewer open", box.open && stage.scrollLeft === 40, stage.scrollLeft);
  for (const text of [".picfile", ".picnone"]) {
    const sheet = { closest: sel => (sel.split(", ").includes(text) ? sheet : null), matches: () => false };
    for (const end of [stage, sheet]) {
      pointer("pointerdown", sheet, 100);
      pointer("pointerup", end, 60);
      pointer("click", end, 60);
      check(`so does a text selection begun in ${text} and let go ${end === stage ? "beside" : "inside"} it`, box.open);
    }
  }
  pointer("pointerdown", stage, 60);
  pointer("pointerup", stage, 60);
  pointer("click", stage, 60);
  check("and a plain click there closes it", !box.open);
  // --- a picture a pull request changes ---
  PR_FILES = { number: "7", files: ["a.png", "b.txt", "c.svg"].map((path, i) => ({ path, patch: null, rows: null,
    before: i ? null : { path, blob: "old", size: 2000 }, after: { path, blob: `new${i}`, size: 3000 } })) };
  const sides = parts[".picsides"] = { children: ["before", "after"].map(pic => Object.assign(document.createElement("button"), { dataset: { pic } })) };
  const url = () => PICTURE.source.url(PICTURE.path, PICTURE.side);
  await openChangedPicture("a.png", "before");
  check("a changed picture opens on the side clicked, among the pull request's pictures",
    shows("a.png") && url().includes("blob=old") && PICTURE.list.join() === "a.png,c.svg" && !sides.hidden && sides.children[0].getAttribute("aria-pressed") === "true", PICTURE.list);
  check("without a way to show it in its folder", !box.innerHTML.includes('data-pic="reveal"'));
  const inStage = { offsetLeft: 0, offsetTop: 0, offsetWidth: 100, offsetHeight: 100, style: {} };
  parts[".picstage"].querySelector = () => inStage;
  const layers = layPicture;
  layPicture = () => {};
  press(" ");
  await turn();
  check("Space swaps in the other version of the same picture", inStage.src.includes("blob=new0") && PICTURE.path === "a.png"
    && parts[".piccap"].innerHTML.includes("3 KB") && sides.children[1].getAttribute("aria-pressed") === "true", inStage.src);
  layPicture = layers;
  parts[".picstage"].querySelector = () => null;
  press("ArrowRight");
  await turn();
  check("a new picture has no other version", shows("c.svg") && sides.hidden);
  press("Escape");
  delete parts[".picsides"];
  await openPicture(PHOTO);
  check("and an attached one opens as before", PICTURE.list.join() === [SHOT, PHOTO].join() && !PICTURE.source.both(PHOTO), PICTURE.list);
  press("Escape");
  PICTURE.size = null;
  zoomPicture();
  check("a picture that cannot be drawn does not zoom, so the arrow keys keep working", !PICTURE.zoomed);
  globalThis.Image = class { set src(v) { setTimeout(() => this.onerror(), 0); } };
  await openPicture(PHOTO);
  check("the viewer says when the browser cannot show a picture", parts[".picstage"].innerHTML.includes("cannot show this picture"), parts[".picstage"].innerHTML);
  fileLook = async () => null;
  await openPicture(PHOTO);
  check("and shows the path of one the board said nothing about", parts[".picstage"].innerHTML === `<p class="mono">${esc(PHOTO)}</p>`, parts[".picstage"].innerHTML);

  // --- the other kinds of file ---
  const body = (path, loaded = null, look = { size: 5, path }) => viewerBody(viewerKind(path), "/f?a&b", path, look, loaded);
  check("a page is framed with no permission at all, and a PDF by the browser's own viewer",
    body("a.html").includes(`<iframe class="picfile sheet" sandbox="" src="/f?a&amp;b"`) && body("a.pdf").includes("<iframe") && !body("a.pdf").includes("sandbox"));
  check("Markdown is drawn and a text shown as it is, both escaped", body("a.md", "# Hi <b>").includes("<h2>Hi &lt;b&gt;</h2>") && body("a.log", "# <b>").includes("># &lt;b&gt;</pre>"));
  const linked = target => body("a.md", `[Label](${target})`);
  check("a link in Markdown opens only a web or mail address, and any other is drawn as text",
    ["#results", "details.md", "//host/y"].every(to => !linked(to).includes("href") && linked(to).includes(">Label</a>"))
    && ["https://host/y", "mailto:a@host"].every(to => linked(to).includes(`<a href="${to}"`)), linked("#results"));
  check("Markdown whose lines are too long to draw quickly is shown as text", body("a.md", "Hi").startsWith("<article")
    && body("a.md", "[".repeat(20000)).startsWith("<pre") && body("a.md", `${"[".repeat(2000)}\n`.repeat(30)).startsWith("<pre"));
  check("a video plays, and an empty, missing or unknown file says so", body("a.mp4").includes("<video") && body("a.txt", "").includes("empty")
    && body("a.txt", null).includes(FILE_UNREAD) && body("a.txt", null, { gone: true }).includes(FILE_GONE) && body("/x/a.zip", null, { unshown: "/x/a.zip" }).includes("/x/a.zip"));
  const unplayed = tagName => {
    const target = { tagName, outerHTML: "" };
    box.dispatchEvent({ type: "error", target });
    return target.outerHTML;
  };
  check("a video that cannot be played says so, and a thumbnail that fails is left alone", unplayed("VIDEO") === `<p>${VIDEO_UNSHOWN}</p>` && unplayed("IMG") === "", unplayed("VIDEO"));
  let answer;
  const asks = [];
  fetch = (at, options) => { asks.push(options.headers.Range); return new Promise(done => { answer = done; }); };
  const files = { ...ATTACHED_FILES, list: ["/s/a.txt", "/s/b.mp4"], url: p => p, look: async () => ({ size: 5e6 }) };
  const opened = openPicture("/s/a.txt", null, files), late = answer;
  press("ArrowRight");
  await turn();
  late({ ok: true, status: 200, text: async () => "late" });
  await opened;
  check("a text that arrives after a step to the next file is dropped", parts[".picstage"].innerHTML.includes("<video"), parts[".picstage"].innerHTML);
  press("ArrowLeft");
  answer({ ok: true, status: 206, text: async () => "start" });
  await turn();
  check("a long text shows its start and says so", asks[1] === "bytes=0-999999" && parts[".picstage"].innerHTML.includes("start") && parts[".piccap"].innerHTML.includes("only the first 1.0 MB"), parts[".piccap"].innerHTML);
  const taken = ["shiftKey", "altKey", "ctrlKey", "metaKey"].filter(held => {
    const ev = press("ArrowRight", { [held]: true });
    return PICTURE.path !== "/s/a.txt" || ev.stopped || ev.kept;
  });
  check("an arrow key with a modifier is left to the text's selection, and never reaches the board", !taken.length, taken);
  const plain = openPicture("/s/Makefile", null, files);
  answer({ ok: true, status: 206, text: async () => "all: <b>" });
  await plain;
  check("a file whose suffix says nothing is shown as a text", parts[".picstage"].innerHTML.includes("all: &lt;b&gt;</pre>") && parts[".piccap"].innerHTML.includes("only the first 1.0 MB"), parts[".picstage"].innerHTML);
  const broken = openPicture("/s/cut.txt", null, files);
  answer({ ok: true, status: 206, text: async () => { throw new TypeError("network error"); } });
  await broken;
  check("a text whose reply breaks off says it could not be read", parts[".picstage"].innerHTML.includes(FILE_UNREAD), parts[".picstage"].innerHTML);
  const boardClick = document.listeners.click.find(fn => String(fn).includes("openMention"));
  const link = { getAttribute: () => "http://127.0.0.1:1/#pr=12" };
  const inFile = { closest: sel => (sel === "a[href]" ? link : sel.split(", ").includes(".picfile") ? inFile : null), matches: () => false };
  openBoardLink = () => true;
  pointer("click", inFile, 0);
  const wasOpen = box.open;
  boardClick({ target: inFile, preventDefault() {} });
  check("a link in a file closes the viewer once it opened something in the board", wasOpen && !box.open, [wasOpen, box.open]);

  process.exit(fails ? 1 : 0);
})();
