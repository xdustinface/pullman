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

// The board has its own #7, even though the agent is discussing another repo.
const ambiguous = "Web #7 failed. Merge only #7? PR **#7** and issue #7.";
const chatRow = agentAnswerRow({ text: ambiguous }, { name: "Agent" }, true);
check("a reply keeps both mentions as written, without a local status or link",
  [chatRow.includes("Web #7 failed. Merge only #7? PR <strong>#7</strong> and issue #7."), chatRow.includes("data-ref")], [true, false]);
check("a web address in a reply is a link",
  agentAnswerRow({ text: "Open https://play.example.test/console and choose it." }, { name: "Agent" }, true)
    .includes('Open <a href="https://play.example.test/console" target="_blank" rel="noopener">https://play.example.test/console</a> and'), true);
check("the same number can name two repos and still be ambiguous on its own",
  seen(agentInline(`acme/web#7, #7, ${link("#7", GH + "/acme/rocket/pull/7")} and #7`)),
  "[pending|web#7|acme/web#7], #7, [open|rocket#7|acme/rocket#7|opens here] and #7");
check("Chat leaves a bare number alone even beside an explicit GitHub link",
  seen(askRow({ question: "Why?", answer: `#7 and ${GH}/acme/web/pull/7` })).includes("#7 and [pending|web#7|acme/web#7]"), true);
check("a board-owned PR row still opens locally", coordRef(7).includes('data-mention="7"'), true);
check("a GitHub comment without rendered HTML still has a repo",
  seen(pvBody({ body: "See #7" })), '<div class="md gh"><p>See [open|rocket#7|acme/rocket#7|opens here]</p></div>');

for (const [name, body, want] of [
  ["a bare number has no repo in chat", "see #7.", "see #7."],
  ["a draft, a merged draft and one to review show the board's own status", "acme/rocket#8 acme/rocket#9 acme/rocket#10",
    "[draft|rocket#8|acme/rocket#8|opens here] [merged|rocket#9|acme/rocket#9|opens here] [open|rocket#10|acme/rocket#10|opens here]"],
  ["another repo of the same owner leaves the owner out", "acme/web#3", "[pending|web#3|acme/web#3]"],
  ["another owner is named", "(Up-Stream/a.b_c#12)", "([pending|Up-Stream/a.b_c#12|up-stream/a.b_c#12])"],
  ["a list of bare numbers is plain text", "#1,#2", "#1,#2"],
  ["a bare URL is shortened, its full stop left out", `at ${GH}/acme/rocket/pull/7.`, "at [open|rocket#7|acme/rocket#7|opens here]."],
  ["a full stop or comma after a URL is no part of it", `${GH}/acme/rocket/pull/7, ${GH}/acme/rocket/pull/7/files.`,
    "[open|rocket#7|acme/rocket#7|opens here], [open|rocket#7 (files)|acme/rocket#7]."],
  ["a second URL joined by a comma is its own mention", `${GH}/acme/rocket/pull/7/files,${GH}/acme/rocket/pull/8`,
    "[open|rocket#7 (files)|acme/rocket#7],[draft|rocket#8|acme/rocket#8|opens here]"],
  ["words right after a dash or a full stop of another script stay visible",
    `${GH}/acme/rocket/pull/7/files—then merge ${GH}/acme/rocket/pull/7/files。请运行test ${GH}/acme/rocket/pull/7#issuecomment-12—then`,
    "[open|rocket#7 (files)|acme/rocket#7]—then merge [open|rocket#7 (files)|acme/rocket#7]。请运行test "
    + "[open|rocket#7 (comment)|acme/rocket#7]—then"],
  ["a URL between Chinese or Japanese words is a mention, and the words stay visible",
    `请合并${GH}/acme/rocket/pull/7然后 サーバー${GH}/acme/rocket/pull/8を ${GH}/acme/rocket/pull/7/files然后merge`,
    "请合并[open|rocket#7|acme/rocket#7|opens here]然后 サーバー[draft|rocket#8|acme/rocket#8|opens here]を "
    + "[open|rocket#7 (files)|acme/rocket#7]然后merge"],
  ["one inside another address is not", `https://x.test/?u=${GH}/acme/rocket/pull/7`,
    `<a href="https://x.test/?u=${GH}/acme/rocket/pull/7" target="_blank" rel="noopener">https://x.test/?u=${GH}/acme/rocket/pull/7</a>`],
  ...[`${GH}/acme/rocket/pull/1…`, `${GH}/acme/rocket/pull/12/fil…`, `${GH}/acme/rocket/pull/12#discussion_r3…`, "acme/rocket#12…"]
    .map(cut => [`${cut} is cut short, so it stays text`, cut, cut]),
  ["but not when Chinese words before the `…` show that the number is complete", `${GH}/acme/rocket/pull/7然后…`,
    "[open|rocket#7|acme/rocket#7|opens here]然后…"],
  ["a comment's URL says so, and opens GitHub", `${GH}/acme/rocket/pull/7#issuecomment-12`, "[open|rocket#7 (comment)|acme/rocket#7]"],
  ["a review thread's opens here", `${GH}/acme/rocket/pull/7#discussion_r12`, "[open|rocket#7 (comment)|acme/rocket#7|opens here]"],
  ["with its own words too", link("view thread", `${GH}/acme/rocket/pull/7#discussion_r12`), "[open|view thread|acme/rocket#7|opens here]"],
  ["but not one of another repo", `${GH}/acme/web/pull/7#discussion_r12`, "[pending|web#7 (comment)|acme/web#7]"],
  ["a review's opens GitHub", `${GH}/acme/rocket/pull/7#pullrequestreview-12`, "[open|rocket#7 (review)|acme/rocket#7]"],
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
for (const [name, body, want, chat = []] of [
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
  ["but another repo's number or a URL", `${table}up/x#3 ${GH}/acme/rocket/pull/4`, [3, 4], [3, 4]],
  ["a decimal is no row", "1.5 ms\n#1", [1]],
  ["nor is a pull request's own number", "| #1 | a |\n- #2: b\n| 7 | c |\n#1 #2 #7", [1, 2, 1, 2, 7]],
  ["a pasted picture", "[Image #1] like #7", [7]],
]) {
  check(`${name}, in a GitHub body`, numbers(prMarkdown(body)), want);
  check(`${name}, in a prompt`, numbers(mdInline(body)), chat);
}
check("the numbering ends with its message", [prMarkdown(table), prMarkdown("#3")].map(numbers), [[], [3]]);
for (const [name, body] of [["newlines", "\n".repeat(1e5) + "#1"], ["spaces", " ".repeat(1e5) + "#1"],
  ["mentions", "1. a\n" + "#1 ".repeat(2e4)],
  ["dots after an address", "https://x" + ".".repeat(1e5)], ["open brackets after one", "https://x/a" + "(".repeat(1e5)],
  ["asterisks after one", "https://x" + "*".repeat(1e5)], ["angle brackets after one", "https://x/a" + "<".repeat(1e5)],
  ["URLs joined by commas", `${GH}/acme/rocket/pull/7,`.repeat(4000) + "…"]]) {
  const from = process.hrtime.bigint();
  mdInline(body);
  check(`many ${name} are read quickly`, Number(process.hrtime.bigint() - from) / 1e6 < 1000, true);
}
check("a fenced block is left alone", prMarkdown("```\n#7\n```"), "<pre>#7</pre>");
check("a link to anything else is left alone", mdInline(link("#7", "https://example.test/7")).includes("ghref"), false);
check("text for a button holds no link", mdInline("#7 https://example.test", false), "#7 https://example.test");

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
  const rowHover = pr => workPRRow(pr).match(/ (?:data-ref|title)="[^"]*"/g);
  check("a task card's pull request line opens the popup, so it holds no tooltip",
    rowHover({ number: 96, title: "t", state: "merged" }), [' data-ref="acme/rocket#96"']);
  workPRRow({ number: 95, title: "t", state: "closed" });
  draw("acme/rocket#96", "acme/rocket#95");
  await paintRefs();
  check("its icon keeps the status the card knows, and only an unfinished one is asked for",
    [shown(), asked], [["merged", "closed"], [["acme/rocket#95"]]]);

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
  check("and a task card's line keeps its plain tooltip there",
    rowHover({ number: 94, title: "fix: <b>", state: "open" }), [' title="#94 fix: &lt;b&gt;"']);

  // -- the popup --------------------------------------------------------------------------

  STATE.features.github = true;
  Object.assign(STATE, { now: 1e6 });
  FETCHED_AT = Date.now() / 1000;
  const pop = el("refcard");
  let moved = 0, timers = [], under = null;
  const later = setTimeout;
  setTimeout = fn => timers.push(fn);
  clearTimeout = id => { if (id) timers[id - 1] = null; };
  const tick = () => { const due = timers; timers = []; due.forEach(fn => fn && fn()); };
  const settled = () => new Promise(done => later(done, 0));
  document.elementFromPoint = () => under;
  const mention = key => {
    const a = { dataset: { ref: key }, isConnected: true, setAttribute() {}, removeAttribute() {}, matches: () => true,
      getClientRects: () => [{ top: 400 + moved, bottom: 418 + moved, left: 50, width: 60, height: 18 }] };
    a.closest = () => a;
    return a;
  };
  const fire = (type, target) => document.listeners[type].forEach(fn => fn({ type, target, clientX: 60, clientY: 405 }));
  const away = { closest: () => null };
  const open = () => !pop.hidden;
  const text = () => pop.innerHTML.replace(/<svg[\s\S]*?<\/svg>/g, "").replace(/<[^>]*>/g, " ").replace(/\s+/g, " ").trim();
  let cards = { "up/x#1": { state: "open", repo: "Up/X", title: "fix: `a` <img src=x> [l](https://e.test)", opening: "Says <code>b</code>.",
    event: "opened", at: now() - 7200, labels: ["<i>"], head: "ann:fix/`a`<b>", base: "main", additions: 1200, deletions: 3, check_list: [{ state: "passed" }, { state: "running" }],
    author: "ann", bot: false, avatars: { ann: "https://avatars.githubusercontent.com/u/1" } } };
  let waiting = [], hold = false;
  fetchWithin = async url => {
    asked.push(new URL(url, "http://x").searchParams.get("ref"));
    if (hold) await new Promise(done => waiting.push(done));
    const key = asked[asked.length - 1];
    if (cards === null) return { ok: false };
    return { ok: true, json: async () => ({ card: cards[key] === undefined ? null : cards[key] }) };
  };
  const hover = async a => { fire("mouseover", a); tick(); await settled(); };
  REFS.clear();
  pop.hidden = true;
  el("update-panel").hidden = el("repo-menu").hidden = true;

  const one = mention("up/x#1");
  fire("mouseover", one);
  fire("mouseover", away);
  tick();
  check("a pointer passing over opens nothing and asks nothing", [open(), asked], [false, []]);
  await hover(one);
  check("resting on a mention opens the popup", [open(), asked], [true, ["up/x#1"]]);
  check("it says what the mention is about", text(),
    "Open pull request Up/X#1 fix: a &lt;img src=x&gt; [l](https://e.test) ann:fix/`a`&lt;b&gt; → main Says b . A ann opened 2h ago +1,200 −3 1/2 checks &lt;i&gt;");
  check("and holds no link, and no picture but the author's", [/<a\b/.test(pop.innerHTML), pop.innerHTML.match(/<img[^>]*>/g)],
    [false, ['<img src="https://avatars.githubusercontent.com/u/1" alt="">']]);
  check("the icon learns the status too", refState("up/x#1"), "open");

  fire("mouseover", pop);
  tick();
  check("it stays while the pointer is in it", open(), true);
  fire("mouseover", away);
  tick();
  check("and closes once the pointer leaves", open(), false);
  await hover(one);
  check("a second look asks nothing new", [open(), asked.length], [true, 1]);

  one.isConnected = false;
  under = mention("up/x#1");
  settleRefCard();
  check("a redraw that keeps the mention in place keeps it", [open(), REF_POP.link === under], [true, true]);
  moved = 40;
  fire("scroll", document);
  check("a mention that moved away closes it", open(), false);
  moved = 0;

  closeInnermostView = () => { asked.push("closed a view"); };
  await hover(under);
  const keydown = { key: "Escape", target: null, preventDefault() {} };
  const escape = extra => document.listeners.keydown.forEach(fn => fn({ ...keydown, ...extra }));
  const redraw = () => { under.isConnected = false; under = mention(under.dataset.ref); };
  escape();
  check("Escape closes only the popup", [open(), asked.includes("closed a view")], [false, false]);
  redraw();
  await hover(under);
  check("a redraw under the resting pointer does not bring it back", open(), false);
  escape({ isComposing: true });
  escape({ keyCode: 229 });
  check("an Escape that cancels an IME composition closes no view", asked.includes("closed a view"), false);
  escape();
  check("so the next Escape reaches the view", asked.includes("closed a view"), true);
  fire("mouseover", away);
  await hover(under);
  check("leaving the mention and coming back does", open(), true);
  fire("mousedown", away);
  check("a click closes it", open(), false);
  await hover(under);
  fire("mousedown", under);
  redraw();
  await hover(under);
  check("one on the mention keeps it closed through a redraw", open(), false);
  fire("mouseover", away);
  fire("mouseover", under);
  const started = timers.length;
  redraw();
  fire("mouseover", under);
  check("a redraw during the wait does not start it again", timers.length, started);
  tick();
  check("and the popup opens on the new link", [open(), REF_POP.link === under], [true, true]);
  fire("mouseover", away);
  const leaving = timers.length;
  redraw();
  fire("mouseover", away);
  check("nor does one after the pointer left put the close off", [open(), timers.length], [true, leaving]);
  tick();
  check("so the popup closes", open(), false);
  const exit = () => document.documentElement.dispatchEvent({ type: "mouseleave" });
  fire("mouseover", under);
  exit();
  tick();
  check("a pointer leaving the window during the wait opens nothing", open(), false);
  await hover(under);
  exit();
  tick();
  check("and closes an open popup", open(), false);
  document.activeElement = under;
  fire("focusin", under);
  fire("mouseover", away);
  tick();
  check("the keyboard's focus opens it, whatever is under the pointer", open(), true);
  fire("mouseover", away);
  tick();
  check("and keeps it open", open(), true);
  document.activeElement = null;
  fire("focusout", under);
  check("and takes it away", open(), false);

  asked = [];
  hold = true;
  cards["up/x#2"] = { ...cards["up/x#1"], title: "second" };
  cards["up/x#3"] = { ...cards["up/x#1"], title: "third", author: "renovate", bot: true, avatars: {}, head: undefined, base: undefined };
  await hover(mention("up/x#2"));
  check("until the answer it says GitHub is asked", /Asking GitHub/.test(pop.innerHTML), true);
  await hover(mention("up/x#3"));
  waiting.shift()();
  await settled();
  check("a late answer does not land in another mention's popup", /Asking GitHub/.test(pop.innerHTML), true);
  waiting.shift()();
  await settled();
  check("whose own answer does", text().includes("third"), true);
  check("a card without branches draws no line for them", /→|undefined/.test(text()), false);
  check("a bot author is marked as one", /R renovate bot opened/.test(text()), true);
  hold = false;

  await hover(mention("up/x#4"));
  check("a reference GitHub hides closes it", [open(), refState("up/x#4")], [false, null]);
  asked = [];
  await hover(mention("up/x#4"));
  check("and is not asked for again", [open(), asked], [false, []]);

  const good = cards;
  cards = null;
  await hover(mention("up/x#5"));
  check("no answer is said", [open(), text()], [true, "GitHub did not answer."]);
  hideRefCard();
  cards = { ...good, "up/x#5": good["up/x#1"] };
  await hover(mention("up/x#5"));
  check("and the next look asks again", [text().startsWith("Open pull request"), asked.length], [true, 2]);
  hideRefCard();

  STATE.pulls.push({ number: 98, state: "MERGED" });
  cards["acme/rocket#98"] = { ...good["up/x#1"], repo: "Acme/rocket" };
  await hover(mention("acme/rocket#98"));
  check("the board's own status wins, and a merged one lists no checks", /^Merged pull request rocket#98 .* → main .*−3 &lt;i&gt;$/.test(text()), true);
  hideRefCard();

  // -- where a pull request stands, across the popup's top ----------------------------------

  Object.assign(STATE.features, { gate: true, gate_verdicts: true });
  STATE.project.trunk = "main";
  const base = { number: 97, state: "OPEN", draft: false, base: "main", mergeable: "MERGEABLE", behind_trunk: 0,
    verdict: "verified", verdict_detail: "the gate passed on this tree", check_list: [{ name: "unit", state: "passed" }] };
  const ungated = { verdict: "unverified", verdict_detail: "no gate has run" };
  const passed = { review: "ready", gate: "passed" };
  const run = more => ({ converge: { stage: "converge", running: false, stale: false, moved: false, budget: 5, ...more } });
  const stands = (pr, wf) => {
    WFLOW = wf ? { 97: wf } : {};
    const pull = { ...base, ...pr };
    STATE.pulls.push(pull);
    const { tone, word, detail } = prStanding(pull);
    STATE.pulls.pop();
    return [tone, word, detail];
  };
  for (const [name, pr, wf, want] of [
    ["reviewed and gated", {}, passed, ["ok", "Ready to merge", "Reviewed, and the gate passed"]],
    ["a converge's question", ungated, run({ stop: "needs-input", questions: ["Keep `/old`? <b>", "And the other?"] }),
      ["warn", "Waits for your answer", "Keep <code>/old</code>? &lt;b&gt; +1 more"]],
    ["a converge acting on its answer", ungated, { converge_session: "running", ...run({ stop: "needs-input", questions: ["q"] }) },
      ["run", "Converge is working", ""]],
    ["a spent cycle budget", ungated, run({ stop: "needs-approval" }),
      ["warn", "Cycle budget spent", "Approve more cycles, or take the branch over."]],
    ["a command to approve", ungated, { choosing: { session: "pr", kind: "command", text: "rm x", titled: false, reason: "Outside <repo>" } },
      ["warn", "Approve a command", "rm x · Outside &lt;repo&gt;"]],
    ["a converge at work, over a conflict it may be clearing", { ...ungated, mergeable: "CONFLICTING" },
      { converge_session: "running", ...run({ running: true, phase: "fix", cycle: 2 }) },
      ["run", "Converge is working", "Cycle 2 of 5, fixing findings"]],
    ["a run with no session the board knows", ungated, run({ stage: "implement", running: true, phase: "implementing" }),
      ["run", "A session is working on it", "Implementing"]],
    ["a gate at work", ungated, { review: "ready", gate: "running" }, ["run", "The gate is running", ""]],
    ["a converge that waits for the trunk", ungated, run({ stop: "base-broken", trunk_red_claims: ["unit"] }),
      ["idle", "Waits for main", "Waiting on main (unit), restarts once it is fixed"]],
    ["a trunk claim with markup in its name", ungated, run({ stop: "base-broken", trunk_red_claims: ["<b>unit</b>"] }),
      ["idle", "Waits for main", "Waiting on main (&lt;b&gt;unit&lt;/b&gt;), restarts once it is fixed"]],
    ["a conflict", { mergeable: "CONFLICTING" }, passed, ["bad", "Conflicts with main", "It needs a rebase first."]],
    ["a conflict that stopped converge", { ...ungated, mergeable: "CONFLICTING" }, run({ stop: "base-conflict" }),
      ["bad", "Conflicts with main", "Converge stopped. It needs a rebase first."]],
    ["a failing check", { check_list: [{ name: "unit", state: "failed" }] }, passed,
      ["bad", "1 check failing", "unit"]],
    ["a converge that died", ungated, run({ stop: "fix-failed" }), ["bad", "Converge stopped", "Fixer died, check the worktree"]],
    ["open findings", ungated, { review: "address" }, ["bad", "Findings to address", ""]],
    ["a failed gate", { verdict: "failed", verdict_detail: "the `lint` gate exited 1" }, { review: "ready", gate: "failed" },
      ["bad", "Gate failed", "the `lint` gate exited 1"]],
    ["changes a reviewer asked for", { review: "CHANGES_REQUESTED" }, null, ["warn", "Changes requested", ""]],
    ["checks at work", { check_list: [{ name: "unit", state: "running" }] }, passed, ["run", "Checks are running", "1 in progress"]],
    ["commits after a converge's verdict", {}, run({ stop: "ready", verdict: "READY", stale: true, moved: true }),
      ["warn", "Changed since its review", "Converge has to run again."]],
    ["uncommitted edits after a converge's verdict", {}, run({ stop: "ready", verdict: "READY", stale: true,
      stale_reason: "the tree has moved since this run finished" }),
      ["warn", "Review may be out of date", "The tree has moved since this run finished"]],
    ["a converge's verdict on a tree nothing has read", {}, run({ stop: "ready", verdict: "READY", stale: true,
      stale_reason: "the worktree's tree has not been read, so it cannot be compared" }),
      ["warn", "Review may be out of date", "The worktree&#39;s tree has not been read, so it cannot be compared"]],
    ["an approval still missing", { missing_approvers: ["reviewer[bot]"] }, null,
      ["warn", "Review: waiting", "Waiting for approval on this commit from reviewer[bot]"]],
    ["an approval still missing after a passing review", { missing_approvers: ["reviewer[bot]"] }, passed,
      ["warn", "Review: waiting", "Waiting for approval on this commit from reviewer[bot]"]],
    ["commits after the review, with an approval missing too", { missing_approvers: ["reviewer[bot]"] },
      run({ stop: "ready", verdict: "READY", stale: true, moved: true }), ["warn", "Changed since its review", "Converge has to run again."]],
    ["approvals GitHub did not answer for", { approvals_error: "Could not read <approvals>" }, null,
      ["warn", "Review: unknown", "Could not read &lt;approvals&gt;"]],
    ["nothing has reviewed it", ungated, null, ["idle", "Not reviewed yet", "No converge has run on it."]],
    ["a blocked gate with markup in its reason", { verdict: "blocked", gates: [{ verdict: "blocked", detail: "the gate could not run: no <b>lane</b> came free" }] },
      { gate: "blocked" }, ["idle", "Not reviewed yet", "The gate could not run: no &lt;b&gt;lane&lt;/b&gt; came free"]],
    ["a draft nothing has reviewed", { ...ungated, draft: true }, null, ["idle", "Still a draft", "No converge has run on it."]],
    ["reviewed with no gate yet", ungated, { review: "ready" }, ["idle", "Reviewed, gate not run", "no gate has run"]],
    ["a reviewed draft", { draft: true }, passed, ["idle", "Reviewed, still a draft", ""]],
    ["a stacked one is not ready", { base: "feat/below" }, passed,
      ["warn", "Reviewed, stacked", "Targets feat/below, so merging it does not land on the trunk"]],
  ]) check(`it stands as: ${name}`, stands(pr, wf), want);
  STATE.panels = { trunk_red: { present: true, ok: true, data: { trunk: "main", claims: [],
    supervisor: { cards: { refused: { 97: "stacked on feat/<b>x</b>" } } } } } };
  check("a restart the board refused is told with its reason escaped",
    stands(ungated, run({ stop: "base-broken", trunk_red_claims: ["unit"] })),
    ["idle", "Converge restart pending", "Main is fixed, but converge could not restart yet: stacked on feat/&lt;b&gt;x&lt;/b&gt;. The board tries again shortly"]);
  delete STATE.panels;
  STATE.features.gate_verdicts = false;
  check("a board without a gate is ready on its review and checks", stands({ review: "APPROVED" }, null),
    ["ok", "Ready to merge", "Reviewed, and the checks passed"]);
  STATE.project.steps = [{ name: "Self-review", check: "PR Hygiene" }];
  check("but not before the repo's own steps are done", stands({ review: "APPROVED" }, null).slice(0, 2),
    ["idle", "Reviewed, self-review not yet"]);
  STATE.project.steps = [{ name: "Self-review", check: "PR Hygiene", waiting_label: "waits", in_verdict: false }];
  const heldOut = verdict => stands({ review: "APPROVED", verdict, step_checks: { "PR Hygiene": "pending" } }, null).slice(0, 2);
  check("a held-out step is not waited on once the checks passed", heldOut("checks_passed"), ["ok", "Ready to merge"]);
  check("but is under any other verdict", heldOut("checks_running"), ["idle", "Reviewed, self-review pending"]);
  STATE.project.steps = [];
  STATE.features.gate_verdicts = true;

  STATE.pulls.push(base);
  WFLOW = { 97: passed };
  cards["acme/rocket#97"] = { ...good["up/x#1"], repo: "Acme/rocket" };
  hold = true;
  await hover(mention("acme/rocket#97"));
  check("the popup says where it stands before GitHub answers", text(), "Ready to merge Reviewed, and the gate passed Asking GitHub");
  waiting.shift()();
  hold = false;
  await settled();
  check("and above the rest once it has", text().startsWith("Ready to merge Reviewed, and the gate passed Open pull request rocket#97"), true);
  hideRefCard();
  await hover(mention("up/x#1"));
  check("a pull request of another repo says nothing of it", text().startsWith("Open pull request"), true);
  hideRefCard();
  STATE.features.github = false;
  await hover(mention("up/x#1"));
  check("a board without GitHub opens none", open(), false);

  console.log(fails ? "\n" + fails + " failed" : "\nall mention checks passed");
  process.exit(fails ? 1 : 0);
})();
