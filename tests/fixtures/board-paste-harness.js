// Drives the page's `transferPaths()`, loaded by load-page.js.
//
// A pasted screenshot reaches the prompt as a path. The browser empties a
// paste's clipboard data once its event ends, at the handler's first `await`,
// so the bytes are taken before then.
let fails = 0;
function check(name, cond, detail) {
  if (cond) { console.log("  ok  " + name); return; }
  fails++;
  console.log("  FAIL " + name + (detail ? " — " + detail : ""));
}

let toasts = [];
let uploads = [];
let boardPaths = [];
let termPastes = [];
let dropRefused = false;
toast = msg => { toasts.push(msg); };
const later = () => new Promise(r => setTimeout(r, 5));
// Waits until every request a paste makes has answered. Node fires timers of one duration in the
// order they were set, so each turn lets every pending `fetch` take a step, however slow the machine.
const settled = async () => { for (let i = 0; i < 8; i++) await later(); };

fetch = async (url, opts) => {
  await later();
  if (url.startsWith("/api/clipboard/files")) {
    return { ok: true, json: async () => ({ paths: boardPaths }) };
  }
  if (url.startsWith("/api/term/paste")) {
    termPastes.push(JSON.parse(opts.body));
    return { ok: true, json: async () => ({ ok: true }) };
  }
  throw new Error("unexpected fetch " + url);
};

// Takes a file's upload, as the board's `/api/drop` does.
XMLHttpRequest = class {
  constructor() { this.upload = {}; }
  open(method, url) { if (!url.startsWith("/api/drop?")) throw new Error("unexpected request " + url); }
  setRequestHeader() {}
  async send(file) {
    await later();
    this.status = dropRefused ? 500 : 200;
    this.responseText = JSON.stringify(dropRefused ? { error: "disk full" } : { path: "/drops/" + file.name });
    if (!dropRefused) uploads.push(file);
    this.onload();
  }
};

// A clipboard whose contents vanish when the event that carried them ends.
function pasteData(files, uriList = "") {
  const dt = { live: true };
  Object.defineProperty(dt, "files", { get: () => (dt.live ? files : []) });
  dt.getData = type => (dt.live && type === "text/uri-list" ? uriList : "");
  return dt;
}

// A paste event carrying `files`, and `text` as the clipboard's plain text.
function pasteEvent(files, text = "", types = []) {
  const dt = pasteData(files);
  dt.types = types;
  dt.getData = type => (dt.live && type === "text" ? text : "");
  return { type: "paste", clipboardData: dt, preventDefault() {}, stopPropagation() {} };
}

// Dispatched as the browser does: the clipboard empties once the listeners return.
function pasteOn(node, files, text, types) {
  const ev = pasteEvent(files, text, types);
  node.dispatchEvent(ev);
  ev.clipboardData.live = false;
}

async function paste(dt, pasted = true) {
  const pending = transferPaths(dt, pasted);
  dt.live = false;
  return pending;
}

(async () => {
  const shot = { name: "image.png", size: 532947 };

  boardPaths = [];
  toasts = []; uploads = [];
  let got = await paste(pasteData([shot]));
  check("a screenshot the board cannot see on the pasteboard is uploaded from the paste",
    got.length === 1 && got[0] === "/drops/image.png" && uploads[0] === shot,
    JSON.stringify({ got, toasts }));
  check("and nothing says the paste was empty", toasts.length === 0, JSON.stringify(toasts));

  boardPaths = ["/Users/me/Desktop/Screenshot.png"];
  toasts = []; uploads = [];
  got = await paste(pasteData([shot]));
  check("a file the board finds on the pasteboard is named as-is, with no upload",
    got.length === 1 && got[0] === boardPaths[0] && uploads.length === 0, JSON.stringify(got));

  boardPaths = [];
  toasts = []; uploads = [];
  got = await paste(pasteData([], "file:///Users/me/notes%20one.txt"), false);
  check("a drop that names its file costs no copy",
    got.length === 1 && got[0] === "/Users/me/notes one.txt" && uploads.length === 0, JSON.stringify(got));

  toasts = []; uploads = [];
  got = await paste(pasteData([]));
  check("a paste with no file in it says so", got.length === 0 && toasts.length === 1, JSON.stringify(toasts));

  // A drop goes through the listeners `mountPathTarget` puts on the box.
  const box = document.createElement("div");
  const typed = [];
  const unmount = mountPathTarget(box, text => typed.push(text));
  const dropOn = async (node, type = "drop") => {
    const ev = {
      type, prevented: false, stopped: false,
      dataTransfer: Object.assign(pasteData([], "file:///Users/me/notes%20one.txt"), { types: ["Files"] }),
      preventDefault() { ev.prevented = true; }, stopPropagation() { ev.stopped = true; },
    };
    node.dispatchEvent(ev);
    await later();
    return ev;
  };
  let ev = await dropOn(box);
  check("a file dropped on a path target types its quoted path once",
    typed.length === 1 && typed[0] === "'/Users/me/notes one.txt' ", JSON.stringify(typed));
  check("and the drop stays with the target", ev.prevented && ev.stopped);
  ev = await dropOn(box, "dragover");
  check("a file dragged over a path target is offered as a copy",
    ev.prevented && ev.dataTransfer.dropEffect === "copy", ev.dataTransfer.dropEffect);

  unmount();
  ev = await dropOn(box);
  check("an unmounted path target takes no more drops", typed.length === 1 && !ev.prevented, JSON.stringify(typed));

  const stray = { dataTransfer: { types: ["Files"] }, prevented: false, preventDefault() { stray.prevented = true; } };
  refuseStrayFile(stray);
  check("a file dropped beside every target is refused",
    stray.prevented && stray.dataTransfer.dropEffect === "none", JSON.stringify(stray.dataTransfer));
  const words = { dataTransfer: { types: ["text/plain"] }, prevented: false, preventDefault() { words.prevented = true; } };
  refuseStrayFile(words);
  check("dragged text is left to the page", !words.prevented);

  // The wait for a file shows on the box it lands in.
  const field = document.createElement("textarea");
  const landed = [];
  const stopField = mountPathTarget(field, text => landed.push(text));
  boardPaths = [];
  toasts = []; uploads = [];
  pasteOn(field, [shot]);
  pasteOn(field, [shot]);
  check("a box marks the files still on their way", field.dataset.attaching === "2", field.dataset.attaching);
  await settled();
  check("and drops the mark once the last has landed",
    field.dataset.attaching === undefined && landed.length === 2, JSON.stringify({ mark: field.dataset.attaching, landed }));
  dropRefused = true;
  pasteOn(field, [shot]);
  await settled();
  dropRefused = false;
  check("a file the board refuses drops the mark too, and says why",
    field.dataset.attaching === undefined && landed.length === 2 && toasts[0] === "disk full",
    JSON.stringify({ mark: field.dataset.attaching, toasts }));
  stopField();

  // A mount on a container covers the fields it draws, and only those its selector names.
  const card = document.createElement("div");
  const answer = document.createElement("input");
  const options = document.createElement("div");
  answer.closest = sel => (sel === "[data-agown]" ? answer : null);
  const given = [];
  const stopCard = mountPathTarget(card, (text, box) => given.push([text, box === answer]), "[data-agown]");
  const pasteIn = (target, files, text) => {
    const ev = pasteEvent(files, text);
    ev.target = target;
    card.dispatchEvent(ev);
    ev.clipboardData.live = false;
  };
  boardPaths = [];
  toasts = []; uploads = [];
  pasteIn(answer, [shot]);
  check("a field drawn in a mounted container marks its own wait",
    answer.dataset.attaching === "1" && card.dataset.attaching === undefined,
    JSON.stringify({ field: answer.dataset.attaching, card: card.dataset.attaching }));
  await settled();
  check("and gets the path, with the field it was pasted into",
    JSON.stringify(given) === JSON.stringify([["/drops/image.png ", true]]), JSON.stringify(given));
  pasteIn(options, [shot]);
  await settled();
  check("a field the selector does not name is left alone", given.length === 1 && uploads.length === 1, JSON.stringify(given));
  stopCard();

  // The session box outlives each terminal mounted in it.
  Terminal = function () {
    return { options: {}, parser: { registerOscHandler() {} }, loadAddon() {}, registerLinkProvider() {},
      open() {}, onData() {}, onScroll() {}, onWriteParsed() {}, onResize() {},
      attachCustomKeyEventHandler() {}, dispose() {}, focus() {} };
  };
  fillTermHistory = async () => {};
  attachTermStream = () => {};
  for (const session of ["main", "review", "main"]) mountTerminal(session);
  const term = el("pv-term");
  term.dispatchEvent({ type: "paste", clipboardData: { getData: () => "typed text", files: [] },
    preventDefault() {}, stopPropagation() {} });
  await later();
  check("text pasted into a remounted terminal is sent once",
    termPastes.length === 1 && termPastes[0].session === "main" && termPastes[0].text === "typed text",
    JSON.stringify(termPastes));
  termPastes = [];
  await dropOn(term);
  await later();
  check("a file dropped on a remounted terminal types its path once",
    termPastes.length === 1 && termPastes[0].text === "'/Users/me/notes one.txt' ", JSON.stringify(termPastes));

  // A pasted file reaches the session as its path, never as the name the clipboard also carries.
  termPastes = []; uploads = [];
  boardPaths = [];
  pasteOn(term, [shot]);
  await settled();
  check("a screenshot pasted into a terminal types where the board stored it",
    termPastes.length === 1 && termPastes[0].text === "/drops/image.png ", JSON.stringify(termPastes));
  termPastes = [];
  boardPaths = ["/Users/me/notes one.txt"];
  pasteOn(term, [shot], "notes one.txt");
  await settled();
  check("a file copied in the Finder types its path, not its name",
    termPastes.length === 1 && termPastes[0].text === "'/Users/me/notes one.txt' ", JSON.stringify(termPastes));

  // An office app copies an image of the cells beside their text and HTML.
  const office = [{ name: "image.png", size: 4096 }];
  const officeTypes = ["text/plain", "text/html", "Files"];
  const message = document.createElement("textarea");
  const attached = [];
  const stopMessage = mountPathTarget(message, text => attached.push(text));
  termPastes = []; uploads = [];
  boardPaths = [];
  pasteOn(term, office, "1\t2", officeTypes);
  pasteOn(message, office, "1\t2", officeTypes);
  await settled();
  check("cells copied from a spreadsheet paste into a terminal as their text",
    termPastes.length === 1 && termPastes[0].text === "1\t2" && uploads.length === 0, JSON.stringify(termPastes));
  check("and a message box leaves them to the browser",
    message.dataset.attaching === undefined && attached.length === 0, JSON.stringify(attached));
  stopMessage();

  process.exit(fails ? 1 : 0);
})();
