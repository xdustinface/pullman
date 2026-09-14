// Drives `prMarkdown()` (extracted from scripts/board/web/index.html).
//
// A pull-request body is turned into HTML and written with `innerHTML`, so the
// escaping is the load-bearing half: a body is text somebody wrote, and it must
// never become markup this page runs. Every construct is built from escaped
// text, and these cases are what says so.
function esc(s) {
  return String(s).replace(/&/g, "&amp;").replace(/</g, "&lt;")
    .replace(/>/g, "&gt;").replace(/"/g, "&quot;");
}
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
run("an empty body renders nothing rather than throwing", "", (g) =>
  g.trim() === "" ? "" : "expected empty output");

console.log(fails ? "\n" + fails + " failed" : "\nall markdown checks passed");
process.exit(fails ? 1 : 0);
