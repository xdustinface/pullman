// Loads the board page's scripts into a node `vm` context, so a test can call
// the page's own functions without a browser.
//
//   node tests/fixtures/load-page.js <harness.js | -> [--search '?fixture=1']
//
// The scripts named by `web/index.html` run in page order, then
// `web/js/fixture.js`, all except `boot.js`, which starts polling. The harness
// then runs in the same context, so it sees every page global by its bare name,
// and assigns to one to stub it (`toast = () => {}`, `STATE = {...}`). A
// harness cannot redeclare a page name with `const`, `let` or `function`.
//
// The DOM is a stand-in: enough for the page's top-level code to run and for a
// function under test to read and write elements. `document.getElementById`
// hands out one fake element per id, so a harness sets one up with
// `el("x").value = ...` and reads what the page wrote with `el("x").innerHTML`.
"use strict";

const fs = require("fs");
const path = require("path");
const vm = require("vm");

const WEB = path.resolve(__dirname, "../../web");
const SKIPPED = new Set(["js/boot.js"]);

// The page's scripts in the order `index.html` loads them, then the fixture.
function pageScripts() {
  const html = fs.readFileSync(path.join(WEB, "index.html"), "utf8");
  const named = [...html.matchAll(/<script src="(js\/[^"]+)"><\/script>/g)].map(m => m[1]);
  if (!named.length) throw new Error("index.html names no js/ scripts");
  return [...named.filter(n => !SKIPPED.has(n)), "js/fixture.js"];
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
  setSelectionRange(a, b) { this.selectionStart = a; this.selectionEnd = b; }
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
    addEventListener(type, fn) { (listeners[type] = listeners[type] || []).push(fn); },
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

// A timer the page starts while it loads must not keep node alive once the
// harness is done, so load-time timers are unref'd. Harness timers are real.
const unrefd = make => (...args) => {
  const t = make(...args);
  if (t && t.unref) t.unref();
  return t;
};

function loadPage({ search = "" } = {}) {
  const document = makeDocument();
  const location = new URL(`http://127.0.0.1:8000/${search}`);
  const sandbox = {
    console, process, require, Buffer, URL, URLSearchParams, TextEncoder, TextDecoder,
    AbortController, structuredClone, queueMicrotask, atob, btoa,
    setTimeout: unrefd(setTimeout), setInterval: unrefd(setInterval),
    clearTimeout, clearInterval,
    document,
    location,
    history: { replaceState() {}, pushState() {}, back() {} },
    localStorage: makeStorage(),
    sessionStorage: makeStorage(),
    navigator: { platform: "MacIntel", userAgent: "node", clipboard: { writeText: async () => {} } },
    getComputedStyle: () => ({ getPropertyValue: () => "", visibility: "visible" }),
    matchMedia: () => ({ matches: false, addEventListener() {} }),
    requestAnimationFrame: fn => setTimeout(fn, 0),
    cancelAnimationFrame: clearTimeout,
    fetch: async () => { throw new Error("fetch is not stubbed in this harness"); },
    EventSource: class { close() {} },
    confirm: () => false,
    alert: () => {},
    open: () => null,
    getSelection: () => null,
    devicePixelRatio: 1,
    innerWidth: 1440,
    innerHeight: 900,
  };
  const context = vm.createContext(sandbox);
  vm.runInContext(
    "globalThis.window = globalThis; globalThis.self = globalThis;"
      + "globalThis.addEventListener = () => {}; globalThis.removeEventListener = () => {};",
    context,
  );
  for (const name of pageScripts()) {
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
  const files = [];
  for (let i = 0; i < args.length; i++) {
    if (args[i] === "--search") search = args[++i];
    else files.push(args[i]);
  }
  if (!files.length) {
    console.error("usage: load-page.js <harness.js | -> [--search '?a=b']");
    process.exit(2);
  }
  const context = loadPage({ search });
  for (const f of files) {
    const source = f === "-" ? fs.readFileSync(0, "utf8") : fs.readFileSync(f, "utf8");
    runHarness(context, source, f === "-" ? "stdin.js" : path.resolve(f));
  }
}
