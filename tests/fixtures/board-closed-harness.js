// Drives the closed pull requests dialog over stubbed `/api/closed` replies: pages
// append behind Load more, a failure keeps its cursor, and a stale reply is dropped.
let fails = 0;
function check(name, ok, detail) {
  if (ok) { console.log("  ok  " + name); return; }
  fails++;
  console.log("  FAIL " + name + (detail ? " — " + detail : ""));
}

function row(n, state) {
  return { number: n, title: "t" + n, state: state || "merged", pull: true, author: "octocat",
    labels: [], updated: "2026-12-06T10:00:00Z", comments: 0,
    url: "https://github.com/acme/rocket/pull/" + n, body: "", truncated: false,
    closed: "2026-12-05T10:00:00Z" };
}

// Each request is answered by hand, so a test decides the order replies land in.
const asked = [];
fetch = url => new Promise(resolve => asked.push({ url, resolve }));
const answer = (i, body, status) => asked[i].resolve({
  ok: (status || 200) < 400, status: status || 200, json: async () => body });
const settle = () => new Promise(r => setTimeout(r, 0));
const list = () => el("closed-list").innerHTML;

(async () => {
  closedAction("open");
  check("opening shows the dialog and asks for the first page",
    el("closeddim").hidden === false && asked.length === 1
    && asked[0].url === "/api/closed?state=all", asked[0] && asked[0].url);
  check("while asking, it says so", list().includes("asking GitHub"));

  closedAction("more");
  check("a second press while asking sends nothing", asked.length === 1);

  answer(0, { ok: true, results: [row(1), row(2)], next: "CUR1" });
  await settle();
  check("the first page is drawn with a Load more", list().includes("#1") && list().includes("#2")
    && list().includes('data-closed="more"') && list().includes("Load more"));
  check("the count says more are left", el("closed-count").textContent === "2+");
  check("a row is dated by its closing, not its last update",
    list().includes("merged <span") && !list().includes("updated <span"));

  closedAction("more");
  check("Load more passes the cursor", asked[1].url === "/api/closed?state=all&after=CUR1", asked[1].url);
  answer(1, { error: "GitHub did not answer" }, 502);
  await settle();
  check("a failed page keeps what was read and offers to try again",
    list().includes("#1") && list().includes("GitHub did not answer") && list().includes("Try again"));

  closedAction("more");
  check("trying again asks for the same page", asked[2].url === "/api/closed?state=all&after=CUR1", asked[2].url);
  answer(2, { ok: true, results: [row(2), row(3)], next: null });
  await settle();
  const twice = (list().match(/data-gh-open="2"/g) || []).length;
  check("a row that moved between pages is drawn once", twice === 1, "drawn " + twice + " times");
  check("the last page drops Load more and the plus",
    list().includes("#3") && !list().includes("Load more") && el("closed-count").textContent === "3");

  CLOSED.open = null;
  closedAction("open");
  el("closed-state").value = "closed";
  closedAction("filter");
  check("a new filter starts over from its first page",
    asked[4].url === "/api/closed?state=closed" && CLOSED.rows.length === 0, asked[4].url);
  answer(3, { ok: true, results: [row(9)], next: "OLD" });
  await settle();
  check("a reply to a read the filter change replaced is dropped", !list().includes("#9"));
  answer(4, { ok: true, results: [], next: null });
  await settle();
  check("an empty filter says what it found nothing of",
    list().includes("No pull requests closed without merging"));

  closedAction("close");
  check("Close hides the dialog", el("closeddim").hidden === true);

  const hostile = Object.assign(row(5), { title: "<img src=x>" });
  check("a title is drawn as text", !ghRowHTML(hostile, false).includes("<img"));

  process.exit(fails ? 1 : 0);
})();
