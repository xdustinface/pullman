// Drives the page's `prMarkdown()`, `esc` and `safeHref()`, loaded by
// load-page.js.
//
// A pull-request body is written with `innerHTML`, so every construct must be
// built from escaped text.
let fails = 0;
function run(name, src, check) {
  const got = prMarkdown(src);
  const why = check(got);
  if (!why) { console.log("  ok  " + name); return; }
  fails++;
  console.log("  FAIL " + name + " — " + why);
  console.log("      got: " + JSON.stringify(got.slice(0, 160)));
}
const has = (n) => (g) => g.includes(n) ? "" : "expected to contain " + JSON.stringify(n);
const lacks = (n) => (g) => g.includes(n) ? "must not contain " + JSON.stringify(n) : "";

run("a script tag in the body is text, never markup",
  "<script>alert(1)</script>", lacks("<script>"));
run("and an event handler on an img is not an element either",
  '<img src=x onerror="alert(1)">', lacks("<img"));
run("a heading becomes a heading", "## Section one", has("<h2>Section one</h2>"));
run("a third-level heading is distinct", "### Deeper", has("<h3>Deeper</h3>"));
run("bullets become one list", "- one\n- two", (g) =>
  (g.match(/<ul>/g) || []).length === 1 && (g.match(/<li>/g) || []).length === 2
    ? "" : "expected one <ul> with two <li>");
run("inline code is code", "call `render()` now", has("<code>render()</code>"));
run("bold is bold", "this is **important**", has("<strong>important</strong>"));
run("a link carries noopener", "see [the issue](https://example.test/1)",
  (g) => g.includes('rel="noopener"') && g.includes('href="https://example.test/1"')
    ? "" : "expected an escaped href with rel=noopener");
run("a link's text is still escaped", "[<b>x</b>](https://example.test)", lacks("<b>"));
run("a fenced block is preformatted, and its contents are not markup",
  "```\n<script>x</script>\n```", (g) =>
  g.includes("<pre>") && !g.includes("<script>") ? "" : "expected an escaped <pre>");
run("an unterminated fence still renders its tail",
  "text\n```\nstranded", has("stranded"));
run("an HTML comment an agent wrote is shown, since only GitHub hides its own",
  "a <!-- note --> b", has("&lt;!-- note --&gt;"));
run("an empty body renders nothing rather than throwing", "", (g) =>
  g.trim() === "" ? "" : "expected empty output");

const noLink = (g) => g.includes("<a") ? "must not become a link" : "";
for (const [name, body] of [
  ["a javascript: link is text, never a link", "[go](javascript:alert(1))"],
  ["in any letter case", "[go](JaVaScRiPt:alert(1))"],
  ["or spelled with a decimal entity", "[go](&#106;avascript:alert(1))"],
  ["or a hex entity without its semicolon", "[go](&#x6A;avascript:alert(1))"],
  ["or an entity colon", "[go](javascript&colon;alert(1))"],
  ["or with a tab the browser would skip", "[go](java&#9;script:alert(1))"],
  ["or a double-escaped entity", "[go](&amp;#106;avascript:alert(1))"],
  ["a data: link is refused", "[go](data:text/html,<script>alert(1)</script>)"],
  ["a vbscript: link is refused", "[go](vbscript:msgbox(1))"],
]) run(name, body, (g) => noLink(g) || (g.includes("go") ? "" : "the link text must survive"));
for (const [name, body, href] of [
  ["an https link is kept", "[a](https://example.test/x?a=1&b=2)", "https://example.test/x?a=1&amp;b=2"],
  ["an upper-case http scheme is kept", "[a](HTTP://example.test)", "HTTP://example.test"],
  ["a mailto link is kept", "[a](mailto:someone@example.test)", "mailto:someone@example.test"],
  ["a fragment link is kept", "[a](#usage)", "#usage"],
  ["a relative link is kept", "[a](../blob/dev/README.md)", "../blob/dev/README.md"],
]) run(name, body, has(`href="${href}"`));

// The status and label of a mention are board-mentions-harness.js's to check.
const mention = (n) => `<a class="ghref short" href="https://github.com/acme/rocket/issues/${n}" target="_blank" rel="noopener"`
  + ` data-ref="acme/rocket#${n}" data-mention="${n}">${refIcon(refState(`acme/rocket#${n}`))}rocket#${n}</a>`;
const web = (url) => `<a href="${url}" target="_blank" rel="noopener">${url}</a>`;
run("a mention is text while the repo is unknown", "fixed in #170", lacks("<a"));
STATE = { project: { repo: "acme/rocket" } };
for (const [name, body, want] of [
  ["a bare mention links to the repo", "fixed in #170.", `<p>fixed in ${mention(170)}.</p>`],
  ["at the start of a line", "#170 is merged", `<p>${mention(170)} is merged</p>`],
  ["in brackets, and every one of several", "see (#7) and #8",
    `<p>see (${mention(7)}) and ${mention(8)}</p>`],
  ["in bold", "**#9 merged**", `<p><strong>${mention(9)} merged</strong></p>`],
  ["in a bullet", "- #12", `<ul>\n<li>${mention(12)}</li>\n</ul>`],
  ["in a table, whose cells hold inline marks and follow their column's alignment",
    "| A | B | C | D |\r\n|---|:--|:-:|--:|\r\n| **x** | `y` | [z](#z) | #12 |",
    `<table><thead><tr><th>A</th><th align="left">B</th><th align="center">C</th><th align="right">D</th></tr></thead>`
    + `<tbody><tr><td><strong>x</strong></td><td align="left"><code>y</code></td>`
    + `<td align="center"><a href="#z" target="_blank" rel="noopener">z</a></td><td align="right">${mention(12)}</td></tr></tbody></table>`],
  ["a table needs no outer pipes, drops extra cells, and ends at a line without a pipe", "Before\na | b\n--- | ---\n1 |\n1 | 2 | 3\nafter",
    "<p>Before</p>\n<table><thead><tr><th>a</th><th>b</th></tr></thead><tbody><tr><td>1</td></tr>"
    + "<tr><td>1</td><td>2</td></tr></tbody></table>\n<p>after</p>"],
  ["an empty cell keeps its column", "| | b |\n|---|---|\n| 1 | |",
    "<table><thead><tr><th></th><th>b</th></tr></thead><tbody><tr><td>1</td><td></td></tr></tbody></table>"],
  ["an escaped pipe stays in its cell, and a cell cannot write markup", "| `a\\|b` |\n|---|\n| <img src=x> \\| y |",
    "<table><thead><tr><th><code>a|b</code></th></tr></thead><tbody><tr><td>&lt;img src=x&gt; | y</td></tr></tbody></table>"],
  ["a table closes the list above it and ends at the list below", "- i\n| A |\n|---|\n- j | k",
    "<ul>\n<li>i</li>\n</ul>\n<table><thead><tr><th>A</th></tr></thead><tbody></tbody></table>\n<ul>\n<li>j | k</li>\n</ul>"],
  ["a heading ends a table", "| A |\n|---|\n## b | c",
    "<table><thead><tr><th>A</th></tr></thead><tbody></tbody></table>\n<h2>b | c</h2>"],
  ["a fence ends a table, and one inside it stays as written", "| A |\n|---|\n```\n| x |\n|---|\n```",
    "<table><thead><tr><th>A</th></tr></thead><tbody></tbody></table>\n<pre>| x |\n|---|</pre>"],
  ["pipes without a rule of as many columns are no table", "a | b\nc | d\n\n| a | b |\n|---|\n\na\n---",
    "<p>a | b</p>\n<p>c | d</p>\n<p>| a | b |</p>\n<p>|---|</p>\n<p>a</p>\n<p>---</p>"],
  ["not inside code", "run `git log #170` now", "<p>run <code>git log #170</code> now</p>"],
  ["not inside a link's text", "[#170](https://example.test/x)",
    `<p><a href="https://example.test/x" target="_blank" rel="noopener">#170</a></p>`],
  ["not after code inside a link's text", "[`abc` (#170)](https://example.test/x)",
    `<p><a href="https://example.test/x" target="_blank" rel="noopener"><code>abc</code> (#170)</a></p>`],
  ["not after a link inside code", "`[a](https://x.test) #170`",
    `<p><code><a href="https://x.test" target="_blank" rel="noopener">a</a> #170</code></p>`],
  ["not glued to a word or a URL", "a#1 https://x.test/p#2", `<p>a#1 ${web("https://x.test/p#2")}</p>`],
  ["a bare address is a link, without the brackets and full stop around it", "see (https://x.test/a?b=1&c=2).",
    `<p>see (${web("https://x.test/a?b=1&amp;c=2")}).</p>`],
  ["in bold, in quotes and in angle brackets", `**https://x.test/a**, "https://x.test/b", 'https://x.test/c' <http://localhost:4173/>`,
    `<p><strong>${web("https://x.test/a")}</strong>, &quot;${web("https://x.test/b")}&quot;, &#39;${web("https://x.test/c")}&#39; `
    + `&lt;${web("http://localhost:4173/")}&gt;</p>`],
  ["with its own brackets and apostrophe", "https://x.test/Foo_(bar) https://x.test/?ids[]=3 https://x.test/Rubik's_Cube",
    `<p>${web("https://x.test/Foo_(bar)")} ${web("https://x.test/?ids[]=3")} ${web("https://x.test/Rubik&#39;s_Cube")}</p>`],
  ["with an apostrophe or a pair inside its brackets, or one that never closes",
    "https://x.test/Help_(Beatles'_song) https://x.test/Foo_(bar_(baz)) https://x.test/a(b",
    `<p>${web("https://x.test/Help_(Beatles&#39;_song)")} ${web("https://x.test/Foo_(bar_(baz))")} ${web("https://x.test/a(b")}</p>`],
  ["with quoted values inside its brackets",
    "https://x.test/getbytitle('Documents')/items https://x.test/Products(ID='x')/y https://x.test/P(ID='x',K='y')",
    `<p>${web("https://x.test/getbytitle(&#39;Documents&#39;)/items")} ${web("https://x.test/Products(ID=&#39;x&#39;)/y")} `
    + `${web("https://x.test/P(ID=&#39;x&#39;,K=&#39;y&#39;)")}</p>`],
  ["without the quotes and curly brackets of a value around it, but with its own",
    "{'url': 'https://x.test/a'} {https://x.test/a} ['https://x.test/a','https://x.test/b'] https://x.test/{id}/a",
    `<p>{&#39;url&#39;: &#39;${web("https://x.test/a")}&#39;} {${web("https://x.test/a")}} `
    + `[&#39;${web("https://x.test/a")}&#39;,&#39;${web("https://x.test/b")}&#39;] ${web("https://x.test/{id}/a")}</p>`],
  ["only up to the end of a host that a possessive, a comma or a bracket follows",
    "https://example.com's https://example.com’s https://a.test,https://b.test https://x.test(docs) http://x.test:4173?a=1&b=2",
    `<p>${web("https://example.com")}&#39;s ${web("https://example.com")}’s ${web("https://a.test")},${web("https://b.test")} `
    + `${web("https://x.test")}(docs) ${web("http://x.test:4173?a=1&amp;b=2")}</p>`],
  ["nor past a path that one of these follows, but with an apostrophe inside its words",
    "https://x.test/web's https://x.test/web’s https://a.test/x,https://b.test/y https://x.test/a(see section 2) https://x.test/Levi's/a",
    `<p>${web("https://x.test/web")}&#39;s ${web("https://x.test/web")}’s ${web("https://a.test/x")},${web("https://b.test/y")} `
    + `${web("https://x.test/a")}(see section 2) ${web("https://x.test/Levi&#39;s/a")}</p>`],
  ["with the full stop of its host only when a path follows", "https://example.com./docs https://x.test. Then",
    `<p>${web("https://example.com./docs")} ${web("https://x.test")}. Then</p>`],
  ["only up to Chinese or Korean words right after a host, but with a host in such a script",
    "请打开https://example.com然后登录 http://localhost:3000에서 https://日本語.jp/a",
    `<p>请打开${web("https://example.com")}然后登录 ${web("http://localhost:3000")}에서 ${web("https://日本語.jp/a")}</p>`],
  ["up to a dash or punctuation of another script, but with an en dash inside it",
    "https://x.test/a。次の文 （https://x.test/a） «https://x.test/a» https://x.test—then https://x.test/A–B_c https://x.test/a– "
    + "https://x.test/a؟ https://x.test/a। https://x.test/a‘ "
    + "https://x.test/a។ https://x.test/a‥ https://x.test/a〜 ［https://x.test/a］ 〔https://x.test/a〕 https://x.test/a・b",
    `<p>${web("https://x.test/a")}。次の文 （${web("https://x.test/a")}） «${web("https://x.test/a")}» ${web("https://x.test")}—then `
    + `${web("https://x.test/A–B_c")} ${web("https://x.test/a")}– `
    + `${web("https://x.test/a")}؟ ${web("https://x.test/a")}। ${web("https://x.test/a")}‘ `
    + `${web("https://x.test/a")}។ ${web("https://x.test/a")}‥ ${web("https://x.test/a")}〜 `
    + `［${web("https://x.test/a")}］ 〔${web("https://x.test/a")}〕 ${web("https://x.test/a・b")}</p>`],
  ["up to a bracket whose text has such a dash or punctuation", "https://x.test/a(旧版，已停用) https://x.test/a(b—c)",
    `<p>${web("https://x.test/a")}(旧版，已停用) ${web("https://x.test/a")}(b—c)</p>`],
  ["up to the backtick of code that wraps onto another line",
    "run `curl https://x.test/a\nhttps://x.test/health` to check\nhttps://x.test/a(b`)",
    `<p>run \`curl ${web("https://x.test/a")}</p>\n<p>${web("https://x.test/health")}\` to check</p>\n<p>${web("https://x.test/a(b")}\`)</p>`],
  ["beside a mention", "https://github.com/acme/rocket/issues/7, https://x.test/a", `<p>${mention(7)}, ${web("https://x.test/a")}</p>`],
  ["as a mention in angle brackets too", "<https://github.com/acme/rocket/issues/7>", `<p>&lt;${mention(7)}&gt;</p>`],
  ["but not in code", "run `curl https://x.test/a` now", "<p>run <code>curl https://x.test/a</code> now</p>"],
  ["nor a second time in a link", "[https://x.test/a](https://x.test/b)",
    `<p><a href="https://x.test/b" target="_blank" rel="noopener">https://x.test/a</a></p>`],
  ["a link whose target has its own brackets keeps them", "([w](https://x.test/Foo_(bar)))",
    `<p>(<a href="https://x.test/Foo_(bar)" target="_blank" rel="noopener">w</a>)</p>`],
  ["nor one cut short, inside a word or without a host", "https://x.test/lo… https://www.… https://exa-… https://me@… xhttps://x.test https://",
    "<p>https://x.test/lo… https://www.… https://exa-… https://me@… xhttps://x.test https://</p>"],
  ["nor one with a placeholder in it",
    "http://localhost:<port>/ http://localhost:$PORT/health http://localhost:{port}/a https://api.{region}.x.test/a "
    + "https://api.<region>.x.test/a https://api-{region}.x.test/a https://api-$R.x.test/a http://localhost:[port]/ https://me@<host>/a "
    + "https://pr<number>.x.test/ https://pr{n}.x.test/a https://pr$N.x.test/a https://preview-*.x.test/a http://localhost:*/ "
    + "http://127.0.0.1:8839/?t=<token> https://x.test/<id>/a https://x.test/<owner/repo>/a https://x.test/cb?code=<code> "
    + "http://localhost[:port]/a https://pr[number].x.test/ http://localhost:*",
    "<p>http://localhost:&lt;port&gt;/ http://localhost:$PORT/health http://localhost:{port}/a https://api.{region}.x.test/a "
    + "https://api.&lt;region&gt;.x.test/a https://api-{region}.x.test/a https://api-$R.x.test/a http://localhost:[port]/ https://me@&lt;host&gt;/a "
    + "https://pr&lt;number&gt;.x.test/ https://pr{n}.x.test/a https://pr$N.x.test/a https://preview-*.x.test/a http://localhost:*/ "
    + "http://127.0.0.1:8839/?t=&lt;token&gt; https://x.test/&lt;id&gt;/a https://x.test/&lt;owner/repo&gt;/a https://x.test/cb?code=&lt;code&gt; "
    + "http://localhost[:port]/a https://pr[number].x.test/ http://localhost:*</p>"],
  ["but one that emphasis, a note or an HTML tag follows is a link",
    "*See https://x.test.* *https://x.test*. https://x.test[1]. https://x.test/a<br>b https://x.test.<br/>b https://x.test/a</b> "
    + "https://x.test/a<!--b--> https://x.test/a<https://x.test/b>",
    `<p>*See ${web("https://x.test")}.* *${web("https://x.test")}*. ${web("https://x.test")}[1]. ${web("https://x.test/a")}&lt;br&gt;b `
    + `${web("https://x.test")}.&lt;br/&gt;b ${web("https://x.test/a")}&lt;/b&gt; ${web("https://x.test/a")}&lt;!--b--&gt; `
    + `${web("https://x.test/a")}&lt;${web("https://x.test/b")}&gt;</p>`],
  ["but one right after Chinese text is a link", "详见https://x.test/a。", `<p>详见${web("https://x.test/a")}。</p>`],
  ["nor one cut short at a bracket or an apostrophe",
    "https://x.test/Foo_(ba… https://x.test/Foo_(… (https://x.test/Foo_(ba…) https://x.test/Rubik'…",
    "<p>https://x.test/Foo_(ba… https://x.test/Foo_(… (https://x.test/Foo_(ba…) https://x.test/Rubik&#39;…</p>"],
  ["a quote ends an address, so it cannot write markup", 'https://x.test/a"onclick=x <img>',
    `<p>${web("https://x.test/a")}&quot;onclick=x &lt;img&gt;</p>`],
  ["code that closes inside a link's target cannot write attributes", "`[t](http://y.test/`https://a.test/style=position:fixed;inset:0/x)",
    `<p><code>[t](http://y.test/</code>${web("https://a.test/style=position:fixed;inset:0/x")})</p>`],
  ["not with letters after it", "#12abc", "<p>#12abc</p>"],
  ["not an escaped quote's entity", "it's", "<p>it&#39;s</p>"],
]) run(name, body, (g) => g === want ? "" : "expected " + JSON.stringify(want));

// A click goes through the board's own click handler, with the view stubbed.
const boardClick = document.listeners.click.find(fn => String(fn).includes("openMention"));
let opened = [];
openPRView = (n) => { opened.push(n); };
openThreadLink = (n, url) => { opened.push(`thread ${n} ${url}`); };
STATE.pulls = [{ number: 7 }];
STATE.review_pulls = [{ number: 8 }];
const threadUrl = "https://github.com/acme/rocket/pull/7#discussion_r5";
function clickMention(n, extra = {}, href = "") {
  opened = [];
  const a = { dataset: { mention: String(n) }, href, hash: href.replace(/^[^#]*/, ""), getAttribute: () => href };
  let prevented = false;
  const ev = Object.assign({ type: "click", button: 0, preventDefault: () => { prevented = true; },
    target: { closest: (sel) => sel === "a[data-mention]" || sel === "a[href]" ? a : null } }, extra);
  boardClick(ev);
  return { opened: opened.join(","), prevented };
}
const viewHost = el("prview");
viewHost.hidden = true;
for (const [name, got, want] of [
  ["a mention of a board pull request opens its view", clickMention(7), { opened: "7", prevented: true }],
  ["and one waiting for review", clickMention(8), { opened: "8", prevented: true }],
  ["a number the board does not hold goes to GitHub", clickMention(9), { opened: "", prevented: false }],
  ["a cmd-click goes to GitHub", clickMention(7, { metaKey: true }), { opened: "", prevented: false }],
  ["a middle click goes to GitHub", clickMention(7, { button: 1 }), { opened: "", prevented: false }],
  ["a link to a thread opens the view, then the thread", clickMention(7, {}, threadUrl), { opened: `7,thread 7 ${threadUrl}`, prevented: true }],
  ["a cmd-click on one goes to GitHub", clickMention(7, { metaKey: true }, threadUrl), { opened: "", prevented: false }],
  ["so does one the board does not hold", clickMention(9, {}, threadUrl), { opened: "", prevented: false }],
]) check(name, JSON.stringify(got), JSON.stringify(want));
viewHost.hidden = false;
PRVIEW = "7";
check("the open pull request's own mention stays put",
  JSON.stringify(clickMention(7)), JSON.stringify({ opened: "", prevented: true }));
check("a link to one of its threads shows the thread",
  JSON.stringify(clickMention(7, {}, threadUrl)), JSON.stringify({ opened: `thread 7 ${threadUrl}`, prevented: true }));
STATE.pulls = [];
check("also once the board has dropped it",
  JSON.stringify(clickMention(7, {}, threadUrl)), JSON.stringify({ opened: `thread 7 ${threadUrl}`, prevented: true }));
PRVIEW = null;
viewHost.hidden = true;

// A link to this board opens here, since the desktop app would hand it to a browser without the cookie.
STATE = { project: { sessions: { ask: "rocket-ask", coordinator: "rocket-coordinator" } }, pulls: [{ number: 7 }], review_pulls: [],
  todos: [{ id: "c1", session: "rocket-work-a1" }],
  panels: { trunk_red: { data: { lead_session: "rocket-trunk-red", supervisor: { lead: "working" } } } } };
const real = { todoAction, openViewForHash, openIssue, toast, hidePRView, showPRTab };
todoAction = (kind, id) => { opened.push(`${kind} ${id}`); };
// A link opens a view anew, never as a step back, which would drop a late answer from the board.
openViewForHash = (h, back = true) => { opened.push(`view ${h}${back ? " back" : ""}`); };
openIssue = n => { opened.push(`issue ${n}`); };
hidePRView = () => { if (PRVIEW) opened.push("close"); };
showPRTab = tab => { opened.push(`tab ${tab}`); };
toast = text => { opened.push(text); };
window.open = uri => { opened.push(`browser ${uri}`); };
function clickLink(href, extra = {}) {
  opened = [];
  let prevented = false;
  const a = { dataset: {}, getAttribute: () => href };
  boardClick(Object.assign({ type: "click", button: 0, preventDefault: () => { prevented = true; },
    target: { closest: sel => sel === "a[href]" ? a : null } }, extra));
  return `${opened.join(",")}${prevented ? "" : "|followed"}`;
}
const HERE = "http://127.0.0.1:8000/", MOVED = "http://127.0.0.1:65246/";
for (const [name, href, want] of [
  ["a link to a task card opens it as a click on the card does", `${HERE}#work=rocket-work-a1`, "opensession c1"],
  ["also by the name localhost", "http://localhost:8000/#work=rocket-work-a1", "opensession c1"],
  ["also from before the app took a new port", `${MOVED}#work=rocket-work-a1`, "opensession c1"],
  ["and the coordinator's", `${MOVED}#work=rocket-coordinator`, "view work=rocket-coordinator"],
  ["and the running trunk-red lead's", `${HERE}#work=rocket-trunk-red`, "view work=rocket-trunk-red"],
  ["a card that is gone is said, never attached to", `${HERE}#work=rocket-work-b2`, "That task is not on this board."],
  ["another board's card goes to the browser", `${MOVED}#work=comet-work-a1`, "|followed"],
  ["a pull request opens", `${HERE}#pr=7/checks`, "view pr=7/checks"],
  ["one that is gone is said", `${HERE}#pr=9`, "Pull request #9 is not on this board."],
  ["another port's goes to the browser", `${MOVED}#pr=7`, "|followed"],
  ["an issue opens", `${HERE}#issue=12`, "issue 12"],
  ["a panel tab opens", `${HERE}#pulls`, "view pulls"],
  ["a file the board serves goes to the browser", `${HERE}api/x#pr=7`, "|followed"],
  ["so does a link with a query", `${HERE}?fixture=1#pr=7`, "|followed"],
  ["so does a relative link", "#usage", "|followed"],
  ["so does another host's", "https://evil.test/#work=rocket-work-a1", "|followed"],
]) check(name, clickLink(href), want);
STATE.panels.trunk_red.data.supervisor.lead = "absent";
check("a lead that is not running is never attached to", clickLink(`${HERE}#work=rocket-trunk-red`), "That task is not on this board.");
const cardLink = `${HERE}#work=rocket-work-a1`;
check("a cmd-click on a board link opens a browser tab", clickLink(cardLink, { metaKey: true }), "|followed");
document.documentElement.classList.add("shell");
check("but opens here in the app, which has no tabs", clickLink(cardLink, { metaKey: true }), "opensession c1");
document.documentElement.classList.remove("shell");
PRVIEW = "7";
viewHost.hidden = false;
check("the open pull request's own link only switches its tab", clickLink(`${HERE}#pr=7/files`), "tab files");
history.replaceState({ under: ["issue=12"] }, "", location.href);
check("a panel tab closes the view that covers it", clickLink(`${HERE}#pulls`), "close,view pulls");
check("and leaves no way back", JSON.stringify(viewsUnder()), "[]");
check("an issue leaves it open underneath", clickLink(`${HERE}#issue=12`), "issue 12");
PRVIEW = null;
viewHost.hidden = true;
for (const [name, uri, want] of [
  ["a board link in a terminal opens here", cardLink, "opensession c1"],
  ["any other goes to the browser", "https://example.test/x", "browser https://example.test/x"],
  ["and a script URL nowhere", "javascript:alert(1)", ""],
]) { opened = []; openTranscriptLink(uri); check(name, opened.join(","), want); }
({ todoAction, openViewForHash, openIssue, toast, hidePRView, showPRTab } = real);
STATE = null;

function check(name, got, want) {
  if (got === want) { console.log("  ok  " + name); return; }
  fails++;
  console.log("  FAIL " + name + " — got " + JSON.stringify(got) + ", want " + JSON.stringify(want));
}
check("safeHref refuses a script URL handed straight from data", safeHref("javascript:alert(1)"), "");
check("and one behind leading whitespace", safeHref(" \tjavascript:alert(1)"), "");
check("and one with a newline inside the scheme", safeHref("java\nscript:alert(1)"), "");
check("safeHref passes a GitHub URL through unchanged",
  safeHref("https://github.com/o/r/pull/1"), "https://github.com/o/r/pull/1");
check("safeHref of nothing is empty", safeHref(undefined), "");
check("esc escapes a single quote, so a single-quoted attribute holds",
  esc(`a'b"c<d>&`), "a&#39;b&quot;c&lt;d&gt;&amp;");

// A refused URL renders no link at all. `href=""` would open the board itself.
check("extLink links a GitHub URL",
  extLink("https://github.com/o/r/pull/1", `class="x"`, "go"),
  `<a class="x" href="https://github.com/o/r/pull/1" target="_blank" rel="noreferrer">go</a>`);
check("extLink renders a refused URL as text", extLink("javascript:alert(1)", `class="x"`, "go"),
  `<span class="x">go</span>`);
check("and a missing one", extLink("", `class="x"`, "go"), `<span class="x">go</span>`);
check("or as nothing when the link is all there is", extLink(undefined, `class="x"`, "go", ""), "");
for (const url of ["javascript:alert(1)", "", undefined]) {
  const chip = prChip("b", { b: { url, number: 5, title: "t" } });
  check(`a PR chip for ${JSON.stringify(url)} is text`, /<a|href/.test(chip) ? chip : "text", "text");
  const overview = ghOverviewHTML({ url, number: 5, body: "" });
  check(`and the overview offers no GitHub link for it`,
    /href|Open on GitHub/.test(overview) ? overview : "none", "none");
}

// One layer of entities per pass, so a long chain must not cost a pass per layer.
const chain = "&" + "amp;".repeat(100000) + "#106;avascript:alert(1)";
const started = Date.now();
check("a long entity chain is refused", safeHref(chain), "");
check("and refused quickly", Date.now() - started < 500, true);
check("a doubly escaped https URL still passes",
  safeHref("https&amp;#58;//example.test"), "https&amp;#58;//example.test");

const ruleStarted = Date.now();
prMarkdown("| a |\n|-" + " ".repeat(100000) + "x|");
check("a long line that is almost a table's rule is refused quickly", Date.now() - ruleStarted < 500, true);

const linkStarted = Date.now();
prMarkdown("[".repeat(300) + "a](/" + " ".repeat(4000));
check("a long run of spaces in a local link is read quickly", Date.now() - linkStarted < 500, true);

console.log(fails ? "\n" + fails + " failed" : "\nall markdown checks passed");
process.exit(fails ? 1 : 0);
