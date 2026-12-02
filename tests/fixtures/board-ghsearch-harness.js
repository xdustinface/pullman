// Drives the page's `ghBody()`, `ghRowHTML()` and `ghResultsHTML()` over what
// `gh search issues` really returns. Run by `tests/fixtures/load-page.js`.
//
// The hazards here are all silent. A body is somebody else's text arriving in
// a page that builds HTML by concatenation, so anything in it that looks like
// markup must come out as words. A result whose reply landed after the reader
// moved on must not be drawn under the new query. And the row and its overview
// are siblings rather than parent and child, which is what stops a click on the
// overview folding the thing it was reading — so the shape is pinned too.
let fails = 0;
function check(name, ok, detail) {
  if (ok) { console.log("  ok  " + name); return; }
  fails++;
  console.log("  FAIL " + name + (detail ? " — " + detail : ""));
}

// Real shape, from `gh search issues --repo patchly-gold/patchly "launch panel"`.
const REAL = {
  number: 3724, title: "feat(scripts): ops board Launch panel — what is left",
  state: "open", pull: false, author: "xdustinface",
  labels: ["board", "epic"], updated: "2026-08-18T04:11:52Z", comments: 14,
  url: "https://github.com/patchly-gold/patchly/issues/3724",
  body: "## Why\n\nThere is no way to see **what is left** before a release without leaving the board.\n\n- [x] Decide the panel's home\n- [ ] Read the build from `history-ios`\n\nSee [the epic](https://github.com/patchly-gold/patchly/issues/3722).",
  truncated: false,
};

// -- the body is drawn, and is never trusted --------------------------------

const drawn = ghBody(REAL.body);
check("a heading is drawn rather than printed with its hashes",
  drawn.includes("<strong>Why</strong>") && !drawn.includes("## Why"), drawn.slice(0, 60));
check("bold is drawn", drawn.includes("<strong>what is left</strong>"));
check("a code span is drawn", drawn.includes("<code>history-ios</code>"));
check("a link keeps its label and its target",
  drawn.includes('href="https://github.com/patchly-gold/patchly/issues/3722"') && drawn.includes(">the epic</a>"));
check("task boxes are drawn", drawn.includes("☑ Decide") && drawn.includes("☐ Read"));

// Somebody else's text, in a page that builds HTML by concatenation.
const hostile = ghBody('<img src=x onerror="alert(1)"> and <script>bad()</script>');
check("markup in a body arrives as words, not as tags",
  !hostile.includes("<img") && !hostile.includes("<script") && hostile.includes("&lt;img"),
  hostile.slice(0, 70));

// A link is the one tag built from a body, so its target must be bounded.
const sneaky = ghBody("[click](javascript:alert(1))");
check("a javascript: link is left as text rather than built into an anchor",
  !sneaky.includes("<a "), sneaky);

// -- the row, and the overview that opens under it --------------------------

GH_SEARCH = { query: "launch panel", state: "done", results: [REAL], open: null };
const closed = ghRowHTML(REAL);
check("a closed row carries the number, kind, state and author",
  closed.includes("#3724") && closed.includes("issue · open") && closed.includes("xdustinface"));
check("a closed row shows no overview", !closed.includes("ghopen"));
check("the row is marked for opening", closed.includes('data-gh-open="3724"'));

GH_SEARCH.open = 3724;
const open = ghRowHTML(REAL);
check("an open row draws the overview", open.includes("ghopen") && open.includes("<strong>Why</strong>"));
// Counted rather than pattern-matched: the overview is a sibling exactly when
// every div opened before it has also closed. Inside the row, a click on its
// buttons would bubble to the row and fold shut the thing being read.
const before = open.slice(0, open.indexOf('<div class="ghopen"'));
const depth = (before.match(/<div\b/g) || []).length - (before.match(/<\/div>/g) || []).length;
check("the overview is the row's sibling, never its child", depth === 0,
  "div depth at the overview is " + depth);
check("the overview offers GitHub and the number, and no board action",
  open.includes(REAL.url) && open.includes('data-copy="#3724"')
  && !open.toLowerCase().includes("converge") && !open.toLowerCase().includes("start work"));

const long = ghRowHTML(Object.assign({}, REAL, { truncated: true }));
check("a body that was cut says so", long.includes("longer — open it on GitHub"));

const empty = ghRowHTML(Object.assign({}, REAL, { body: "" }));
check("an empty body reads as no description", empty.includes("No description"));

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
check("a hit is counted and listed", list.includes("<b>1</b> on GitHub") && list.includes("#3724"));

// The reply that landed late. The state object carries the query it belongs to
// precisely so this cannot be drawn under words that did not ask for it.
GH_SEARCH = { query: "an older question", state: "done", results: [REAL], open: null };
const stale = ghResultsHTML("launch panel");
check("an answer to an older question is never drawn under the new one",
  !stale.includes("#3724") && stale.includes("asking GitHub"), stale.slice(0, 90));

// A query with markup in it is echoed back into the note.
GH_SEARCH = { query: "<b>x</b>", state: "done", results: [], open: null };
check("the echoed query is escaped too", !ghResultsHTML("<b>x</b>").includes("<b>x</b>"));

process.exit(fails ? 1 : 0);
