// Drives `transferPaths()` (extracted from scripts/board/web/index.html).
//
// The invariant: a pasted screenshot reaches the prompt as a path whether or
// not the board can read the pasteboard itself. The browser empties a paste's
// clipboard data as soon as its event has been dispatched, which is the first
// `await` in the handler, so the bytes have to be taken before the board is
// asked. Read afterwards, a capture the board could not see came back as "that
// drop had no file in it".
let fails = 0;
function check(name, cond, detail) {
  if (cond) { console.log("  ok  " + name); return; }
  fails++;
  console.log("  FAIL " + name + (detail ? " — " + detail : ""));
}

const TOKEN = "t";
let toasts = [];
let uploads = [];
let boardPaths = [];
function toast(msg) { toasts.push(msg); }
const later = () => new Promise(r => setTimeout(r, 5));

async function fetch(url, opts) {
  await later();
  if (url.startsWith("/api/clipboard/files")) {
    return { ok: true, json: async () => ({ paths: boardPaths }) };
  }
  if (url.startsWith("/api/drop")) {
    uploads.push(opts.body);
    return { ok: true, json: async () => ({ path: "/drops/" + opts.body.name }) };
  }
  throw new Error("unexpected fetch " + url);
}

// A clipboard whose contents vanish when the event that carried them ends,
// the way WebKit's and Chrome's do.
function pasteData(files, uriList = "") {
  const dt = { live: true };
  Object.defineProperty(dt, "files", { get: () => (dt.live ? files : []) });
  dt.getData = type => (dt.live && type === "text/uri-list" ? uriList : "");
  return dt;
}

// Calls the page's code the way the event does: synchronously, with the event
// over by the time the first await yields.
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

  process.exit(fails ? 1 : 0);
})();
