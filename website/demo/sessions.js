"use strict";

// The sessions the website opens, all made up. Each is written once as steps, then shown as the
// events of the agent view or as the lines of a terminal.

const DEMO_NOW = Date.parse("2026-07-26T14:32:10+10:00") / 1000;

// A step is its kind, then: `user` minutes ago and text, `end` text, cost and context tokens,
// `read` path and lines, `grep` pattern and path, `run` command, output and seconds,
// `edit` path, added and removed lines and a few of them.
const DEMO_SESSIONS = {
  "rocket-work-s1": { agent: "claude", model: "opus", effort: "high", mode: { permission_mode: "acceptEdits" }, steps: [
    ["user", 372, "/pr Search takes ten seconds on large accounts. Find out why and fix it."],
    ["say", "I'll trace the slow request first, then look at how the web app reads the results."],
    ["read", "src/api/search.rs", 96],
    ["grep", "fn find", "src/index/mod.rs"],
    ["read", "web/src/search/useSearch.ts", 22],
    ["run", "cargo bench --bench search large_account", "search/large_account   time: [9.76 s 9.81 s 9.88 s]\n                       hits: 48,212", 31],
    ["say", "Search builds the whole list before it answers, so a large account waits for all 48,212 hits. I'll return one page at a time, with a cursor for the next."],
    ["edit", "src/api/search.rs", 24, 6, [
      "-    index.find(&query.q).collect()",
      "+    let limit = query.limit.unwrap_or(DEFAULT_LIMIT).min(MAX_LIMIT) as usize;",
      "+    let start = query.cursor.as_deref().map(decode_cursor).unwrap_or(0);"]],
    ["edit", "src/api/cursor.rs", 14, 0],
    ["edit", "tests/api/search_pages.rs", 18, 0],
    ["run", "cargo test search", "running 14 tests\n..............\ntest result: ok. 14 passed; 0 failed; finished in 0.21s", 9],
    ["run", "gh pr create --fill", "https://github.com/mintkite/rocket/pull/412", 3],
    ["say", "Opened #412: the API answers with 50 results and a cursor. The web app has to ask for the next page, so that goes into a pull request of its own."],
    ["edit", "web/src/search/useSearch.ts", 21, 11],
    ["edit", "web/src/ui/useInView.ts", 14, 0],
    ["run", "npm --prefix web test", "Test Files  9 passed (9)\n     Tests  61 passed (61)", 7],
    ["run", "gh pr create --fill", "https://github.com/mintkite/rocket/pull/417", 3],
    ["end", "Both pull requests are open.\n\n| Pull request | What it does | State |\n|---|---|---|\n| #412 | The API answers one page at a time | Checks passed |\n| #417 | The list loads the next page as you scroll | Checks running |\n\nMerge #412 first. #417 reads the cursor it adds.", 1.84, 71000],
    ["user", 9, "Nice. How much faster is it on the big account?"],
    ["run", "cargo bench --bench search large_account", "search/large_account   time: [71.4 ms 72.0 ms 72.9 ms]\n                       change: [-99.27% -99.26% -99.25%]", 24],
    ["end", "**The first results show in 72 ms instead of 9.8 s.** The rest arrive as you scroll, 50 at a time.", 0.22, 74000],
  ] },
  "rocket-pr-412-converge": { agent: "claude", model: "opus", effort: "high", mode: { permission_mode: "acceptEdits" }, steps: [
    ["user", 64, "/converge 412"],
    ["say", "The branch is current with `main`, so I'll start the review now."],
    ["converge"],
    ["say", "Converge is running on `feat/api-search-pagination` against `main`, with up to five cycles."],
    ["end", "**#412 is ready to merge.** The review found three problems and all three are fixed. The gate passed on the final commit.\n\n- A cursor from another search is refused with a 400.\n- A `limit` of 0 no longer returns an empty page forever.\n- The last page carries no `next_cursor`.", 0.94, 58000],
    ["user", 12, "Can I merge this without waiting for #417?"],
    ["read", "web/src/search/useSearch.ts", 43],
    ["end", "**Yes, but bring #417 in soon after.** The web app reads only the first page until then, so a list stops at 50 results.\n\n| Where | Until #417 lands |\n|---|---|\n| Search page | Stops at 50 results |\n| Invoice picker | Works, it never shows more than 20 |\n| Export | Works, it reads the index itself |", 0.11, 61000],
  ] },
  "birds-work-m1": { agent: "codex", model: "codex:gpt-6-luna", effort: "ultra", mode: { approval_policy: "on-request", sandbox: "workspace-write" }, steps: [
    ["user", 48, "$pr Name a bird from its song"],
    ["say", "I'll match the recording on the phone, then check the name against the season."],
    ["run", "swift test --filter SongMatcher", "Executed 50 tests, with 3 failures", 14],
    ["end", "It names the bird in 47 of the 50 sample recordings.\n\n| Recordings | Named | Missed |\n|---|---|---|\n| Garden | 31 | 0 |\n| Woodland | 16 | 0 |\n| Windy days | 0 | 3 |\n\nThe three misses are windy days. The app now asks people to try again out of the wind.", 0.8, 52000],
    ["user", 9, "Good. Ask before it guesses."],
    ["end", "It asks whenever it is less than sure, and says why. The pull request is up to date.", 0.2, 56000],
  ] },
};

// The files of `rocket-work-s1`. The viewer shows the first one, `DEMO_REPORT`.
const DEMO_FILES = ["search-report.md", "search-before-after.mp4", "search-latency.pdf", "search-pages.html", "bench.log"]
  .map(name => ({ path: `~/artifacts/rocket-work-s1/${name}` }));
const DEMO_REPORT = `## Why search was slow, and what changed

Search on an account with 48,212 hits took 9.8 seconds. It now shows the first results in **72 ms**.

### What we measured

| Account | Hits | Before | First page now |
|---|---|---|---|
| Small | 310 | 64 ms | 58 ms |
| Medium | 6,940 | 1.4 s | 66 ms |
| Large | 48,212 | 9.8 s | 72 ms |

### The cause

\`search\` built the whole list before it answered, so the wait grew with the account.

### The fix

- The API answers with 50 results and a cursor for the next page (#412).
- The web app asks for the next page as you scroll (#417).

\`\`\`rust
let limit = query.limit.unwrap_or(DEFAULT_LIMIT).min(MAX_LIMIT) as usize;
let start = query.cursor.as_deref().map(decode_cursor).unwrap_or(0);
\`\`\`

### Still open

The export endpoint reads the index in the same way. It is next in line.
`;

// The finished review run of #412.
function convergeRun(turn, item, started) {
  const [opus, sonnet] = ["Opus 5.6", "Sonnet 5.6"];
  const step = (cycle, phase, models, seconds, result) =>
    ({ cycle, phase, models, agents: models.length, state: "done", seconds, result, hold: false });
  const finding = (id, state, title, file, line, by, why, ruled, commit = null) =>
    ({ id, cycle: Number(id[0]), state, title, file, line, by, why, ruled, commit, severity: state === "later" ? "suggestion" : "warning" });
  return { turn, item, run: "wf_412", name: "converge", status: "completed", started, ended: started + 1480, earlier: 0, outcome: "ready",
    phases: ["Review", "Verify", "Fix", "Verdict", "Gate"], bot: false, budget: 5,
    steps: [
      step(1, "Review", [opus, sonnet], 103, "3 to check, 1 note"), step(1, "Verify", [opus], 21, "2 confirmed"), step(1, "Fix", [opus], 412, "2 fixed"),
      step(2, "Review", [opus, sonnet], 88, "1 to check"), step(2, "Verify", [opus], 16, "1 confirmed"), step(2, "Fix", [opus], 240, "1 fixed"),
      step(3, "Review", [sonnet], 9, "Nothing critical"), step(3, "Verdict", [opus], 86, "Ready"), step(3, "Gate", ["Haiku 5.5"], 190, "Passed"),
    ],
    findings: [
      finding("1.1", "fixed", "A cursor from another search is accepted", "src/api/cursor.rs", 14, [opus, sonnet],
        "A cursor only says how far the last page got, so one from `boots` pages through the results for `hats`.",
        "Confirmed. The cursor now carries a hash of its query.", "1d4f6a8"),
      finding("1.2", "fixed", "A `limit` of 0 returns an empty page forever", "src/api/search.rs", 31, [opus],
        "The page is empty and still carries a cursor, so a client loops.", "Confirmed with a test.", "6aee7c6"),
      finding("2.3", "fixed", "The last page still carries a `next_cursor`", "src/api/search.rs", 37, [sonnet],
        "A client asks once more for nothing.", "Confirmed. It is `None` now when the page comes back short.", "1947ae0"),
      finding("1.4", "later", "`MAX_LIMIT` could live next to the other limits", "src/api/search.rs", 25, [sonnet],
        "`src/api/limits.rs` holds the rest.", ""),
    ] };
}

// A session as the events its driver writes.
function demoEvents(session) {
  const { agent, steps } = DEMO_SESSIONS[session];
  const codex = agent === "codex";
  const cwd = "/Users/dev/src/rocket";
  const events = [];
  let clock = DEMO_NOW - 7200, turn = "", turns = 0, items = 0, spent = 0;
  const add = (type, fields) => events.push({ seq: events.length + 1, at: clock, session, type, ...fields });
  const say = (role, text, phase) => add("message", { turn, item: `i${++items}`, role, text, ...(codex && phase ? { phase } : {}) });
  const tool = (kind, title, details = {}, result = {}, seconds = 1) => {
    const call = { turn, item: `i${++items}`, kind, title, ...details };
    clock += 3;
    add("tool.start", call);
    clock += seconds;
    add("tool.end", { ...call, status: "completed", ...result });
    return call.item;
  };
  const show = {
    user(minutes, text) {
      turn = `t${++turns}`;
      clock = DEMO_NOW - minutes * 60;
      add("state", { state: "working" });
      add("turn.start", { turn });
      say("user", text);
    },
    say(text) { clock += 6; say("assistant", text, "commentary"); },
    read: path => tool("tool", `Read ${path}`),
    grep: pattern => tool("tool", `Grep ${pattern}`),
    run: (command, output, seconds) => tool("command", command, { cwd }, { exit_code: 0, output }, seconds),
    edit: path => tool("file_change", path, { changes: [{ path, change: "update" }] }),
    converge() { const item = tool("tool", "Workflow"); add("workflow", convergeRun(turn, item, clock)); },
    end(text, cost, total) {
      clock += 8;
      say("assistant", text, "final_answer");
      spent += cost;
      add("usage", { turn, last: { total }, tokens: { input: total * 2, output: 900, total: total * 2 },
        cost_usd: cost, total_cost_usd: Number(spent.toFixed(2)), context_window: 200000 });
      add("turn.end", { turn, status: "completed" });
      add("state", { state: "idle" });
    },
  };
  steps.forEach(([kind, ...rest]) => show[kind](...rest));
  return events;
}

// The same session as Claude Code's terminal draws it, as HTML in the page's own colours.
function demoTerminal(session, columns = 118) {
  const LOOK = { dim: "color:var(--mut)", bold: "font-weight:700", ok: "color:var(--ok)", bad: "color:var(--bad)", code: "color:var(--run)",
    mode: "color:var(--merged)", logo: "color:#d97757", you: "font-weight:700;background:var(--surf3)", caret: "background:var(--term-fg);color:var(--term-bg)" };
  const lines = [];
  const line = (...parts) => lines.push(parts.map(([look, text]) => `<span style="${LOOK[look] || ""}">${esc(text)}</span>`).join(""));
  const gap = () => lines.push("");
  const branch = (text, look = "dim") => text.split("\n").forEach((part, i) => line(["dim", i ? "     " : "  ⎿  "], [look, part]));
  const call = (name, detail) => line(["ok", "⏺ "], ["bold", name], ["", `(${detail})`]);
  const words = (text, look) => text.split(/(\*\*[^*]+\*\*|`[^`]+`)/).filter(Boolean).flatMap(part => {
    const [as, plain] = part.startsWith("**") ? ["bold", part.slice(2, -2)] : part.startsWith("`") ? ["code", part.slice(1, -1)] : [look, part];
    return plain.split(/(?<= )/).map(word => [as, word]);
  });
  const wrap = (text, lead, look = "") => {
    let row = [[look, lead]], width = 2;
    for (const [as, word] of words(text, look)) {
      if (width + word.trimEnd().length > columns) { line(...row); row = [[look, "  "]]; width = 2; }
      row.push([as, word]);
      width += word.length;
    }
    line(...row);
  };
  const table = text => {
    const rows = text.split("\n").filter(row => !/^\|[-|]+$/.test(row)).map(row => row.split("|").slice(1, -1).map(cell => cell.trim()));
    const widths = rows[0].map((_, i) => Math.max(...rows.map(row => row[i].length)));
    rows.forEach((row, i) => line(["", "  "], ...row.map((cell, j) => [i ? "" : "bold", cell.padEnd(widths[j] + 3)])));
  };
  const report = text => text.split("\n\n").forEach((part, i) => {
    if (part.startsWith("|")) table(part); else part.split("\n").forEach((row, j) => wrap(row, i || j ? "  " : "⏺ "));
    gap();
  });
  const show = {
    user(_, text) { wrap(text, "❯ ", "you"); gap(); },
    say: report,
    end: report,
    read(path, count) { call("Read", path); branch(`Read ${count} lines`); gap(); },
    grep(pattern, path) { call("Search", `pattern: "${pattern}"`); branch(`Found 1 line in ${path}`); gap(); },
    run(command, output) { call("Bash", command); output.split("\n").forEach((row, i) => line(["dim", i ? "     " : "  ⎿  "], [/ok\.|passed/.test(row) ? "ok" : "dim", row])); gap(); },
    edit(path, added, removed, diff = []) {
      call("Update", path);
      branch(`Added ${added} lines${removed ? `, removed ${removed}` : ""}`);
      diff.forEach(row => line([row[0] === "+" ? "ok" : "bad", `      ${row}`]));
      gap();
    },
  };
  line(["logo", " ▐▛███▜▌"], ["bold", "   Claude Code"]);
  line(["logo", "▝▜█████▛▘"], ["dim", "  Opus 5.6"]);
  line(["logo", "  ▘▘ ▝▝"], ["dim", "    ~/src/rocket"]);
  gap();
  DEMO_SESSIONS[session].steps.forEach(([kind, ...rest]) => show[kind](...rest));
  line(["dim", "─".repeat(columns)]);
  line(["", "❯ "], ["caret", " "]);
  line(["dim", "─".repeat(columns)]);
  line(["mode", "  ⏵⏵ accept edits on"], ["dim", " (shift+tab to cycle)"]);
  return `<div style="box-sizing:border-box;height:100%;overflow:hidden;padding:10px 14px;background:var(--term-bg);color:var(--term-fg);font:12px/16.6px var(--mono);white-space:pre;display:flex;flex-direction:column;justify-content:flex-end">${
    lines.map(text => `<div style="min-height:16.6px">${text}</div>`).join("")}</div>`;
}
