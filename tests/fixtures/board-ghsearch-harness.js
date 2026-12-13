// Drives the page's `ghBody()`, `ghRowHTML()` and `ghResultsHTML()` over what
// `gh search issues` returns: a body is escaped, a late reply is dropped, and
// a row's overview is its sibling, not its child.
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
  body: "## Why\n\nThere is no way to see **what is left** before a release without leaving the board.\n\n- [x] Decide the panel's home\n- [ ] Read the build from `release-notes`\n\nSee [the epic](https://github.com/acme/rocket/issues/52).",
  truncated: false,
};

// -- the body is drawn, and is never trusted --------------------------------

const drawn = ghBody(REAL.body);
check("a heading is drawn rather than printed with its hashes",
  drawn.includes("<strong>Why</strong>") && !drawn.includes("## Why"), drawn.slice(0, 60));
check("bold is drawn", drawn.includes("<strong>what is left</strong>"));
check("a code span is drawn", drawn.includes("<code>release-notes</code>"));
check("a link keeps its label and its target",
  drawn.includes('href="https://github.com/acme/rocket/issues/52"') && drawn.includes(">the epic</a>"));
check("task boxes are drawn", drawn.includes("☑ Decide") && drawn.includes("☐ Read"));

const hostile = ghBody('<img src=x onerror="alert(1)"> and <script>bad()</script>');
check("markup in a body arrives as words, not as tags",
  !hostile.includes("<img") && !hostile.includes("<script") && hostile.includes("&lt;img"),
  hostile.slice(0, 70));

// A link is the one tag built from a body, so its target must be bounded.
const sneaky = ghBody("[click](javascript:alert(1))");
check("a javascript: link is left as text rather than built into an anchor",
  !sneaky.includes("<a "), sneaky);

STATE = { project: { repo: "acme/rocket" } };
const frame = "#1 0x00007f in **foo**()";
for (const [name, body, code] of [
  ["a fenced block", `see #2\n\`\`\`text\n${frame}\n\`\`\`\nand #3`, `\`\`\`text\n${frame}\n\`\`\``],
  ["and one cut before its closing fence", `see #2 and #3\n\`\`\`\n${frame}`, `\`\`\`\n${frame}`],
]) {
  const fenced = ghBody(body);
  check(`${name} stays as written, and the text around it keeps its mentions`,
    fenced.includes(`<code>${code}</code>`) && (fenced.match(/data-mention=/g) || []).length === 2, fenced);
}
STATE = null;

// -- the row, and the overview that opens under it --------------------------

GH_SEARCH = { query: "launch panel", state: "done", results: [REAL], open: null };
const closed = ghRowHTML(REAL, false);
check("a closed row carries the number, kind, state and author",
  closed.includes("#57") && closed.includes("issue · open") && closed.includes("octocat"));
check("a closed row shows no overview", !closed.includes("ghopen"));
check("the row is marked for opening", closed.includes('data-gh-open="57"'));

const open = ghRowHTML(REAL, true);
check("an open row draws the overview", open.includes("ghopen") && open.includes("<strong>Why</strong>"));
// The overview is a sibling when every div opened before it has closed.
// Inside the row, a click on it would bubble up and fold the row.
const before = open.slice(0, open.indexOf('<div class="ghopen"'));
const depth = (before.match(/<div\b/g) || []).length - (before.match(/<\/div>/g) || []).length;
check("the overview is the row's sibling, never its child", depth === 0,
  "div depth at the overview is " + depth);
check("the overview offers GitHub and the number, and no board action",
  open.includes(REAL.url) && open.includes('data-copy="#57"')
  && !open.toLowerCase().includes("converge") && !open.toLowerCase().includes("start work"));

const long = ghRowHTML(Object.assign({}, REAL, { truncated: true }), true);
check("a body that was cut says so", long.includes("longer — open it on GitHub"));

const empty = ghRowHTML(Object.assign({}, REAL, { body: "" }), true);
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
check("a hit is counted and listed", list.includes("<b>1</b> on GitHub") && list.includes("#57"));

// A reply that landed after the query changed.
GH_SEARCH = { query: "an older question", state: "done", results: [REAL], open: null };
const stale = ghResultsHTML("launch panel");
check("an answer to an older question is never drawn under the new one",
  !stale.includes("#57") && stale.includes("asking GitHub"), stale.slice(0, 90));

// A query with markup in it is echoed back into the note.
GH_SEARCH = { query: "<b>x</b>", state: "done", results: [], open: null };
check("the echoed query is escaped too", !ghResultsHTML("<b>x</b>").includes("<b>x</b>"));

process.exit(fails ? 1 : 0);
