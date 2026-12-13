// Drives the page's `markRefs()` and `paintRefs()`: which text is a mention, how it is
// labelled, and how its status arrives. Links on screen are stand-ins for drawn ones.
let fails = 0;
function check(name, got, want) {
  const a = JSON.stringify(got), b = JSON.stringify(want);
  if (a === b) { console.log("  ok  " + name); return; }
  fails++;
  console.log("  FAIL " + name + " — got " + a + ", want " + b);
}

// What the reader sees: each mention as `[status|label|reference]`, and other tags as they are.
const seen = html => html.replace(/<a class="ghref[^"]*"([^>]*)>(<svg[\s\S]*?<\/svg>)([\s\S]*?)<\/a>/g,
  (m, attrs, svg, text) => `[${/data-state="([^"]*)"/.exec(svg)[1]}|${text}|${/data-ref="([^"]*)"/.exec(attrs)[1]}${
    attrs.includes("data-mention") ? "|opens here" : ""}]`);

const GH = "https://github" + ".com";
STATE = { project: { repo: "Acme/rocket" }, features: { github: true }, pulls: [
  { number: 7, state: "OPEN", draft: false }, { number: 8, state: "OPEN", draft: true },
  { number: 9, state: "MERGED", draft: true }], review_pulls: [{ number: 10 }] };
const link = (text, url) => `[${text}](${url})`;

for (const [name, body, want] of [
  ["a bare number names the repo", "see #7.", "see [open|rocket#7|acme/rocket#7|opens here]."],
  ["a draft, a merged draft and one to review show the board's own status", "#8 #9 #10",
    "[draft|rocket#8|acme/rocket#8|opens here] [merged|rocket#9|acme/rocket#9|opens here] [open|rocket#10|acme/rocket#10|opens here]"],
  ["another repo of the same owner leaves the owner out", "acme/web#3", "[pending|web#3|acme/web#3]"],
  ["another owner is named", "(Up-Stream/a.b_c#12)", "([pending|Up-Stream/a.b_c#12|up-stream/a.b_c#12])"],
  ["numbers in a list are each a mention", "#1,#2", "[pending|rocket#1|acme/rocket#1|opens here],[pending|rocket#2|acme/rocket#2|opens here]"],
  ["a bare URL is shortened, its full stop left out", `at ${GH}/acme/rocket/pull/7.`, "at [open|rocket#7|acme/rocket#7|opens here]."],
  ["a comment's URL says so, and opens GitHub", `${GH}/acme/rocket/pull/7#issuecomment-12`, "[open|rocket#7 (comment)|acme/rocket#7]"],
  ["so does a review's", `${GH}/acme/rocket/pull/7#pullrequestreview-12`, "[open|rocket#7 (review)|acme/rocket#7]"],
  ["and a page under the pull request", `${GH}/acme/rocket/pull/7/files?w=1`, "[open|rocket#7 (files)|acme/rocket#7]"],
  ["a link whose text is the number is labelled", link("#7", `${GH}/acme/rocket/pull/7`), "[open|rocket#7|acme/rocket#7|opens here]"],
  ["also inside other words", link("PR #7 adds it", `${GH}/acme/rocket/pull/7`), "[open|PR rocket#7 adds it|acme/rocket#7|opens here]"],
  ["and in bold", link("**#7**", `${GH}/acme/rocket/pull/7`), "[open|<strong>rocket#7</strong>|acme/rocket#7|opens here]"],
  ["a link whose text is its URL is labelled", link(`${GH}/up/x/issues/3`, `${GH}/up/x/issues/3`), "[pending|up/x#3|up/x#3]"],
  ["a link with its own words keeps them", link("the fix", `${GH}/acme/rocket/issues/7`), "[open|the fix|acme/rocket#7|opens here]"],
  ["a link naming another number keeps it", link("#70", `${GH}/acme/rocket/pull/7`), "[open|#70|acme/rocket#7|opens here]"],
  ["an apostrophe's entity is not a mention", link("it's", `${GH}/acme/rocket/pull/39`), "[pending|it&#39;s|acme/rocket#39|opens here]"],
]) check(name, seen(mdInline(body)), want);

for (const [name, body] of [
  ["code", "`#7 acme/web#3`"], ["a word", "x#7 a/b/c#3"], ["a scoped package", "@acme/rocket#7"],
  ["zero, a word after the number, or a huge number", "#0 #7a #12345678901"],
  ["a commit, a repo or another host",
    `${GH}/acme/rocket/commit/7 ${GH}/acme/rocket ${GH}.evil.test/a/b/pull/7 https://evil.test/github.com/a/b/pull/7`],
]) check(`${name} is no mention`, mdInline(body).includes("ghref"), false);
const numbers = html => Array.from(html.matchAll(/data-ref="[^"#]*#(\d+)"/g), m => Number(m[1]));
const table = "| # | Headline |\n|---|---|\n" + Array.from({ length: 10 }, (_, i) => `| ${i + 1} | Nugget |\n`).join("") + "\n";
for (const [name, body, want] of [
  ["a row of the message's own table", `${table}My favourite is **#3**, possibly with #5 or #10.`, []],
  ["one named before the table", `#3 wins.\n\n${table}`, []],
  ["a row of a numbered list, but not one past its end", "1. a\n2) b\n\n#1 #2 #3", [3]],
  ["a numbered heading or bold number", "### 1. a\n**2. b**\n**3.** c\n- 4. d\n| **5** | e |\n#1 #2 #3 #4 #5", []],
  ...["PR #3", "pull request #3", "Issue #3", "Part of #3", "Closes: #3", "fixes #3", "PR **#3**"]
    .map(words => [`but "${words}"`, table + words, [3]]),
  ["but each of several issues", `${table}issues #1, #2 and #3. Then #4`, [1, 2, 3]],
  ["but a fixed finding", `${table}I fixed #1 and #3`, []],
  ["a row after code", `${table}This fixes \`parse\` (#3)`, []],
  ["a row after a link", `${table}This fixes ${link("the parser", "https://example.test/parser")} (#3)`, []],
  ["but another repo's number or a URL", `${table}up/x#3 ${GH}/acme/rocket/pull/4`, [3, 4]],
  ["a decimal is no row", "1.5 ms\n#1", [1]],
  ["nor is a pull request's own number", "| #1 | a |\n- #2: b\n| 7 | c |\n#1 #2 #7", [1, 2, 1, 2, 7]],
  ["a pasted picture", "[Image #1] like #7", [7]],
]) {
  check(`${name}, in a message`, numbers(prMarkdown(body)), want);
  check(`${name}, in a prompt`, numbers(mdInline(body)), want);
}
check("the numbering ends with its message", [prMarkdown(table), prMarkdown("#3")].map(numbers), [[], [3]]);
for (const [name, body] of [["newlines", "\n".repeat(1e5) + "#1"], ["spaces", " ".repeat(1e5) + "#1"],
  ["mentions", "1. a\n" + "#1 ".repeat(2e4)]]) {
  const from = process.hrtime.bigint();
  mdInline(body);
  check(`many ${name} are read quickly`, Number(process.hrtime.bigint() - from) / 1e6 < 1000, true);
}
check("a fenced block is left alone", prMarkdown("```\n#7\n```"), "<pre>#7</pre>");
check("a link to anything else is left alone", mdInline(link("#7", "https://example.test/7")).includes("ghref"), false);
check("text for a button holds no mention", mdInline("#7", false), "#7");

const hostile = mdInline(`${GH}/a/b/pull/7?x="onmouseover=alert(1) <img src=x> #7`);
check("a quote in a URL ends it, and markup stays text", /"onmouseover|<img/.test(hostile), false);
check("a link's own class is kept",
  markRefs(extLink(`${GH}/a/b/issues/2`, `class="pvlink"`, "#2")).startsWith(`<a class="ghref short pvlink" href=`), true);
const github = pvBody({ html: `<p>Don&#x27;t merge <a href="${GH}/acme/rocket/pull/7" target="_blank" rel="noopener noreferrer" data-mention="7">#7</a> `
  + `before #70</p><pre><code>#7</code></pre>` });
check("text GitHub rendered gets the icon on its links, once, and nothing else in it changes",
  [seen(github), github.match(/data-mention/g).length],
  [`<div class="md gh"><p>Don&#x27;t merge [open|rocket#7|acme/rocket#7|opens here] before #70</p><pre><code>#7</code></pre></div>`, 1]);

STATE.project.repo = null;
check("with no repo, a bare number is text and a full one still links",
  seen(mdInline("#7 and acme/rocket#7")), "#7 and [pending|acme/rocket#7|acme/rocket#7]");
STATE.project.repo = "Acme/rocket";
STATE.features.github = false;
check("a board that does not read GitHub draws the link without a status", seen(mdInline("a/b#1")), "[none|a/b#1|a/b#1]");
STATE.features.github = true;

const icons = Object.keys(REF_STATES).map(refIcon);
check("each status has its own words", new Set(icons.map(i => /aria-label="([^"]+)"/.exec(i)[1])).size, icons.length);
check("and its own icon", new Set(icons.map(i => /<path d="([^"]+)"/.exec(i)[1])).size, icons.length);
check("a status the page does not know draws no icon", /data-state="none"/.test(refIcon("constructor_")), true);

// -- statuses arriving --------------------------------------------------------------------

let onScreen = [];
function draw(...keys) {
  onScreen = keys.map(key => {
    const icon = { dataset: { state: /data-state="([^"]*)"/.exec(refIcon(refState(key)))[1] },
      set outerHTML(html) { this.dataset.state = /data-state="([^"]*)"/.exec(html)[1]; } };
    return { dataset: { ref: key }, icon, querySelector: () => icon };
  });
}
const shown = () => onScreen.map(a => a.icon.dataset.state);
document.querySelectorAll = sel => (sel === "a[data-ref]" ? onScreen : []);
let asked = [], answer = {}, ok = true, clock = 1e6;
Date.now = () => clock;
fetchWithin = async url => {
  asked.push(new URL(url, "http://x").searchParams.getAll("ref"));
  if (answer === null) throw new Error("offline");
  return { ok, json: async () => ({ ok: true, states: answer }) };
};

(async () => {
  draw("acme/rocket#7", "acme/web#3", "acme/web#3", "up/x#1", "up/x#2");
  answer = { "acme/web#3": "merged", "up/x#1": "open", "up/x#2": null };
  const first = paintRefs();
  await paintRefs();
  await first;
  check("one request names each unknown reference once, and none the board holds", asked, [["acme/web#3", "up/x#1", "up/x#2"]]);
  await paintRefs();
  check("the icons follow, and a hidden one shows none", shown(), ["open", "merged", "merged", "open", "none"]);
  check("an answer stands for a while", asked.length, 1);

  clock += REF_EVERY_MS;
  answer = { "up/x#1": "closed", "up/x#2": null };
  await paintRefs();
  await paintRefs();
  check("then all but a merged one are asked for again", asked[1], ["up/x#1", "up/x#2"]);
  check("and a change is drawn", shown(), ["open", "merged", "merged", "closed", "none"]);

  for (const [name, fail] of [["an error", () => { ok = false; }], ["no answer", () => { answer = null; }]]) {
    clock += REF_EVERY_MS;
    fail();
    draw("up/x#1", `up/new${asked.length}#5`);
    const before = asked.length;
    await paintRefs();
    await paintRefs();
    check(`${name} keeps the last status, gives up the empty place and waits`, [shown(), asked.length - before], [["closed", "none"], 1]);
  }
  ok = true;
  answer = {};

  STATE.pulls.push({ number: 99, state: "MERGED" });
  draw("acme/rocket#99");
  await paintRefs();
  check("a merge the board has read needs no request", shown(), ["merged"]);

  asked = [];
  draw(...Array.from({ length: REF_BATCH + 5 }, (_, i) => `many/x#${i + 1}`));
  await paintRefs();
  await paintRefs();
  check("more than one batch is asked for in turn", asked.map(a => a.length), [REF_BATCH, 5]);

  asked = [];
  draw("later/x#1");
  document.hidden = true;
  await paintRefs();
  document.hidden = false;
  STATE.features.github = false;
  await paintRefs();
  check("a hidden page or a board without GitHub asks nothing", asked, []);

  console.log(fails ? "\n" + fails + " failed" : "\nall mention checks passed");
  process.exit(fails ? 1 : 0);
})();
