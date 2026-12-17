// Drives the Pull requests tab over stubbed `/api/pulls` replies: what each filter and
// page asks for, a failure and its retry, a stale reply dropped, and what a row opens.
let fails = 0;
function check(name, ok, detail) {
  if (ok) { console.log("  ok  " + name); return; }
  fails++;
  console.log("  FAIL " + name + (detail ? " — " + detail : ""));
}

function row(n, over) {
  return Object.assign({ number: n, title: "t" + n, state: "open", draft: false, pull: true, author: "octocat",
    labels: [{ name: "web", color: "ff0000" }], updated: "2026-12-06T10:00:00Z", closed: "", comments: 2,
    review: "APPROVED", checks: "failure", additions: 5, deletions: 1,
    url: "https://github.com/acme/rocket/pull/" + n }, over);
}

// Each request is answered by hand, so a test decides the order replies land in.
const asked = [];
fetch = url => new Promise(resolve => asked.push({ url, resolve }));
const answer = (i, body, status) => asked[i].resolve({
  ok: (status || 200) < 400, status: status || 200, json: async () => body });
const settle = () => new Promise(r => setTimeout(r, 0));
const list = () => el("pull-list").innerHTML;
const click = attrs => pullsClick({ target: { closest: sel => {
  const name = (sel.match(/^\[([\w-]+)\]$/) || [])[1];
  if (!name || !(name in attrs)) return null;
  const key = name.replace(/^data-/, "").replace(/-(\w)/g, (_, c) => c.toUpperCase());
  return { dataset: { [key]: attrs[name] }, disabled: false };
} } });

STATE = { pulls: [{ number: 7, title: "on the board" }], review_pulls: [], features: { github: true } };
const opened = [];
openPRView = n => opened.push(n);

// The page's stand-in finds no element, so the tab's count is handed over here.
const tab = { textContent: "" };
document.querySelectorAll = sel => sel === "[data-pull-count]" ? [tab] : [];

(async () => {
  showDeck("pulls");
  check("opening the tab asks for the first page of the open ones",
    asked.length === 1 && asked[0].url === "/api/pulls?page=1&state=open&sort=updated", asked[0] && asked[0].url);
  check("while asking, it says so", list().includes("Asking GitHub"));

  answer(0, { ok: true, total: 60, page: 1, pages: 3, results: [row(1), row(2, { draft: true, review: "" }), row(7)] });
  await settle();
  check("the rows are drawn", list().includes("#1") && list().includes("#2") && list().includes("#7"));
  check("a row says whose it is, its review and its checks",
    list().includes(">octocat<") && list().includes("approved") && list().includes('title="Checks fail"'));
  check("the page numbers show, the first one current and Previous off",
    /aria-current="page">1</.test(list()) && /data-pull-page="0" disabled/.test(list()) && list().includes('data-pull-page="3"'));
  check("the open state carries the count", el("pull-state").innerHTML.includes('<span class="mono">60</span>'));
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

  PULL_MENU = "author";
  pickPull("-@me");
  check("a menu pick filters, and starts over from the first page",
    asked[4].url === "/api/pulls?page=1&state=merged&author=-%40me&sort=updated", asked[4].url);
  answer(4, { ok: true, total: 0, page: 1, pages: 1, results: [] });
  await settle();
  check("nothing found says so", list().includes("No pull requests match these filters"));
  check("a filter off its default shows its value and a way to clear it",
    el("pull-filters").innerHTML.includes("Author: Everyone but you") && el("pull-filters").innerHTML.includes("Clear filters"));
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

  PULL_MENU = "author";
  pickPull("octocat");
  check("an author picked from the page shows as the filter's value",
    el("pull-filters").innerHTML.includes("Author: octocat"), el("pull-filters").innerHTML);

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
  check("the pages around the current one, with gaps to the ends",
    pagerHTML(10, 40).replace(/<[^>]+>/g, " ").replace(/\s+/g, " ").trim() === "‹ Previous 1 … 8 9 10 11 12 … 40 Next ›",
    pagerHTML(10, 40).replace(/<[^>]+>/g, " ").replace(/\s+/g, " ").trim());

  process.exit(fails ? 1 : 0);
})();
