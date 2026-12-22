// Drives the Pull requests tab over stubbed `/api/pulls` replies: what each filter and
// page asks for, a failure and its retry, a stale reply dropped, and what a row opens.
// The sidebar's counts are answered apart, as the board answers them.
let fails = 0;
function check(name, ok, detail) {
  if (ok) { console.log("  ok  " + name); return; }
  fails++;
  console.log("  FAIL " + name + (detail ? " — " + detail : ""));
}

function row(n, over) {
  return Object.assign({ number: n, title: "t" + n, state: "open", draft: false, pull: true, author: "octocat",
    labels: [{ name: "web", color: "ff0000" }], updated: "2026-12-06T10:00:00Z", closed: "", comments: 2,
    review: "APPROVED", checks: "failure", check_counts: { passed: 3, failed: 2, running: 1 }, additions: 5, deletions: 1,
    head: "fix/web", base: "main", conflict: false, reviewers: [],
    url: "https://github.com/acme/rocket/pull/" + n }, over);
}

// Each request is answered by hand, so a test decides the order replies land in.
const asked = [], counted = [];
fetch = url => new Promise(resolve => (url.startsWith("/api/pulls/counts") ? counted : asked).push({ url, resolve }));
const answer = (i, body, status, from = asked) => from[i].resolve({
  ok: (status || 200) < 400, status: status || 200, json: async () => body });
const settle = () => new Promise(r => setTimeout(r, 0));
const list = () => el("pull-list").innerHTML;
const side = () => el("pull-side").innerHTML;
// The sidebar's buttons as "name count", with a * in front of a picked one.
const picks = () => [...side().matchAll(/<button class="fpick[^>]*?(?:aria-pressed="(\w+)")?>.*?<span class="nm"[^>]*>(.*?)<\/span>(?:<span class="n">(.*?)<\/span>)?/gs)]
  .map(([, on, name, n]) => `${on === "true" ? "*" : ""}${name} ${n || ""}`.trim());
const click = attrs => pullsClick({ target: { closest: sel => {
  const name = (sel.match(/^\[([\w-]+)\]$/) || [])[1];
  if (!name || !(name in attrs)) return null;
  const camel = key => key.replace(/^data-/, "").replace(/-(\w)/g, (_, c) => c.toUpperCase());
  return { dataset: Object.fromEntries(Object.entries(attrs).map(([key, value]) => [camel(key), value])), disabled: false };
} } });

const pick = (filter, value) => click({ "data-pull-filter": filter, "data-value": value });

STATE = { project: { trunk: "main" }, pulls: [{ number: 7, title: "on the board" }], review_pulls: [], features: { github: true } };
const opened = [];
openPRView = n => opened.push(n);

// The page's stand-in finds no element, so the tab's count is handed over here.
const tab = { textContent: "" };
document.querySelectorAll = sel => sel === "[data-pull-count]" ? [tab] : [];

(async () => {
  showDeck("pulls");
  check("opening the tab asks for the first page of the open ones",
    asked.length === 1 && asked[0].url === "/api/pulls?page=1&state=open&sort=updated", asked[0] && asked[0].url);
  check("while asking, it says so, undimmed",
    /class="ghwait"/.test(list()) && !el("pull-list").classList.contains("reading"), list());

  answer(0, { ok: true, total: 60, page: 1, pages: 3, results: [row(1), row(2, { draft: true, review: "" }), row(7)] });
  await settle();
  check("the rows are drawn", list().includes("#1") && list().includes("#2") && list().includes("#7"));
  check("a row says whose it is, its review and its checks",
    list().includes(">octocat<") && list().includes("Approved") && list().includes("2 failing")
      && list().includes('title="3 passed, 2 failed, 1 running or waiting"'), list());
  check("the page numbers show, the first one current and Previous off",
    /aria-current="page">1</.test(list()) && /data-pull-page="0" disabled/.test(list()) && list().includes('data-pull-page="3"'));
  check("the bar over the list says how many there are", el("pull-sum").innerHTML === "60 pull requests", el("pull-sum").innerHTML);
  check("and so does the tab", tab.textContent === 60, tab.textContent);

  click({ "data-pull-page": "2" });
  check("a page number asks for that page", asked[1].url === "/api/pulls?page=2&state=open&sort=updated", asked[1].url);
  answer(1, { error: "GitHub did not answer" }, 502);
  await settle();
  check("a failed page says why and offers to try again",
    list().includes("GitHub did not answer") && list().includes("Try again"));
  check("a failed read of the open ones drops the tab's count", tab.textContent === "", tab.textContent);
  click({ "data-pull-page": "2" });
  check("trying again asks for the same page", asked[2].url === "/api/pulls?page=2&state=open&sort=updated", asked[2].url);

  click({ "data-pull-state": "merged" });
  check("another state starts over from its first page",
    asked[3].url === "/api/pulls?page=1&state=merged&sort=updated", asked[3].url);
  answer(2, { ok: true, total: 60, page: 2, pages: 3, results: [row(9)] });
  await settle();
  check("a reply to a read that was replaced is dropped", !list().includes("#9"));
  answer(3, { ok: true, total: 1, page: 1, pages: 1, results: [row(4, { state: "merged", closed: "2026-12-05T10:00:00Z" })] });
  await settle();
  check("one page shows no page numbers", list().includes("#4") && !list().includes("pager"));

  pick("author", "-@me");
  check("a pick in the sidebar filters, and starts over from the first page",
    asked[4].url === "/api/pulls?page=1&state=merged&author=-%40me&sort=updated", asked[4].url);
  answer(4, { ok: true, total: 0, page: 1, pages: 1, results: [] });
  await settle();
  check("nothing found says so", list().includes("No pull requests match these filters"));
  check("a picked filter shows as picked, with a way to clear it",
    picks().includes("*Everyone but you") && el("pull-sum").innerHTML.includes("Clear filters"), picks());
  click({ "data-pull-clear": "" });
  check("clearing keeps the state and drops the filters",
    asked[5].url === "/api/pulls?page=1&state=merged&sort=updated", asked[5].url);
  answer(5, { ok: true, total: 2, page: 1, pages: 1, results: [row(1), row(7)] });
  await settle();

  click({ "data-pull-row": "1" });
  check("a row the board does not hold unfolds, and asks for its description",
    list().includes("Reading the description") && asked[6].url === "/api/pr-opening?number=1" && !opened.length, asked[6].url);
  const text = '<details><summary>Notes</summary><input type="checkbox" data-ghtask="0"> the body 1</details>';
  answer(6, { ok: true, description: { id: "PR_1", html: text } });
  await settle();
  check("the description is drawn as GitHub rendered it, its task boxes off",
    list().includes(text.replace('data-ghtask="0"', "disabled")), list());
  check("the preview opens Files changed for review", list().includes('data-review-open="1"'));
  stagePullRow("1", true);
  check("a row converted to a draft says so at once, and stays unfolded",
    PULLS.rows[0].draft === true && list().includes('data-state="draft"') && list().includes("the body 1"));
  click({ "data-pull-row": "1" });
  check("and folds it again", !list().includes("the body 1"));
  click({ "data-pull-row": "1" });
  check("unfolded again, it is read again rather than shown as it was",
    asked[7].url === asked[6].url && !list().includes("the body 1"));
  answer(7, { error: "GitHub did not answer" }, 502);
  await settle();
  check("a description that cannot be read says why", list().includes("could not be read: GitHub did not answer."));
  click({ "data-pull-row": "7" });
  check("a row the board holds opens its view", opened.join() === "7");

  click({ "data-pull-state": "open" });
  answer(8, { ok: true, total: 60, page: 1, pages: 3, results: [row(1)] });
  await settle();
  click({ "data-pull-state": "merged" });
  answer(9, { ok: true, total: 1, page: 1, pages: 1, results: [row(4, { state: "merged" })] });
  await settle();
  click({ "data-pull-state": "open" });
  check("back on the open ones, the tab keeps their count while it reads, never another state's",
    tab.textContent === 60, tab.textContent);

  pick("author", "octocat");
  check("an author picked from the page shows as picked", picks().includes("*octocat"), picks());
  check("picking it again takes it off", (pick("author", "octocat"), !picks().includes("*octocat")), picks());

  click({ "data-pull-page": "3" });
  answer(asked.length - 1, { ok: true, total: 30, page: 3, pages: 2, results: [] });
  await settle();
  check("a page gone past the end reads the last page instead",
    asked[asked.length - 1].url.startsWith("/api/pulls?page=2&"), asked[asked.length - 1].url);
  answer(asked.length - 1, { ok: true, total: 30, page: 2, pages: 2, results: [row(8)] });
  await settle();
  check("and draws its rows", list().includes("#8") && /aria-current="page">2</.test(list()), list());

  check("a title is drawn as text", !pullRowHTML(row(5, { title: "<img src=x>" }), false).includes("<img"));
  check("an author is drawn as text", !pullRowHTML(row(5, { author: "<b>x</b>" }), false).includes("<b>x"));
  const drawn = over => pullRowHTML(row(5, over), false);
  check("a conflict shows before the review", drawn({ conflict: true }).includes("Merge conflict") && !drawn({ conflict: true }).includes("Approved"));
  check("a merged one shows no review it was waiting for", !drawn({ state: "merged", review: "REVIEW_REQUIRED" }).includes("Review required"));
  check("an open one that needs no review says so, but not when its facts could not be read",
    drawn({ review: "" }).includes("No review required") && !drawn({ review: "", additions: null }).includes("No review required"));
  check("checks still running say how many are done",
    drawn({ checks: "pending", check_counts: { passed: 5, failed: 0, running: 2 } }).includes("5 of 7 checks done"));
  check("a branch off the trunk names where it goes", drawn({ base: "next" }).includes("fix/web → next") && !drawn({}).includes("→"));
  const reviewer = (author, state) => ({ author, state, bot: false });
  const faces = drawn({ reviewers: [reviewer("ana", "APPROVED"), reviewer("ben", "REQUESTED"), reviewer("cy", "CHANGES_REQUESTED"), reviewer("di", "REQUESTED")] });
  check("reviewers show with their verdict, and the ones without room are counted",
    faces.includes('title="ana approved"') && faces.includes('title="cy requested changes"') && faces.includes('title="di">+1<'), faces);

  // The sidebar's counts, read apart from the list.
  counted.length = 0;
  PULL_SIDE = { ...PULL_SIDE, key: null };
  click({ "data-pull-clear": "" }); click({ "data-pull-state": "open" }); await settle();
  const last = () => counted.length - 1;
  check("the counts are asked for with the filters, without the page or the sort", counted[last()].url === "/api/pulls/counts?state=open", counted[last()].url);
  const people = ["ana", "ben", "cy", "di", "ed", "flo", "gus"].map(value => ({ value, bot: false }));
  const told = { ok: true, viewer: "me", people: [...people, { value: "dependabot[bot]", bot: true }], labels: [{ name: "web", color: "ff0000" }],
    avatars: { ana: "https://avatars.githubusercontent.com/u/1" },
    counts: { state: { open: 60, merged: 1234, closed: 0 }, review: { asks_you: 4 }, author: { "@me": 2, ana: 5 }, label: { web: 7 } } };
  answer(last(), told, 200, counted); await settle();
  check("each filter says how many it would show",
    ["*Open 60", "Merged 1,234", "Closed 0", "Asks for your review 4", "me (you) 2", "ana 5", "web 7"].every(p => picks().includes(p)), picks());
  check("a person has their picture", side().includes("https://avatars.githubusercontent.com/u/1"));
  check("a long group folds", !picks().includes("flo") && picks().includes("4 more"), picks());
  const more = { target: { closest: sel => (sel === "[data-filter-all]" ? { dataset: { filterAll: "pull-author" } } : null) } };
  filterClick(more); renderPulls();
  check("and unfolds", picks().includes("flo") && picks().includes("dependabot") && picks().includes("Show fewer"), picks());
  filterClick(more);
  pick("author", "me");
  check("the reader's own login stays in sight while picked", picks().includes("*me"), picks());
  pick("author", "gus");
  check("and goes once another is picked", !picks().includes("me"), picks());
  check("a picked value never folds away", picks().includes("*gus"), picks());
  const before = counted.length;
  click({ "data-pull-page": "2" });
  check("another page asks for no new counts", counted.length === before, counted.length);
  answer(last(), { error: "GitHub did not answer" }, 502, counted); await settle();
  check("counts that failed say so and drop the old ones", side().includes("The counts could not be read") && !side().includes(">1,234<"));
  click({ "data-pull-recount": "" });
  check("and are asked for again", counted.length === before + 1);

  click({ "data-pull-sort": "oldest" });
  check("a sort asks for the first page in that order, and for no counts",
    asked[asked.length - 1].url === "/api/pulls?page=1&state=open&author=gus&sort=oldest" && counted.length === before + 1, asked[asked.length - 1].url);

  check("the pages around the current one, with gaps to the ends",
    pagerHTML(10, 40).replace(/<[^>]+>/g, " ").replace(/\s+/g, " ").trim() === "‹ Previous 1 … 8 9 10 11 12 … 40 Next ›",
    pagerHTML(10, 40).replace(/<[^>]+>/g, " ").replace(/\s+/g, " ").trim());

  process.exit(fails ? 1 : 0);
})();
