// Loads the board page's scripts into a node `vm` context, so a test can call
// the page's own functions without a browser.
//
//   PKG=<package dir> node tests/fixtures/load-page.js <harness.js | -> [--search '?fixture=1'] [--page welcome.html]
//
// `--search` also takes a whole address, such as `file:///web/index.html`.
// The page scripts run in order, then `web/js/fixture.js`, all but `boot.js`.
// The harness shares their context and stubs a page global by assigning to it,
// never by redeclaring it. The DOM is a stand-in with one fake element per id.
"use strict";

const fs = require("fs");
const path = require("path");
const vm = require("vm");

// `tests/lib.sh` names the package directory, and `page_js` passes it on.
if (!process.env.PKG) throw new Error("PKG is unset, so the page cannot be found");
const WEB = path.join(process.env.PKG, "web");
const SKIPPED = new Set(["js/boot.js"]);
const BOARD_PAGE = "index.html";

// The page's scripts in the order its markup loads them, then the board's fixture.
function pageScripts(page) {
  const html = fs.readFileSync(path.join(WEB, page), "utf8");
  const named = [...html.matchAll(/<script src="(js\/[^"]+)"><\/script>/g)].map(m => m[1]);
  if (!named.length) throw new Error(`${page} names no js/ scripts`);
  return [...named.filter(n => !SKIPPED.has(n)), ...(page === BOARD_PAGE ? ["js/fixture.js"] : [])];
}

class ClassList {
  constructor() { this.names = new Set(); }
  add(...n) { n.forEach(x => this.names.add(x)); }
  remove(...n) { n.forEach(x => this.names.delete(x)); }
  contains(n) { return this.names.has(n); }
  toggle(n, force) {
    const on = force === undefined ? !this.names.has(n) : !!force;
    if (on) this.names.add(n); else this.names.delete(n);
    return on;
  }
  toString() { return [...this.names].join(" "); }
}

class FakeElement {
  constructor(tag, id) {
    this.tagName = String(tag || "div").toUpperCase();
    this.id = id || "";
    this.hidden = false;
    this.disabled = false;
    this.value = "";
    this.textContent = "";
    this.innerHTML = "";
    this.title = "";
    // Non-enumerable, so a style still reads as the plain object a check compares.
    this.style = Object.defineProperties({}, {
      setProperty: { value(k, v) { this[k] = String(v); } },
      removeProperty: { value(k) { delete this[k]; } },
    });
    this.dataset = {};
    this.classList = new ClassList();
    this.attributes = {};
    this.children = [];
    this.listeners = {};
    this.parentNode = null;
    this.scrollTop = 0;
    this.scrollHeight = 0;
    this.clientHeight = 0;
    this.selectionStart = 0;
    this.selectionEnd = 0;
  }
  get className() { return this.classList.toString(); }
  set className(v) { this.classList = new ClassList(); String(v).split(/\s+/).filter(Boolean).forEach(c => this.classList.add(c)); }
  get firstChild() { return this.children[0] || null; }
  setAttribute(k, v) { this.attributes[k] = String(v); }
  getAttribute(k) { return k in this.attributes ? this.attributes[k] : null; }
  removeAttribute(k) { delete this.attributes[k]; }
  hasAttribute(k) { return k in this.attributes; }
  addEventListener(type, fn) { (this.listeners[type] = this.listeners[type] || []).push(fn); }
  removeEventListener(type, fn) { this.listeners[type] = (this.listeners[type] || []).filter(f => f !== fn); }
  dispatchEvent(ev) { (this.listeners[ev.type] || []).forEach(f => f(ev)); return true; }
  appendChild(c) { this.children.push(c); c.parentNode = this; return c; }
  append(...cs) { cs.forEach(c => { if (typeof c === "object") this.appendChild(c); }); }
  prepend(...cs) { cs.reverse().forEach(c => { this.children.unshift(c); c.parentNode = this; }); }
  insertBefore(c) { return this.appendChild(c); }
  removeChild(c) { this.children = this.children.filter(x => x !== c); return c; }
  remove() { if (this.parentNode) this.parentNode.removeChild(this); }
  replaceChildren(...cs) { this.children = []; this.append(...cs); }
  querySelector() { return null; }
  querySelectorAll() { return []; }
  closest() { return null; }
  contains(other) { return other === this; }
  matches() { return false; }
  focus() {}
  blur() {}
  click() { this.dispatchEvent({ type: "click", target: this }); }
  select() {}
  // A prompt field with no file in it, which has nothing to wait for.
  holdFor() { return false; }
  release() {}
  holdOn() {}
  dropHistory() {}
  chips() { return []; }
  putAhead(text) { this.value = this.value.trim() ? `${text}\n\n${this.value}` : text; }
  rangeOf() { return this; }
  atStart() { return !this.selectionStart && !this.selectionEnd; }
  setSelectionRange(a, b) { this.selectionStart = a; this.selectionEnd = b; }
  setRangeText(text, start, end) {
    const value = this.value || "";
    this.value = value.slice(0, start) + text + value.slice(end);
    this.selectionStart = this.selectionEnd = start + text.length;
  }
  scrollIntoView() {}
  scrollTo() {}
  getBoundingClientRect() { return { top: 0, left: 0, right: 0, bottom: 0, width: 0, height: 0 }; }
}

function makeDocument() {
  const byId = new Map();
  const listeners = {};
  const documentElement = new FakeElement("html");
  return {
    byId,
    listeners,
    documentElement,
    body: new FakeElement("body"),
    head: new FakeElement("head"),
    activeElement: null,
    hidden: false,
    visibilityState: "visible",
    fonts: { ready: new Promise(() => {}), check: () => true },
    getElementById(id) {
      if (!byId.has(id)) byId.set(id, new FakeElement("div", id));
      return byId.get(id);
    },
    createElement: tag => new FakeElement(tag),
    createTextNode: text => ({ textContent: String(text), nodeType: 3 }),
    createDocumentFragment: () => new FakeElement("fragment"),
    querySelector: () => null,
    querySelectorAll: () => [],
    // Those of the capture phase first, as the browser calls them.
    addEventListener(type, fn, capture) {
      const all = listeners[type] = listeners[type] || [];
      all.capturing = all.capturing || 0;
      all.splice(capture === true ? all.capturing++ : all.length, 0, fn);
    },
    removeEventListener() {},
    execCommand: () => false,
    hasFocus: () => true,
    getSelection: () => null,
  };
}

function makeStorage() {
  const data = new Map();
  return {
    getItem: k => (data.has(k) ? data.get(k) : null),
    setItem: (k, v) => { data.set(k, String(v)); },
    removeItem: k => { data.delete(k); },
    clear: () => data.clear(),
    key: i => [...data.keys()][i] ?? null,
    get length() { return data.size; },
  };
}

// Load-time timers are unref'd so they never keep node alive. Harness timers are real.
const unrefd = make => (...args) => {
  const t = make(...args);
  if (t && t.unref) t.unref();
  return t;
};

function loadPage({ search = "", page = BOARD_PAGE } = {}) {
  const document = makeDocument();
  const location = new URL(search, "http://127.0.0.1:8000/");
  const sandbox = {
    console, process, require, Buffer, URL, URLSearchParams, TextEncoder, TextDecoder,
    AbortController, structuredClone, queueMicrotask, atob, btoa, performance,
    setTimeout: unrefd(setTimeout), setInterval: unrefd(setInterval),
    clearTimeout, clearInterval,
    document,
    location,
    history: {
      state: null,
      replaceState(state, _title, url) { this.state = structuredClone(state); if (url) location.href = String(url); },
      pushState() {}, back() {},
    },
    localStorage: makeStorage(),
    sessionStorage: makeStorage(),
    navigator: { platform: "MacIntel", userAgent: "node", clipboard: { writeText: async () => {} } },
    getComputedStyle: () => ({ getPropertyValue: () => "", visibility: "visible", lineHeight: "20px" }),
    matchMedia: () => ({ matches: false, addEventListener() {} }),
    requestAnimationFrame: fn => setTimeout(fn, 0),
    cancelAnimationFrame: clearTimeout,
    fetch: async () => { throw new Error("fetch is not stubbed in this harness"); },
    EventSource: class { close() {} },
    Event,
    HTMLElement: class {},
    customElements: { define() {} },
    XMLHttpRequest: class { constructor() { throw new Error("XMLHttpRequest is not stubbed in this harness"); } },
    open: () => null,
    getSelection: () => null,
    devicePixelRatio: 1,
    innerWidth: 1440,
    innerHeight: 900,
  };
  const context = vm.createContext(sandbox);
  vm.runInContext(
    "globalThis.window = globalThis; globalThis.self = globalThis;"
      + "globalThis.windowListeners = {}; globalThis.removeEventListener = () => {};"
      + "globalThis.addEventListener = (type, fn) => { (windowListeners[type] = windowListeners[type] || []).push(fn); };",
    context,
  );
  for (const name of pageScripts(page)) {
    const file = path.join(WEB, name);
    vm.runInContext(fs.readFileSync(file, "utf8"), context, { filename: file });
  }
  sandbox.setTimeout = setTimeout;
  sandbox.setInterval = setInterval;
  sandbox.requestAnimationFrame = fn => setTimeout(fn, 0);
  return context;
}

function runHarness(context, source, filename) {
  return vm.runInContext(source, context, { filename });
}

module.exports = { loadPage, runHarness, FakeElement };

if (require.main === module) {
  const args = process.argv.slice(2);
  let search = "";
  let page;
  const files = [];
  for (let i = 0; i < args.length; i++) {
    if (args[i] === "--search") search = args[++i];
    else if (args[i] === "--page") page = args[++i];
    else files.push(args[i]);
  }
  if (!files.length) {
    console.error("usage: load-page.js <harness.js | -> [--search '?a=b'] [--page x.html]");
    process.exit(2);
  }
  const context = loadPage({ search, page });
  for (const f of files) {
    const source = f === "-" ? fs.readFileSync(0, "utf8") : fs.readFileSync(f, "utf8");
    runHarness(context, source, f === "-" ? "stdin.js" : path.resolve(f));
  }
}
