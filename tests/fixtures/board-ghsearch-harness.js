// Drives the page's `ghRowHTML()` and `ghResultsHTML()` over what `/api/search` returns:
// a late reply is dropped, a row's overview is its sibling, not its child, and the
// description in it is read when the row opens.
let fails = 0;
function check(name, ok, detail) {
  if (ok) { console.log("  ok  " + name); return; }
  fails++;
  console.log("  FAIL " + name + (detail ? " — " + detail : ""));
}

// The shape `gh search issues --repo acme/rocket "launch panel"` returns.
const REAL = {
  number: 57, title: "feat(web): a release checklist panel — what is left",
  state: "open", pull: false, author: "octocat",
  labels: ["board", "epic"], updated: "2026-08-18T04:11:52Z", comments: 14,
  url: "https://github.com/acme/rocket/issues/57",
};

// -- the row, and the overview that opens under it --------------------------

GH_SEARCH = { query: "launch panel", state: "done", results: [REAL], open: null };
const closed = ghRowHTML(REAL, false);
check("a closed row carries the number, kind, state and author",
  closed.includes("#57") && closed.includes("issue · open") && closed.includes("octocat"));
check("a closed row shows no overview", !closed.includes("ghopen"));
check("the row is marked for opening", closed.includes('data-gh-open="57"'));

const open = ghRowHTML(REAL, true);
check("an open row draws the overview", open.includes("ghopen") && open.includes("Reading the description"));
// The overview is a sibling when every div opened before it has closed.
// Inside the row, a click on it would bubble up and fold the row.
const before = open.slice(0, open.indexOf('<div class="ghopen"'));
const depth = (before.match(/<div\b/g) || []).length - (before.match(/<\/div>/g) || []).length;
check("the overview is the row's sibling, never its child", depth === 0,
  "div depth at the overview is " + depth);
check("the overview offers GitHub and the number, and no board action",
  open.includes(REAL.url) && open.includes('data-copy="#57"')
  && !open.toLowerCase().includes("converge") && !open.toLowerCase().includes("start work"));

// -- the list, and what it says while it does not have an answer ------------

GH_SEARCH = { query: "launch panel", state: "loading", results: [], open: null };
const loading = ghResultsHTML("launch panel");
check("while asking, it says nothing local matched and that GitHub is being asked",
  loading.includes("Nothing on the board matches") && loading.includes("asking GitHub"));

GH_SEARCH = { query: "launch panel", state: "done", results: [], open: null };
check("a genuine miss says so once, for both places",
  ghResultsHTML("launch panel").includes("here or on GitHub"));

GH_SEARCH = { query: "launch panel", state: "done", results: [REAL], open: null };
const list = ghResultsHTML("launch panel");
check("a hit is counted and listed", list.includes("<b>1</b> on GitHub") && list.includes("#57"));

// A reply that landed after the query changed.
GH_SEARCH = { query: "an older question", state: "done", results: [REAL], open: null };
const stale = ghResultsHTML("launch panel");
check("an answer to an older question is never drawn under the new one",
  !stale.includes("#57") && stale.includes("asking GitHub"), stale.slice(0, 90));

// A query with markup in it is echoed back into the note.
GH_SEARCH = { query: "<b>x</b>", state: "done", results: [], open: null };
check("the echoed query is escaped too", !ghResultsHTML("<b>x</b>").includes("<b>x</b>"));

// -- the description, read when the row opens -------------------------------

(async () => {
  const asked = [];
  let redrawn = 0;
  const read = async (row, body, ok = true) => {
    fetch = async url => { asked.push(url); return { ok, status: ok ? 200 : 502, json: async () => body }; };
    await readDescription(row, () => { redrawn++; });
    return ghRowHTML(row, true);
  };
  const html = "<details><summary>Notes</summary><p>v2</p></details>";
  const drawn = await read(REAL, { description: { id: "I_1", html } });
  check("an issue's description is read from the issue, and drawn as GitHub rendered it",
    asked[0] === "/api/issue?number=57" && redrawn === 1 && drawn.includes(`data-body="I_1">${html}</div>`), drawn);
  await read({ ...REAL, pull: true }, { description: { html } });
  check("a pull request's is read from the pull request", asked[1] === "/api/pr-opening?number=57", asked[1]);
  check("an empty one reads as no description", (await read(REAL, { description: { html: "" } })).includes("No description"));
  const failed = await read(REAL, { error: "<b>down</b>" }, false);
  check("one that cannot be read says why, as text", failed.includes("could not be read: &lt;b&gt;down"), failed);

  // The poll redraws the column, so a fold the reader opened has to be opened again.
  let fold = { open: true };
  const host = el("b-ready");
  host.querySelectorAll = () => [{ dataset: { body: "I_1" }, querySelectorAll: sel => sel === "details" ? [fold] : [] }];
  Object.defineProperty(host, "innerHTML", { set() { fold = { open: false }; } });
  STATE = { pulls: [], summary: {}, panels: { github: { present: true, data: {} } } };
  renderMergeQueue();
  check("a fold opened in a description stays open when the queue is drawn again", fold.open === true);

  process.exit(fails ? 1 : 0);
})();
