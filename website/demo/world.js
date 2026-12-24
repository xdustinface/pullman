"use strict";

// The repositories in the website's screens. They are made up, except Pullman's own, whose pull requests
// are real. `scripts/record-website.py` adds this file to the app's page before `boot.js`, and `?repo=`
// picks the one the page shows.

const M = n => n * 60;
const H = n => n * 3600;
const D = n => n * 86400;
const AGO = seconds => DEMO_NOW - seconds;

// Agent, model and effort.
const OPUS = ["claude", "claude-opus-5-6", "high"];
const SONNET = ["claude", "claude-sonnet-5-6", "medium"];
const LUNA = ["codex", "gpt-6-luna", "ultra"];
const NEON = ["antigravity", "antigravity:neon", ""];

// Where the review run of a pull request stands.
const READY = {
  converge_session: "idle",
  converge: { stop: "ready", verdict: "READY", running: false, stale: false, moved: false, at: AGO(M(38)),
    stage: "publish", area_total: 3, classified: true, areas: ["api", "index", "docs"] },
};
const cycling = cycle => ({
  converge_session: "running", own_sessions: { working: true },
  converge: { stage: "converge", running: true, stale: false, cycle, budget: 5, at: AGO(M(1)) },
});
const asks = (text, ago) => ({
  attention: AGO(ago), converge_session: "idle", own_sessions: { asks: true, attention: AGO(ago) },
  choosing: { session: "converge", kind: "question", at: AGO(ago), text },
  converge: { stage: "publish", stop: "needs-input", running: false, stale: false, moved: false, at: AGO(ago),
    questions: [text] },
});
const wantsToRun = (text, reason, ago) => ({
  attention: AGO(ago), work_session: "idle", own_sessions: { asks: true, attention: AGO(ago) },
  choosing: { session: "main", kind: "command", at: AGO(ago), text, titled: false, reason },
});

const pull = (number, title, branch, additions, deletions, more = {}) =>
  ({ number, title, branch, additions, deletions, ago: H(5), labels: [], ...more });
const task = (id, title, category, more = {}) => ({ id, title, category, pulls: [], ...more });
const said = (text, ago, [agent, model, effort]) =>
  ({ said: text, at: AGO(ago), agent, model, effort, context: 61000, subagents: 0, turns: 3, files: 5 });

const DEMO_REPOS = {
  rocket: {
    owner: "mintkite", palette: "pullman", categories: ["Search", "Billing", "Public API", "Docs"],
    merged: { 371: "refactor(billing): split the invoice query", 366: "docs: publish the changelog as a page" },
    pulls: [
      pull(412, "feat(api): paginate the search endpoint", "feat/api-search-pagination", 63, 7,
        { labels: ["backend"], ago: M(40), run: { ...READY, attention: AGO(M(38)), own_sessions: { attention: AGO(M(38)) } } }),
      pull(417, "feat(web): load more results as you scroll", "feat/web-load-more", 96, 21,
        { labels: ["web"], checks: "running", ago: M(22), run: asks("When the next page fails to load, what should people see?", M(4)) }),
      pull(409, "fix(ui): keep the sidebar width on reload", "fix/ui-sidebar-width", 64, 12,
        { labels: ["web"], ago: D(1), behind: 5, run: cycling(2) }),
      pull(403, "feat(api): rate-limit the export endpoint", "feat/api-export-rate-limit", 158, 22,
        { labels: ["backend"], ago: H(9), run: cycling(1) }),
      pull(415, "feat(web): invoice export, CSV rows", "feat/web-invoice-export", 770, 33,
        { labels: ["web"], checks: "running", active: true, ago: M(6), behind: 2, run: { work_session: "running" } }),
      pull(410, "refactor(api): share one connection pool", "refactor/shared-db-pool", 304, 288,
        { labels: ["backend"], author: "alice", ago: D(1), behind: 3 }),
      pull(407, "feat(jobs): retry failed webhook deliveries with backoff", "feat/webhook-backoff", 412, 60,
        { labels: ["backend"], ago: H(7), behind: 3, run: wantsToRun("Send a test event to the staging receiver", "It connects to a host outside this machine", M(25)) }),
    ],
    tasks: [
      task("s1", "Fix slow search on large accounts", "Search", { pinned: true, stage: "review", branch: "feat/web-load-more", pulls: [412, 417],
        says: said("**The first results show in 72 ms instead of 9.8 s.** The rest arrive as you scroll.", M(9), OPUS) }),
      task("s2", "Send rate-limit headers from the public API", "Public API", { started: M(21), stage: "plan", plan: M(4),
        says: said("The plan has **two steps**: count requests per key each minute, then send three headers.", M(4), OPUS) }),
      task("s3", "Say why an instance is not ready", "Public API", { started: M(41), stage: "build", branch: "feat/health-check",
        says: said("The endpoint answers. Writing the test for a database that is down.", M(1), LUNA) }),
      task("s4", "Invoice export: write the CSV rows", "Billing", { stage: "review", branch: "feat/web-invoice-export", pulls: [415, 371], folded: ["415"],
        says: said("Columns are in and the tests pass. Checking the totals against three old invoices.", M(2), SONNET) }),
      task("s5", "Tidy up the invoice PDF", "Billing", { started: M(34), stage: "build", branch: "feat/invoice-pdf",
        says: said("Page numbers are in. Moving the total onto its own line.", M(1), NEON) }),
      task("s6", "Publish the changelog as a page", "Docs", { started: D(2), stage: "merged", branch: "docs/changelog-page", pulls: [366],
        says: said("Merged. The page builds from the tags now.", D(1), SONNET) }),
      task("s7", "Let the invoice PDF follow dark mode", "Billing", { issues: [386] }),
    ],
  },
  pullman: {
    owner: "xdustinface", viewer: "xdustinface", palette: "nord", categories: ["Boards", "Sessions", "Website"],
    pulls: [
      pull(446, "feat: launch Pullman's website", "feat/pullman-website-concepts", 2614, 1,
        { active: true, ago: M(11), run: asks("Which of the six designs should I build?", M(44)) }),
      pull(524, "feat: give background work its own line", "feat/background-work-line", 125, 52, { checks: "running", ago: M(19), run: cycling(1) }),
      pull(517, "feat: open another repo's links in its board", "feat/open-links-in-other-boards", 161, 13, { ago: M(52), run: READY }),
      pull(523, "fix: show a pull request's branches on hover", "fix/pr-hover-branches", 32, 13, { ago: H(2), run: READY }),
      pull(515, "feat: list the coordinator's questions in Needs you", "feat/coordinator-asks-in-needs-you", 504, 83, { run: cycling(2) }),
      pull(495, "feat: keep agent deliverables in per-session artifact folders", "feat/session-artifact-folders", 812, 127, { ago: H(8), run: READY }),
    ],
    tasks: [
      task("u1", "A homepage people want to scroll", "Website", { stage: "build", branch: "feat/pullman-website-concepts", pulls: [446],
        says: said("Six designs are ready to click through.", M(44), OPUS) }),
      task("u2", "Open another repo's links in its board", "Boards", { stage: "review", branch: "feat/open-links-in-other-boards", pulls: [517],
        says: said("A link to another repo now opens that repo's tab.", M(52), OPUS) }),
      task("u3", "Give background work its own line", "Sessions", { stage: "review", branch: "feat/background-work-line", pulls: [524],
        says: said("The line is in. Trying it with two agents at once.", M(2), LUNA) }),
      task("u4", "One Devices list for the whole machine", "Boards", { issues: [423] }),
    ],
  },
  birds: {
    owner: "tinwren", palette: "heather", categories: ["Listening", "Offline", "Widgets"], merged: { 179: "fix: open on the last screen" },
    pulls: [
      pull(188, "feat(listen): name a bird from its song", "feat/name-a-bird", 640, 71, { labels: ["ios"], run: READY }),
      pull(191, "fix(sync): keep sightings made off the grid", "fix/offline-sightings", 142, 30, { labels: ["android", "ios"], checks: "running", run: cycling(1) }),
      pull(185, "feat(widget): today's birds on the home screen", "feat/todays-birds", 410, 18, { labels: ["ios"], active: true, run: asks("Should the widget show yesterday's birds too?", M(12)) }),
      pull(183, "chore: bump the Kotlin compiler", "chore/kotlin", 8, 8, { labels: ["android"], author: "erin" }),
    ],
    tasks: [
      task("m1", "Name a bird from its song", "Listening", { stage: "review", branch: "feat/name-a-bird", pulls: [188],
        says: said("Names 47 of 50 sample recordings. The three misses are windy days.", M(6), LUNA) }),
      task("m2", "Keep sightings made without a signal", "Offline", { stage: "review", branch: "fix/offline-sightings", pulls: [191],
        says: said("Sightings queue up and go out in order once the phone is back.", M(3), OPUS) }),
      task("m3", "Today's birds on the home screen", "Widgets", { stage: "build", branch: "feat/todays-birds",
        says: said("The medium size is done. Laying out the small one.", M(1), NEON) }),
      task("m4", "A soft buzz when it knows the bird", "Listening"),
      task("m5", "Faster first launch", "Offline", { started: D(3), stage: "merged", branch: "perf/launch", pulls: [179],
        says: said("Merged. Cold start went from 2.1 s to 0.8 s.", D(1), OPUS) }),
    ],
  },
  shop: {
    owner: "oatandrye", palette: "umber", categories: ["Orders", "Checkout", "Bread"],
    pulls: [
      pull(207, "feat: order bread for the weekend", "feat/weekend-orders", 240, 96, { labels: ["design"], run: READY }),
      pull(209, "fix: keep the basket after a refresh", "fix/basket", 64, 12, { checks: "running", run: cycling(3) }),
      pull(204, "chore: update the checkout copy", "chore/checkout-copy", 12, 12, { active: true, run: asks("Should the button say Pay now, or Place order?", M(31)) }),
    ],
    tasks: [
      task("w1", "Order bread for the weekend", "Orders", { stage: "review", branch: "feat/weekend-orders", pulls: [207],
        says: said("Pick a day, pick a loaf, done. Three taps on a phone.", M(12), OPUS) }),
      task("w2", "Send receipts from the new template", "Checkout", { stage: "build", branch: "feat/receipts",
        says: said("The template renders. Checking the totals against three old receipts.", M(1), LUNA) }),
      task("w3", "Show what is still warm", "Bread", { stage: "build", branch: "feat/still-warm",
        says: said("The list updates when a tray leaves the oven.", M(2), SONNET) }),
      task("w4", "Gift cards", "Checkout"),
    ],
  },
  billing: {
    owner: "mintkite", palette: "lagoon", categories: ["Invoices", "Payments"],
    pulls: [
      pull(332, "feat: charge in the customer's own currency", "feat/currency", 520, 88, { run: READY }),
      pull(335, "fix: never send a reminder twice", "fix/reminders", 71, 19, { checks: "running", run: cycling(2) }),
      pull(329, "refactor: one place that rounds", "refactor/rounding", 140, 310, { active: true }),
    ],
    tasks: [
      task("b1", "Charge in the customer's own currency", "Payments", { stage: "review", branch: "feat/currency", pulls: [332],
        says: said("Rates are read once a day and kept with each invoice.", M(14), OPUS) }),
      task("b2", "Never send a reminder twice", "Invoices", { stage: "review", branch: "fix/reminders", pulls: [335],
        says: said("Found it: two workers picked up the same row.", M(2), LUNA) }),
      task("b3", "Refunds from the invoice page", "Payments", { stage: "build", branch: "feat/refunds",
        says: said("Partial refunds work. Now the full ones.", M(1), SONNET) }),
      task("b4", "Late fees, off by default", "Invoices"),
    ],
  },
  homelab: {
    owner: "you", palette: "midnight", categories: ["House", "Backups"],
    pulls: [
      pull(31, "feat: dim the lights when a film starts", "feat/film-lights", 210, 40, { run: READY }),
      pull(33, "fix: back up the photos every night", "fix/photo-backup", 33, 120, { checks: "running", run: cycling(1) }),
    ],
    tasks: [
      task("i1", "Dim the lights when a film starts", "House", { stage: "review", branch: "feat/film-lights", pulls: [31],
        says: said("The living room follows. The lamp by the door takes its time.", M(9), LUNA) }),
      task("i2", "Back up the photos every night", "Backups", { stage: "review", branch: "fix/photo-backup", pulls: [33],
        says: said("A night's backup went from 1.4 GB to 610 MB.", M(3), SONNET) }),
      task("i3", "A dashboard for the old tablet", "House", { stage: "build", branch: "feat/tablet",
        says: said("It shows the weather and which bin goes out.", M(1), OPUS) }),
    ],
  },
  "pixel-garden": {
    owner: "you", palette: "graphite", categories: ["Plants", "Weather"],
    pulls: [
      pull(12, "feat: rain that makes things grow", "feat/rain", 318, 24, { run: READY }),
      pull(13, "feat: bees", "feat/bees", 190, 6, { checks: "running", run: cycling(1) }),
    ],
    tasks: [
      task("p1", "Rain that makes things grow", "Weather", { stage: "review", branch: "feat/rain", pulls: [12],
        says: said("It rains. The tulips like it.", M(17), OPUS) }),
      task("p2", "Bees that find the nearest flower", "Plants", { stage: "build", branch: "feat/bees", pulls: [13],
        says: said("They fly in circles, but happy circles.", M(1), NEON) }),
      task("p3", "A slow sunset", "Weather"),
    ],
  },
};

// The questions in Chat, each with its follow-ups. The last one is open.
const CHAT = [
  [["Which screens still read the old search answer?", "Two of them: the invoice picker and the customer page."]],
  [["What changed in billing this week?", "Three pull requests merged, and the export moved off the request."]],
  [
    ["Why is search slow on large accounts?", `**It builds the whole list before it answers.** The more an account holds, the longer the first result takes.

- 40 hits: 0.1 seconds
- 3,100 hits: 0.7 seconds
- 48,212 hits: 9.8 seconds

Returning one page at a time fixes it. The index already reads lazily, so the change stays inside \`src/api/search.rs\`.`],
    ["Who else reads that list?", "The **invoice picker** and the **customer page**. Both take the whole list, so they keep working. The export reads the index itself."],
  ],
];

const demoChecks = (running, number) => ["Format", "Clippy", "Unit tests", "Integration tests", "Web tests",
  "Coverage", "Security audit", "Build"].map((name, i) => {
  const state = !running || i < 5 ? "passed" : i === 5 ? "running" : "queued";
  const start = AGO(M(40)) + i * 9;
  return { name, workflow: "CI", state, url: "#", run: number * 10, rerun: null,
    started: state === "queued" ? null : start, completed: state === "passed" ? start + 60 + i * 41 : null };
});

const viewer = repo => DEMO_REPOS[repo].viewer || "dev";

function demoPull(repo, { run, active, author = viewer(repo), ago, behind = 0, checks = "passed", ...p }) {
  const own = author === viewer(repo);
  const gated = own && checks === "passed";
  return { ...p, author, checks, base: "main", url: "#", draft: false, updated_ts: AGO(ago), mergeable: "MERGEABLE", behind_trunk: behind,
    worktree: own ? `/Users/dev/src/${repo}/.claude/worktrees/${p.branch.split("/")[1]}` : null,
    head_sha: (p.number * 7919 + 0xa1b2c3d).toString(16).padStart(8, "4").repeat(5),
    verdict: gated ? "verified" : own ? "unverified" : "no_worktree",
    verdict_detail: gated ? "the `test` gate passed on this exact tree" : "no gate has been recorded",
    bucket: own && !active ? "green" : "active", checks_detail: null,
    review: run && run.converge && run.converge.stop === "ready" ? "APPROVED" : own ? "" : "REVIEW_REQUIRED",
    check_list: demoChecks(checks === "running", p.number) };
}

const categoryId = (repo, name) => `c${DEMO_REPOS[repo].categories.indexOf(name)}`;
const demoPulls = repo => DEMO_REPOS[repo].pulls.map(p => demoPull(repo, p));
const demoTasks = repo => DEMO_REPOS[repo].tasks.map(t => ({
  id: t.id, title: t.title, prompt: t.title, plain: false, model: null, pinned: Boolean(t.pinned), issues: t.issues,
  created_at: AGO(H(30)), started_at: t.stage ? AGO(t.started || H(2)) : null, session: t.stage ? `${repo}-work-${t.id}` : null,
  running: Boolean(t.stage) && t.stage !== "merged", session_unknown: false, category: categoryId(repo, t.category),
}));

// What the board reads about the sessions: the review runs and the task cards.
function demoFlow(repo) {
  const { pulls, tasks, merged = {} } = DEMO_REPOS[repo];
  const pick = (list, key, value) => Object.fromEntries(list.filter(x => x[key]).map(x => [x.id || x.number, value(x)]));
  return {
    workflow: pick(pulls, "run", p => p.run),
    work_folded: pick(tasks, "folded", t => t.folded),
    work_attention: pick(tasks, "plan", t => AGO(t.plan)),
    work_waits: pick(tasks, "plan", () => ({ plan: true })),
    work_cards: pick(tasks, "stage", t => ({ stage: t.stage, branch: t.branch || "", facts: t.says,
      prs: t.pulls.map(number => ({ number, state: merged[number] ? "merged" : "open",
        title: merged[number] || pulls.find(p => p.number === number).title })) })),
    busy: [], pins: [],
  };
}

function demoSettings(repo) {
  const models = [["opus", "Opus 5.6", "claude"], ["sonnet", "Sonnet 5.6", "claude"], ["haiku", "Haiku 5.5", "claude"],
    ["fable", "Fable 5.2", "claude"], ["codex:gpt-6-luna", "GPT-6 Luna", "codex"], ["antigravity:neon", "Gemini 4 Neon", "antigravity"]];
  return { palette: DEMO_REPOS[repo].palette, prompts: "on", coordinator_merge: false,
    models: models.map(([id, label, agent]) => ({ id, label, agent })), work_view: { by: "stage", show: {} },
    categories: DEMO_REPOS[repo].categories.map(name => ({ id: categoryId(repo, name), name, note: "" })) };
}

function demoAccount(id, label, plan, fiveHours, weekly) {
  const limit = (key, name, [used, left]) => ({ id: key, label: name, used_percentage: used, resets_at: DEMO_NOW + left, model: null });
  return { id, label, in_use: `${id}-1`, switched_at: null, accounts: [{
    id: `${id}-1`, email: "you@example.com", plan, state: "ok", expires_at: null, subscribed_at: AGO(D(40)), error: "", checked_at: AGO(M(2)),
    usage: { updated_at: AGO(M(2)), reset_credits: 0, credits_expire_at: null,
      limits: [limit("five_hour", "5 hours", fiveHours), limit("seven_day", "Weekly", weekly)] } }] };
}

const REPORT = {
  at: AGO(M(4)), merge_ready: [412], merge_order: [412, 417, 409],
  needs_you: [{ pr: 417, question: "Merge #412 before #417? The list in #417 reads the cursor that #412 adds, so #417 cannot go first.",
    options: ["Merge #412 first", "Hold both until I have looked"] }],
  notes: {
    412: "Reviewed, gate green, and nothing else touches the search handler. It goes first.",
    417: "Waits on #412 and on your answer about failed pages.",
    409: "Converging, cycle 2 of 5.",
    403: "Its first review is running.",
  },
  summary: "#366 merged\n#412 became ready\n#417 opened from the same task",
};
const REPORT_LOG = [
  { at: AGO(M(4)), kind: "pass", woke: ["#412 converge READY, gate passed"],
    lines: ["#412 is ready: gate passed, head matches its worktree.", "#417 depends on #412, so #412 goes first."] },
  { at: AGO(M(34)), kind: "message", woke: ["Hold #409 until the design review."], lines: ["#409 held until the design review."],
    reply: "**#409 is held.** It stays out of the merge order until you say the design review is done." },
  { at: AGO(H(3)), kind: "start", woke: [], lines: ["#412 converge started."] },
];

// The state of the page for one repository, on top of the app's own fixture so no field is missing.
function demoState(repo, state) {
  const { owner, merged = {} } = DEMO_REPOS[repo];
  const pulls = demoPulls(repo);
  const rocket = repo === "rocket";
  const others = Object.keys(DEMO_REPOS).filter(name => name !== repo);
  Object.assign(state.project, { name: repo, repo: `${owner}/${repo}`, root: `/Users/dev/src/${repo}`,
    sessions: { pr_prefix: `${repo}-pr-`, ask: `${repo}-ask`, coordinator: `${repo}-coordinator` } });
  Object.assign(state.settings, demoSettings(repo), { model: "opus", config_model: null, effort: "high", editor: "zed" });
  state.settings.efforts = Object.fromEntries(["", "fable", "opus", "sonnet", "haiku"].map(id => [id, ["low", "medium", "high", "xhigh", "max"]]));
  state.settings.efforts["codex:gpt-6-luna"] = ["low", "medium", "high", "ultra"];
  Object.assign(state.panels.github, { ok: true, stale: false, error: null, ts: state.now - 12 });
  state.panels.accounts.data.providers = [
    demoAccount("claude", "Claude", "Max 20x", [26, H(2)], [31, D(4)]),
    demoAccount("codex", "Codex", "Pro", [18, H(3)], [44, D(2)]),
    demoAccount("antigravity", "Antigravity", "AI Pro", [12, H(4)], [22, D(5)]),
  ];
  state.pulls = pulls;
  Object.keys(merged).forEach(number => { state.refs[`${owner}/${repo}#${number}`] = "merged"; });
  state.summary = { ready: pulls.filter(p => p.review === "APPROVED").map(p => p.number) };
  state.branch_prs = Object.fromEntries(pulls.map(p => [p.branch, { number: p.number, url: p.url, title: p.title }]));
  state.todos = demoTasks(repo);
  state.coordinated = rocket ? [412, 409, 403] : pulls.filter(p => p.bucket === "green").map(p => p.number);
  state.coordinator.report = rocket ? REPORT : {};
  state.coordinator.merge = state.coordinator.supervisor.merge = false;
  state.coordinator.supervisor.in_scope = state.coordinated.length;
  state.coordinator.supervisor.machine.problems = [];
  state.coordinator_log = rocket ? REPORT_LOG : [];
  state.workflow_api = { ...demoFlow(repo), agent_sessions: Object.fromEntries(Object.keys(DEMO_SESSIONS)
    .filter(session => session.startsWith(`${repo}-`) && session !== DEMO_TERMINAL).map(session => [session, demoAgent(session)])) };
  state.host_boards = Object.entries(DEMO_REPOS).map(([name, r]) => ({ name, root: `/Users/dev/src/${name}`, repo: `${r.owner}/${name}`, running: true }));
  state.host_repos = Object.fromEntries(others.map(name => [name, {
    state: { project: { trunk: "main", repo: `${DEMO_REPOS[name].owner}/${name}`, work_prefix: "/pr " }, settings: demoSettings(name),
      features: {}, pulls: demoPulls(name), todos: demoTasks(name) },
    workflow: demoFlow(name),
  }]));
  demoPullList(state, pulls, viewer(repo));
  if (rocket) demoPullViews(state);
  return state;
}

// The Pull requests tab, with the open ones and how many there are of each kind.
const LABEL_COLOURS = { web: "3b82d0", backend: "4fb3bf", ios: "8b63d9", android: "3fa66b", design: "e0792a" };
function demoPullList(state, pulls, me) {
  const rows = pulls.map(p => ({
    number: p.number, title: p.title, author: p.author, state: "open", draft: false, bot: false, pull: true, url: "#", conflict: false,
    review: p.review || "REVIEW_REQUIRED", asks: p.author !== me, checks: p.checks === "running" ? "pending" : "success",
    labels: p.labels.map(name => ({ name, color: LABEL_COLOURS[name] })), updated: new Date(p.updated_ts * 1000).toISOString(), closed: "",
    comments: p.number === 412 ? 8 : p.number % 7, additions: p.additions, deletions: p.deletions, base: "main", head: p.branch,
    reviewers: p.review === "APPROVED" ? [{ author: "alice", state: "APPROVED", bot: false }] : [],
    check_counts: p.checks === "running" ? { passed: 5, running: 3 } : { passed: 8 },
  })).sort((a, b) => b.updated.localeCompare(a.updated));
  const count = tests => Object.fromEntries(Object.entries(tests).map(([name, test]) => [name, rows.filter(test).length]));
  const each = (names, test) => count(Object.fromEntries(names.map(name => [name, row => test(row, name)])));
  const people = [...new Set(rows.map(r => r.author))];
  const labels = [...new Map(rows.flatMap(r => r.labels).map(label => [label.name, label])).values()];
  const latest = Math.max(...rows.map(r => r.number));
  state.review_pulls = pulls.filter(p => p.author !== me);
  state.pull_list = () => ({ ok: true, total: rows.length, page: 1, pages: 1, results: rows });
  state.pull_counts = () => ({ ok: true, viewer: me, people: people.map(value => ({ value, bot: false })), labels, avatars: {}, counts: {
    state: { open: rows.length, merged: Math.round(latest * 0.6), closed: Math.round(latest * 0.04) },
    review: count({ asks_you: r => r.asks, required: r => r.review === "REVIEW_REQUIRED", changes: () => false, approved: r => r.review === "APPROVED" }),
    checks: count({ passed: r => r.checks === "success", failed: () => false, running: r => r.checks === "pending" }),
    author: { ...each(people, (r, name) => r.author === name), ...count({ "@me": r => r.author === me, "-@me": r => r.author !== me }) },
    label: each(labels.map(label => label.name), (r, name) => r.labels.some(label => label.name === name)), draft: {},
  } });
}

// The tabs of #412, the one pull request the website opens.
function demoPullViews(state) {
  const talk = state.pr_conversation[412];
  talk.description.body = `A large account waited ten seconds for its first search result, because the API built the whole list before it answered.

## Change

- \`GET /search\` takes a \`cursor\` and a \`limit\`, 50 by default and 200 at most.
- The response carries \`next_cursor\` until the last page.

## What to test

1. Search for \`a\`, expect 50 results and a \`next_cursor\`.
2. Follow the cursor to the end, expect no repeats.

Closes #398`;
  talk.timeline = talk.timeline
    .filter(e => !["C1", "C2"].includes(e.id) && !["closed", "reopened", "draft", "ready"].includes(e.kind))
    .map(e => (e.kind === "comment" && e.author === "dev"
      ? { ...e, body: "Thanks. The clamp is in. #417 reads the cursor on the page side, and #371 already does the same for exports." } : e));
  const test = `use rocket_api::{search, Index, SearchQuery};

#[test]
fn pages_cover_every_hit_once() {
    let index = Index::with_hits(430);
    let mut seen = Vec::new();
    let mut cursor = None;
    loop {
        let page = search(&index, &SearchQuery { q: "rail".into(), cursor, limit: None });
        seen.extend(page.hits.iter().map(|hit| hit.id()));
        cursor = page.next_cursor;
        if cursor.is_none() {
            break;
        }
    }
    seen.dedup();
    assert_eq!(seen.len(), 430);
}`.split("\n");
  const changed = state.pr_files[412];
  changed.files = changed.files.filter(f => /^(src|docs)/.test(f.path)).concat({
    path: "src/api/mod.rs", status: "modified", additions: 1, deletions: 0,
    patch: "@@ -1,5 +1,6 @@\n //! The HTTP API.\n \n+pub mod cursor;\n pub mod export;\n pub mod health;\n pub mod limits;\n",
  }, {
    path: "tests/api/search_pages.rs", status: "added", additions: test.length, deletions: 0,
    patch: `@@ -0,0 +1,${test.length} @@\n${test.map(line => `+${line}\n`).join("")}`,
  });
  changed.files.forEach(f => {
    f.viewed = f.path === "docs/api.md";
    f.patch = f.patch.replaceAll("Page", "SearchReply");
  });
  state.pr_commits[412] = state.pr_commits[412].filter(c => !c.merge);
}

const DEMO_TERMINAL = new URLSearchParams(location.search).get("terminal");
const demoAgent = session => {
  const { agent, model, effort, mode } = DEMO_SESSIONS[session];
  return { view: "agent", agent, model, effort, mode };
};

HOSTED.name = new URLSearchParams(location.search).get("repo") || "rocket";
setTheme(undefined, DEMO_REPOS[HOSTED.name].palette);
document.head.insertAdjacentHTML("beforeend",
  "<style>#pv-agent, #chrome { display: none !important }</style>");

// `boot.js` loads the fixture and then builds the page's state from it. This runs in between.
document.addEventListener("load", event => {
  if (!(event.target.src || "").endsWith("/fixture.js")) return;
  const fixture = makeFixture;
  makeFixture = () => demoState(HOSTED.name, fixture(false));
  makeBacklogFixture = () => ({ sent: [], held: false, sends_at: null, items: shownSession() === "rocket-work-s1" ? [
    { id: "b1", prompt: "Once #417 is merged, write a short note for the changelog.", created_at: AGO(M(15)) },
    { id: "b2", prompt: "Check whether the export endpoint has the same problem.", created_at: AGO(M(13)) },
  ] : [] });
  const fixtureAsk = askFixture;
  askFixture = (action, request) => {
    if (!ASK_SEQUENCE) CHAT.forEach(turns => turns.reduce((session, [question, answer]) => askFixtureSend(session, question, "sonnet", answer), ""));
    return fixtureAsk(action, request);
  };
}, true);

const appConnection = connection;
connection = (ok, message, tone) => appConnection(ok, "live", tone);

// Sessions come from `sessions.js`, in either view.
const appMountTerminal = mountTerminal;
mountTerminal = session => {
  if (session !== DEMO_TERMINAL) { appMountTerminal(session); return; }
  closeTerminal();
  TERM_SESSION = session;
  labelViewSwitch();
  el("pv-term").innerHTML = demoTerminal(session);
};
const appAgentFollow = agentFollow;
agentFollow = view => {
  if (view && DEMO_SESSIONS[view.session] && !view.events.length) agentEvents(demoEvents(view.session)); else appAgentFollow(view);
};
const appLabelViewSwitch = labelViewSwitch;
labelViewSwitch = () => {
  appLabelViewSwitch();
  const button = el("pv-switch");
  const terminal = shownSession() === DEMO_TERMINAL;
  if (!button || !DEMO_SESSIONS[shownSession()]) return;
  button.hidden = false;
  button.textContent = terminal ? "Agent" : "Terminal";
  el("pv-current").textContent = terminal ? "Terminal" : "Agent";
};
window.fetch = async url => {
  if (/artifact\?/.test(url)) return new Response(DEMO_REPORT, { headers: { "Content-Length": DEMO_REPORT.length } });
  const number = /sessions\?pr=(\d+)/.exec(url);
  const session = number && `${HOSTED.name}-pr-${number[1]}-converge`;
  const sessions = DEMO_SESSIONS[session] ? [{ name: session, kind: "converge", touched: 1, ...demoAgent(session) }] : [];
  return new Response(JSON.stringify({ ok: true, resumable: {}, sessions }));
};
