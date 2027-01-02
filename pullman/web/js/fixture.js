"use strict";

// ---------------------------------------------------------------------------
// The bundled fixture, for styling and screenshots without a live board.
// ---------------------------------------------------------------------------
function makeFixture(calm) {
  const NOW = Date.parse("2026-07-26T14:32:10+10:00") / 1000;
  const ago = s => NOW - s;
  const m = n => n * 60, h = n => n * 3600, d = n => n * 86400;
  const wt = p => `/Users/dev/repo/.claude/worktrees/${p}`;
  // A changed picture, drawn here since the demo has no server to read one from.
  const drawing = (path, size, stroke) => ({ path, blob: `${path} ${stroke}`, size, url: `data:image/svg+xml,${encodeURIComponent(
    `<svg xmlns="http://www.w3.org/2000/svg" width="520" height="320" viewBox="0 0 52 32" fill="none" stroke="${stroke}" stroke-linecap="round"><circle cx="24" cy="14" r="8"/><path d="M30 20l7 7M21 14h6"/></svg>`)}` });

  const project = {
    name: "rocket", root: "/Users/dev/repo", config: "/Users/dev/repo/.pullman.toml",
    repo: "mintkite/rocket", can_write: true, trunk: "main", trunk_patterns: [],
    accent: { day: null, night: null },
    theme: { day: {}, night: {} },
    sessions: { pr_prefix: "rocket-pr-", ask: "rocket-ask", coordinator: "rocket-coordinator" },
    actions: {
      converge: "/converge {pr}", rebase: "/rebase {base}", merge: "/merge {pr}",
      audit: "/pr-audit {pr}",
    },
    buttons: [{ id: "audit", label: "PR Audit", hint: "Read-only audit of the pull request" }],
    work_prefix: "/pr ", gate_run: "make gate",
  };
  // Every feature is on unless `?features=a,b` names a subset.
  const ALL_FEATURES = ["github", "worktrees", "lanes", "leases", "processes", "providers", "appruns",
    "app_run", "app_pair", "accounts", "trunk_red", "coordinator", "gate", "gate_verdicts", "work_prefix", "machine",
    "to_review", "converge", "rebase", "merge"];
  const only = qs("features");
  const wanted = only === null ? ALL_FEATURES : only.split(",").filter(Boolean);
  const features = Object.fromEntries(ALL_FEATURES.map(f => [f, wanted.includes(f)]));
  // A panel whose feature is off is reported absent, as the server reports it.
  const PANEL_FEATURE = {
    lanes: "lanes", lanes_extra: "lanes", history: "lanes", pools: "leases", processes: "processes",
    worktrees: "worktrees", github: "github", accounts: "accounts", appruns: "appruns", trunk_red: "trunk_red",
    review: "to_review",
  };
  // `?verdict=checks` or `?verdict=none` swaps the local gate verdict source.
  const verdict = qs("verdict") || "artifacts";
  features.check_verdicts = verdict === "checks";
  if (verdict !== "artifacts") features.gate_verdicts = false;
  // A check list shaped like the server's, built from the verdict word each pull carries.
  const JOBS = ["Format", "Clippy", "Documentation", "MSRV", "Ubuntu / unit", "Ubuntu / integration",
    "macOS / unit", "macOS / integration", "Windows / unit", "Coverage", "Security audit", "pre-commit"];
  const checkList = p => {
    if (p.check_list || p.checks === "none") return p.check_list || [];
    const failing = p.checks === "failed" ? (p.checks_failing || []) : [];
    const names = JOBS.concat(failing.filter(n => !JOBS.includes(n)));
    const at = ago(m(40));
    return names.map((name, i) => {
      const state = failing.includes(name) ? "failed"
        : p.checks !== "running" || i < 5 ? (i === 10 ? "skipped" : "passed")
        : i < 7 ? "running" : "queued";
      const done = state === "passed" || state === "failed";
      return { name, workflow: name === "pre-commit" ? "Pre-commit" : "CI", state,
        started: state === "queued" || state === "skipped" ? null : at + i * 9,
        completed: done ? at + i * 9 + 60 + i * 47 : null, url: state === "queued" ? null : "#",
        run: p.number * 10 + (name === "pre-commit" ? 1 : 0), rerun: state === "failed" ? p.number * 100 + i : null };
    });
  };
  /* What a host's `/host/api/machine` would answer, with `?hosted=1`: the board's panels with
     what only a host reads. */
  const hostMachine = panels => {
    const { lanes, lanes_extra, history, pools, processes } = panels;
    const lane = p => [p.data.name || p.title, { dir: p.data.dir, lanes: p.data.total, max: p.data.total, min: 2,
      agents: p.data.total - p.data.reserve, others: [] }];
    const at = n => ago((60 - n) * 10), wave = n => Math.sin(n / 3) * 3 + Math.sin(n / 1.3) * 2;
    // The queue the demo can put in order. A build with an older script does not read the order.
    const ordered = { ...lanes, data: { ...lanes.data, next: calm ? [] : [wt("settings-page"), wt("invoice-export-pt2")],
      waiters: lanes.data.waiters.map(w => ({ ...w, picks: w.format_version > 1 })) } };
    return { stop: true, lanes: Object.fromEntries([lanes, ...lanes_extra.data].map(lane)),
      panels: { lanes: ordered, lanes_extra, history, pools, processes: { ...processes, data: { ...processes.data,
        unslotted: processes.data.unslotted.map(h => ({ ...h, started: ago(h.age_seconds) })),
        memory: { total_mb: 32768, used_mb: calm ? 14900 : 31700, swap_mb: calm ? 0 : 18900 },
        cpu_split: calm ? { builds: 180, outside: 63, agents: 96, other: 210 } : { builds: 408, outside: 392, agents: 120, other: 260 },
        vitals: Array.from({ length: 61 }, (_, n) => ({ ts: at(n),
          cpu: Math.min(100, (calm ? 42 : 70 + Math.min(26, n)) + wave(n)), swap_mb: calm ? 0 : Math.round(9000 + n * 165 + wave(n) * 40) })),
      } } } };
  };
  const configured = snap => {
    snap.pulls = snap.pulls.map(p => Object.assign({}, p, { check_list: checkList(p) }));
    if (verdict !== "artifacts") judgeByGitHub(snap, verdict);
    for (const [name, f] of Object.entries(PANEL_FEATURE)) {
      if (!features[f] && snap.panels[name]) snap.panels[name] = { name, title: name, present: false, reason: null };
    }
    if (!features.coordinator) delete snap.coordinator;
    snap.coordinated = features.coordinator
      ? snap.pulls.filter(p => (!p.state || p.state === "OPEN") && !p.draft && p.worktree && p.bucket !== "stale")
        .map(p => p.number) : [];
    if (!features.appruns) { snap.appRunLanes = []; snap.devices = {}; }
    if (!features.to_review) snap.review_pulls = [];
    if (!features.providers) for (const key of Object.keys(snap.panels)) if (key.startsWith("exec:")) delete snap.panels[key];
    if (!features.lanes) snap.capabilities = {};
    // A configured button is no feature, so only the full fixture keeps it.
    if (only !== null) project.buttons = [];
    const buttonIds = project.buttons.map(b => b.id);
    for (const key of Object.keys(project.actions))
      if (!features[key] && !buttonIds.includes(key)) delete project.actions[key];
    if (!features.work_prefix) project.work_prefix = null;
    if (!features.gate) project.gate_run = null;
    // A board judged by its checks has a self-review step of its own.
    project.steps = [];
    if (verdict === "checks") {
      project.buttons = project.buttons.concat([{ id: "selfreview", label: "Ready + self-reviewed", hint: "",
        run: "gh pr ready {pr} && gh pr comment {pr} --body \"/self-reviewed {head}\"", when: "draft",
        confirm: "Mark #{pr} ready and post /self-reviewed for {head}?" },
      { id: "selfreviewed", label: "Self-reviewed", hint: "", run: "gh pr comment {pr} --body \"/self-reviewed {head}\"",
        when: "waiting", confirm: "Post /self-reviewed for {head} on #{pr}?" }]);
      project.steps = [{ name: "Self-review", check: "Author checklist", waiting_label: "waiting-self-review",
        done_label: "ready-for-human", in_verdict: false, buttons: ["selfreview", "selfreviewed"] }];
      project.viewer = "dev";
      const hygiene = { 412: ["passed", "ready-for-human"], 409: ["pending", "waiting-self-review"],
        403: ["pending", "waiting-self-review"], 407: ["pending", null] };
      snap.pulls = snap.pulls.map(p => {
        const h = hygiene[p.number];
        if (!h) return p;
        const waits = h[1] === "waiting-self-review" && !p.draft;
        return Object.assign({}, p, { step_checks: { "Author checklist": h[0] },
          labels: (p.labels || []).concat(h[1] || []), draft: p.number === 407 ? true : p.draft },
        waits ? { waiting_steps: ["Self-review"] } : {},
        waits && p.verdict === "checks_passed" && p.review !== "CHANGES_REQUESTED" ? { verdict: "checks_waiting",
          verdict_detail: "every check passed on the head commit, and it waits on its author for Self-review" } : {});
      });
      const waiting = new Set(snap.pulls.filter(p => p.verdict === "checks_waiting").map(p => p.number));
      snap.summary.ready = snap.summary.ready.filter(n => !waiting.has(n));
    }
    if (snap.panels.lanes.data && snap.panels.processes.data) snap.host_machine = hostMachine(snap.panels);
    return snap;
  };
  // A task card as `todos.load` returns it, with the snapshot's session stamps.
  const work = (id, title, extra = {}) => Object.assign({
    id, prompt: title, title, plain: false, model: null, pinned: false, created_at: ago(h(30)),
    started_at: null, session: extra.started_at ? `rocket-work-${id}` : null,
    running: false, session_unknown: false,
  }, extra);
  const extras = () => ({
    features,
    // Other people's pull requests that `[review] command` says wait on the reader.
    review_pulls: [
      { number: 431, title: "fix(sync): retry a stalled header download", branch: "fix/header-retry", base: "main",
        url: "#", draft: false, author: "alice", updated_ts: ago(h(2)), additions: 96, deletions: 14,
        labels: ["ready-for-human"], mergeable: "MERGEABLE", behind_trunk: 2, worktree: null,
        verdict: "no_worktree", verdict_detail: "there is no local worktree on this branch, so its gate state is unknown",
        bucket: "green", checks: "passed", review: "REVIEW_REQUIRED" },
      { number: 427, title: "feat(wallet): label every address it hands out", branch: "feat/address-labels", base: "main",
        url: "#", draft: false, author: "bob", updated_ts: ago(d(1)), additions: 410, deletions: 52,
        labels: [], mergeable: "MERGEABLE", behind_trunk: 9, worktree: null,
        verdict: "no_worktree", verdict_detail: "there is no local worktree on this branch, so its gate state is unknown",
        bucket: "green", checks: "passed", review: "REVIEW_REQUIRED" },
    ],
    // What `/api/devices` would answer, since the demo has no server.
    appRunLanes: [
      { id: "web", label: "Browser", platform: "web", pr_labels: ["web"], default: true, pair: false,
        preferred: null, empty_log_note: "The page has not logged anything yet." },
      { id: "phone", label: "Phone", platform: "android", pr_labels: ["android"], default: false, pair: true,
        preferred: null, empty_log_note: null },
    ],
    devices: {
      web: [
        { id: "chrome", name: "Chrome", platform: "web", state: "available", virtual: false },
        { id: "safari", name: "Safari", platform: "web", state: "available", virtual: false },
      ],
      phone: [
        { id: "TESTSERIAL01", name: "Test Phone (TESTSERIAL01)", platform: "android", state: "available", virtual: false },
        { id: "avd-Test_Device", name: "Test_Device · emulator", platform: "android", state: "available", virtual: true },
      ],
    },
    skills: {
      claude: [
        { name: "pr", description: "Plan, implement, push, open the PR, then hand it to the board for review.", kind: "skill" },
        { name: "converge", description: "Review and fix a branch until it is ready to merge.", kind: "skill" },
        { name: "plan", description: "Plan a change through a short interview, then file it as an issue.", kind: "skill" },
        { name: "issue-audit", description: "Audit every open issue against the code.", kind: "skill" },
        { name: "review", description: "Review a pull request.", kind: "command" },
      ],
    },
    settings: {
      configuration: FIXTURE ? Object.keys(FIXTURE_FIELDS) : [],
      model: "opus", default_model_label: "Claude default", config_model: "sonnet",
      models: ["Fable 5.2", "Opus 5.5", "Sonnet 5.5", "Haiku 5.5"].map(label =>
        ({ id: label.split(" ")[0].toLowerCase(), label, agent: "claude" })),
      effort: "high", efforts: {
        ...Object.fromEntries(["", "fable", "opus", "sonnet", "haiku"].map(id => [id, ["low", "medium", "high", "xhigh", "max"]])),
        "codex:gpt-5.5-codex": ["low", "medium", "high", "ultra"], "codex:gpt-5.5": ["low", "medium", "high"], "codex:gpt-5.5-mini": ["low", "medium"],
      },
      effort_defaults: { "": "medium", fable: "high", opus: "medium", sonnet: "medium", haiku: "medium",
        "codex:gpt-5.5-codex": "medium", "codex:gpt-5.5": "medium", "codex:gpt-5.5-mini": "low" },
      prompts: "off", permission_mode: "bypassPermissions", config_permission_mode: null,
      editor: "zed", editors: [{ id: "zed", label: "Zed" }, { id: "default", label: "System default" }],
      ...(features.lanes ? { lanes: 4, lanes_max: 6, lanes_min: 2, lanes_agents: 3 } : {}),
      personal: { all: {}, repo: {} }, coordinator_model: "sonnet",
      mode: "system", palette: "pullman", keys: {}, session_view: "agent", filing: "on", coordinator_merge: true,
      // Only a host makes the settings shared, and says where each came from.
      ...(HOSTED ? { shared: ["mode", "keys", "editor", "model", "effort", "session_view"], moved: {
        model: { from: "rocket", others: { shop: "haiku" } },
        mode: { from: null, others: { cursors: "night" } } } } : {}),
      categories: [{ id: "a1b2c3", name: "Billing", note: "Invoices and payments" }, { id: "b2c3d4", name: "Public API", note: "" },
        { id: "c3d4e5", name: "Docs", note: "" }, { id: "d4e5f6", name: "Desktop", note: "" }],
    },
    coordinator: {
      supervisor: { state: "resting", passed_at: ago(m(4)), heartbeat_at: ago(-m(56)), in_scope: 4,
        left_alone: { draft: 1, dormant: 1 }, machine: { problems: calm ? [] : [{ key: "pressure:warning", text: "memory pressure is warning" }] } },
      merge: true,
      report: calm ? {} : {
        at: ago(m(4)), merge_ready: [412], merge_order: [412],
        needs_you: [
          { pr: 415, question: "Rebase #415 onto #412 before its review? Both change the search handler, so reviewing it first means a second review after the rebase.",
            options: ["Rebase it first", "Review it as it is"] },
          { pr: 427, question: "What should #427 do with the two points its review left open? One asks for smaller batches, which would drop a whole batch when one label in it is already known. The other is a gap #398 already tracks.",
            options: ["Keep the design, leave the gap to #398", "Fix both here", "Make the batches smaller only"] },
          { pr: null, question: "Memory is tight. What may I clear? Swap is at 6.6 of 8 GB, and two idle build daemons hold 4.2 GB of it.",
            options: ["Stop the two build daemons", "Leave it"] },
        ],
        notes: { 412: "Reviewed, gate green, and shares no file with the rest, so it goes first.",
          431: "Converging, cycle 2 of 5.", 409: "Held until the design review, as you asked.", 403: "Its gate is running.",
          405: "Its session is fixing the last review round.", 401: "Waits on #403, which changes the same table." },
        summary: "#371 merged\n#412 became ready\n#431 began cycle 2",
      },
    },
    coordinator_log: calm ? [] : [
      { at: ago(m(4)), kind: "pass", woke: ["#412 @a1b2c3d4e converge READY, gate passed"],
        lines: ["#412 merge-ready: gate passed, head matches its worktree.", "#415 overlaps #412 in the search handler: asked whether to rebase it first."] },
      { at: ago(m(34)), kind: "message", woke: ["Hold #409 until the design review."], lines: ["#409 held until the design review, recorded as a ruling."],
        reply: "**#409 is held.** It stays out of the merge order until you say the design review is done.\n\n- I kept that as a standing ruling, so later passes leave it alone.\n- #412 moves up to first." },
      { at: ago(h(1)), kind: "heartbeat", woke: [], lines: [] },
      { at: ago(h(2)), kind: "heartbeat", woke: [], lines: [] },
      { at: ago(h(3)), kind: "start", woke: [], lines: ["#431 converge started.", "#412 converge started."] },
    ],
  });
  const extraPanels = () => ({
    review: panelOf("review", "to review", {
      why: { 431: "approved by kestrel-review, self-reviewed", 427: "approved by kestrel-review, self-reviewed at its head" },
      missing: [], loading: false,
    }, { ttl: 300 }),
    appruns: panelOf("appruns", "app runs", { runs: [
      { platform: "web", pr: 412, branch: "feat/api-search-pagination", sha: "a1b2c3d", phase: "done",
        step: "running", live: false, since: ago(m(9)), notes: [], history: [], log: ["build ok", "serving on :8080"] },
      { platform: "phone", pr: null, branch: null, sha: null, phase: "idle",
        step: "", live: false, since: null, notes: [], history: [], log: [] },
    ] }),
    // A `[[providers]]` entry: any command printing the provider panel shape.
    "exec:nightly": panelOf("exec:nightly", "Nightly checks", { command: ["bash", "scripts/nightly.sh", "--json"], view: {
      title: null, status: calm ? "green" : "red", tone: calm ? "ok" : "bad",
      summary: calm ? "Idle until tonight's run." : "Running the browser suite at 9f8e7d6c5b.",
      rows: [
        { label: "unit", value: "green", tone: "ok", detail: "at 9f8e7d6c5b", at: ago(h(7)) },
        { label: "browser", value: calm ? "green" : "red", tone: calm ? "ok" : "bad",
          detail: calm ? "at 9f8e7d6c5b" : "at 9f8e7d6c5b · checkout.spec timed out", at: ago(h(7)) },
      ],
      link: { url: "https://ci.example.com/mintkite/rocket/nightly", label: "Open the nightly run" },
    } }),
    trunk_red: panelOf("trunk_red", "main red", {
      trunk: "main", lead_enabled: true, supervisor: { lead: "working" },
      // The calm board has trunk green, so its chip draws nothing.
      claims: calm ? [] : [{ id: "web-unit", status: "confirmed", owner_alive: true, fix_pr: 418 }],
    }),
  });
  const panelOf = (name, title, data, extra) => Object.assign(
    { name, title, present: true, ok: true, ts: ago(3), stale: false, error: null, reason: null, ttl: 15, data },
    extra || {});
  // What the server derives when GitHub decides the verdict.
  const CHECK_DETAIL = {
    passed: "every check passed on the head commit",
    running: "a check is still running, or has not reported, on the head commit",
    none: "GitHub reports no checks on the head commit, so nothing has verified it",
  };
  const judgeByGitHub = (snap, mode) => {
    snap.pulls = snap.pulls.map(p => {
      const onAuthor = p.review === "CHANGES_REQUESTED";
      const v = mode === "checks" ? `checks_${p.checks}` : "none";
      const detail = mode !== "checks"
        ? "this board has no verdict source, so only the review state counts"
        : p.checks === "failed" ? `failing on the head commit: ${(p.checks_failing || []).join(", ")}`
        : CHECK_DETAIL[p.checks];
      const bucket = v === "checks_passed" && !onAuthor ? "green"
        : p.bucket === "stale" ? "stale"
        : v === "none" && !p.draft && !onAuthor ? "green" : "active";
      return Object.assign({}, p, { verdict: v, verdict_detail: detail, bucket });
    });
    const ready = snap.pulls.filter(p => p.bucket === "green" && !p.draft && p.base === project.trunk
      && p.mergeable === "MERGEABLE" && p.review !== "REVIEW_REQUIRED").map(p => p.number);
    snap.summary.ready = ready;
    Object.assign(snap.panels.github.data, { verdict: mode, required_checks: [] });
  };

  if (calm) {
    const lanes = {
      dir: "/tmp/build-slots", exists: true, total: 4, reserve: 1,
      long_hold_seconds: 1800,
      slots: [
        { n: 1, occupied: true, pid: 41220, since: ago(m(2) + 5), label: "cargo-test", worktree: wt("search-pagination"),
          branch: "feat/api-search-pagination", alive: true, reserved: false, malformed: null },
        { n: 2, occupied: false, pid: null, since: null, label: null, worktree: null, branch: null, alive: null, reserved: false, malformed: null },
        { n: 3, occupied: false, pid: null, since: null, label: null, worktree: null, branch: null, alive: null, reserved: false, malformed: null },
        { n: 4, occupied: false, pid: null, since: null, label: null, worktree: null, branch: null, alive: null, reserved: true, malformed: null },
      ],
      waiters: [],
      control: { reprioritize: true, path: "scripts/build-slot.sh" },
    };
    const worktrees = [
      { path: wt("search-pagination"), name: "search-pagination", head: "a1", branch: "feat/api-search-pagination",
        detached: false, ahead: 2, behind: 0, dirty: false, tree_hash: "aa", gates: [],
        verdict: "verified", verdict_detail: "the `test` gate passed on this exact tree" },
      { path: wt("sidebar-width"), name: "sidebar-width", head: "b2", branch: "fix/ui-sidebar-width",
        detached: false, ahead: 3, behind: 1, dirty: false, tree_hash: "bb", gates: [],
        verdict: "verified", verdict_detail: "the `test` gate passed on this exact tree" },
    ];
    const pulls = [
      { number: 412, title: "feat(api): paginate the search endpoint", branch: "feat/api-search-pagination", base: "main",
        url: "#", draft: false, updated_ts: ago(h(3)), additions: 212, deletions: 48, labels: ["backend"],
        mergeable: "MERGEABLE", behind_trunk: 0, worktree: wt("search-pagination"), verdict: "verified",
        verdict_detail: "the `test` gate passed on this exact tree", bucket: "green", checks: "passed" },
      { number: 409, title: "fix(ui): keep the sidebar width on reload", branch: "fix/ui-sidebar-width", base: "main",
        url: "#", draft: false, updated_ts: ago(h(9)), additions: 640, deletions: 121, labels: ["web", "backend"],
        mergeable: "MERGEABLE", behind_trunk: 1, worktree: wt("sidebar-width"), verdict: "verified",
        verdict_detail: "the `test` gate passed on this exact tree", bucket: "green", checks: "passed" },
      { number: 415, title: "feat(web): invoice export — part 2, CSV rows", branch: "feat/web-invoice-export", base: "main",
        url: "#", draft: false, updated_ts: ago(m(40)), additions: 770, deletions: 33, labels: ["web"],
        mergeable: "MERGEABLE", behind_trunk: 0, worktree: null, verdict: "no_worktree",
        verdict_detail: "there is no local worktree on this branch, so its gate state is unknown",
        bucket: "active", checks: "running" },
    ];
    // The quiet repository answers the page's other reads as the busy one does.
    const { host_boards, host_repos, issues, issue_options, issue_details, pull_list, pull_counts, pr_detail, pr_conversation, pr_files,
      pr_commits, pr_commit, people, refs, ref_cards } = makeFixture(false);
    const snap = {
      now: NOW, project,
      capabilities: {
      reprioritize: lanes.control,
      // The control script cannot name the analyzer pool, so it gets no buttons.
      queues: [
        { name: "build lanes", control: lanes.control },
        { name: "analyzer lanes", control: {
          reprioritize: false,
          reason: "this pool is not the control script's default and the board has not been told how to name it (`control_pool`)",
        } },
      ],
    },
      panels: {
        lanes: panelOf("lanes", "build lanes", lanes, { ttl: 1 }),
        lanes_extra: {
          name: "lanes_extra", title: "other lane pools", present: true, ok: true, ts: ago(3),
          stale: false, error: null, data: [
            panelOf("pool:lanes:analyzer lanes", "analyzer lanes", {
              dir: "/tmp/build-slots-analyzer", exists: true, total: 2, reserve: 0,
              long_hold_seconds: 180, name: "analyzer lanes",
              slots: [
                { n: 1, occupied: false, pid: null, since: null, label: null, worktree: null,
                  branch: null, alive: null, reserved: false, malformed: null },
                { n: 2, occupied: false, pid: null, since: null, label: null, worktree: null,
                  branch: null, alive: null, reserved: false, malformed: null },
              ],
              waiters: [],
              control: { reprioritize: false, reason: "`control_pool` is not set for this pool" },
              typical: {},
            }, { ttl: 1 }),
          ],
        },
        history: panelOf("history", "lane history", {
          path: "/tmp/build-slots/history.log", exists: true, events_read: 220, samples: 8,
          typical: { "cargo-test": { median: m(6), low: m(4), high: m(11), count: 8, broad: false } },
        }),
        processes: panelOf("processes", "outside the lanes", {
          lanes_known: true, heavy: [], heavy_count: 6, load: [18.4, 16.0, 14.2],
          cores: 12, load_per_core: 1.53, cpu_busy: 46.2, pressure: "normal",
          level: "informational", level_reason: "Machine healthy: load 18 on 12 cores, memory normal.", condition: "calm",
          alert_unslotted: 3,
          lane_activity: {
            "build lanes": {
              "1": {
                found: true, processes: 4, cpu_percent: 180.0, cpu_seconds: 96.0,
                idle_pid: null, idle_name: null, idle_depth: 0, idle_command: null, wedged: false,
              },
            },
            "analyzer lanes": {},
          },
          unslotted: [
            { pid: 5012, ppid: 1, name: "cargo", command: "cargo check -p rocket-core",
              cpu: 41.0, rss_mb: 210, own_cpu: 3.0, processes: 3, slotted: false, slot: null,
              worktree: "rate-limit-headers", matched: "cargo",
              activity: "active", age_seconds: m(2) },
            { pid: 7767, ppid: 1, name: "rustc", command: "rustc --crate-name rocket_core",
              cpu: 22.0, rss_mb: 96, own_cpu: 22.0, processes: 1, slotted: false, slot: null,
              worktree: "query-perf", matched: "rustc",
              activity: "active", age_seconds: m(1) },
            { pid: 8120, ppid: 1, name: "node",
              command: "node ... node_modules/.bin/vite --port 5173",
              cpu: 0.6, rss_mb: 640, own_cpu: 0.6, processes: 1, slotted: false, slot: null,
              worktree: null, matched: "node vite",
              activity: "daemon", age_seconds: h(6) },
            { pid: 8140, ppid: 1, name: "node",
              command: "node ... node_modules/typescript/lib/tsserver.js",
              cpu: 0.2, rss_mb: 412, own_cpu: 0.2, processes: 1, slotted: false, slot: null,
              worktree: null, matched: "node tsserver",
              activity: "daemon", age_seconds: h(6) },
            { pid: 8199, ppid: 1, name: "rustc", command: "rustc --crate-name rocket_api",
              cpu: 0.0, rss_mb: 382, own_cpu: 0.0, processes: 1, slotted: false, slot: null,
              worktree: "health-check", matched: "rustc",
              activity: "remnant", age_seconds: h(1) + m(12) },
          ],
          interactive: [
            { kind: "terminal", label: "Your build from the terminal", pid: 44810, cpu: 190.0, rss_mb: 1240,
              processes: 3, pids: [44810], command: "cargo test --workspace (from the user's shell)" },
          ],
          interactive_unshown: 0,
          unslotted_count: 5,
          unslotted_cpu: 63.8, unslotted_rss_mb: 1740,
          active_count: 2, active_cpu: 63, active_rss_mb: 306,
          daemon_count: 2, daemon_rss_mb: 1052,
          remnant_count: 1,
          slotted_count: 1, patterns: [],
        }, { ttl: 10 }),
        pools: {
          name: "pools", title: "device pools", present: true, ok: true, ts: ago(2), stale: false, error: null, data: [
            panelOf("pool:browsers", "browsers", {
              dir: "/tmp/browser-pool", exists: true, key: "id", fields: ["pid", "epoch", "worktree"],
              leases: [{ key: "B41C9E02-0000-4E4E-9C2A-3D9B21C0FF11", owner: 41220, since: ago(m(2)),
                alive: true, extra: { worktree: wt("search-pagination") }, malformed: null }],
            }, { ttl: 1 }),
            panelOf("pool:databases", "databases", {
              dir: "/tmp/db-pool", exists: true, key: "slot", fields: ["pid", "epoch"], leases: [],
            }, { ttl: 1 }),
          ],
        },
        worktrees: panelOf("worktrees", "worktrees & gate state", {
          count: 2, gates: ["test", "lint"], gate_dir: ".gate-runs", fetch_age: m(11),
          trunk_ref: "origin/main", ahead_behind_error: null, cleanliness_pending: 0,
        }),
        github: panelOf("github", "merge queue", {
          repo: "mintkite/rocket", trunk: "main", count: 3, loading: false, stale_days: 30, behind_warn: 25,
        }, { ttl: 120, ts: ago(20) }),
      },
      summary: { ready: [412, 409] },
      worktrees, pulls,
      branch_prs: Object.fromEntries(pulls.filter(p => p.branch).map(p => [p.branch, { number: p.number, url: p.url, title: p.title }])),
      todos: [],
      host_boards, issues, issue_options, issue_details, pull_list, pull_counts, pr_detail, pr_conversation, pr_files, pr_commits, pr_commit,
      people, refs, ref_cards,
      // The other repositories' tasks and pull requests ask questions, so the quiet demo leaves them out.
      host_repos: Object.fromEntries(Object.entries(host_repos).map(([name, { state }]) =>
        [name, { state: { ...state, todos: [], pulls: [] }, workflow: {} }])),
    };
    return configured(Object.assign(snap, extras(), { panels: Object.assign(snap.panels, extraPanels()) }));
  }

  const lanes = {
    dir: "/tmp/build-slots", exists: true, total: 4, reserve: 1,
    long_hold_seconds: 1800,
    slots: [
      // A long label, to exercise a row that overflows one line.
      { n: 1, occupied: true, pid: 38104, since: ago(m(14) + 22),
        label: "vite build and vitest run --coverage --reporter=dot", worktree: wt("invoice-export-pt2"),
        branch: "feat/web-invoice-export", alive: true, reserved: false, malformed: null },
      { n: 2, occupied: true, pid: 39880, since: ago(m(41) + 30), label: "cargo-release", worktree: wt("search-pagination"),
        branch: "feat/api-search-pagination", alive: true, reserved: false, malformed: null },
      { n: 3, occupied: true, pid: 31022, since: ago(m(41) + 5), label: "cargo-release", worktree: wt("tenant-accounts"),
        branch: "feat/tenant-accounts", alive: false, reserved: false, malformed: null },
      { n: 4, occupied: false, pid: null, since: null, label: null, worktree: null, branch: null, alive: null, reserved: true, malformed: null },
    ],
    waiters: [
      { pid: 40218, arrival: ago(m(12) + 40), label: "make check", priority: "high", worktree: wt("sidebar-width"),
        branch: "fix/ui-sidebar-width", cap: 3, alive: true, format_version: 2, rank: 1, malformed: null },
      { pid: 40301, arrival: ago(m(6) + 12), label: "eslint", priority: "normal", worktree: wt("settings-page"),
        branch: "feat/web-settings-page", cap: 3, alive: true, format_version: 2, rank: 2, malformed: null },
      { pid: 40355, arrival: ago(m(1) + 55), label: "web-build", priority: "normal", worktree: wt("ci-cache-keys"),
        branch: "fix/ci-cache-keys", cap: 3, alive: true, format_version: 1, rank: 3, malformed: null,
        cap_note: "sees only 3 of 4 lanes (its own cap)" },
      // A ticket caught mid-write, with a pid and no origin.
      { pid: 40402, arrival: ago(m(1) + 10), label: "vite build and vitest run --coverage --reporter=dot",
        priority: "normal", worktree: null, branch: null, cap: 3, alive: true,
        format_version: 2, rank: 4, malformed: null },
    ],
    control: { reprioritize: true, path: "scripts/build-slot.sh" },
  };

  const worktrees = [
    { path: wt("ci-cache-keys"), name: "ci-cache-keys", head: "e1", branch: "fix/ci-cache-keys",
      detached: false, ahead: 1, behind: 0, dirty: false, tree_hash: "e1", gates: [],
      verdict: "failed", verdict_detail: "the `lint` gate exited 1" },
    { path: wt("tenant-accounts"), name: "tenant-accounts", head: "n1", branch: "feat/tenant-accounts",
      detached: false, ahead: 11, behind: 19, dirty: false, tree_hash: "n1", gates: [],
      verdict: "stale", verdict_detail: "the `test` gate is stale: it ran 19 commits ago" },
    { path: wt("settings-page"), name: "settings-page", head: "s1", branch: "feat/web-settings-page",
      detached: false, ahead: 7, behind: 41, dirty: false, tree_hash: "s1", gates: [],
      verdict: "skipped", verdict_detail: "the `lint` gate passed but skipped 3 hook(s): cargo clippy, cargo test, eslint" },
    { path: wt("search-pagination"), name: "search-pagination", head: "c1", branch: "feat/api-search-pagination",
      detached: false, ahead: 2, behind: 0, dirty: false, tree_hash: "c1", gates: [],
      verdict: "verified", verdict_detail: "the `test` gate passed on this exact tree" },
    { path: wt("sidebar-width"), name: "sidebar-width", head: "k1", branch: "fix/ui-sidebar-width",
      detached: false, ahead: 3, behind: 6, dirty: false, tree_hash: "k1", gates: [],
      verdict: "verified", verdict_detail: "the `test` gate passed on this exact tree" },
    { path: wt("invoice-export-pt2"), name: "invoice-export-pt2", head: "m1", branch: "feat/web-invoice-export",
      detached: false, ahead: 4, behind: 2, dirty: true, tree_hash: null, gates: [],
      verdict: "unverified", verdict_detail: "the worktree has uncommitted changes, and the gates refuse a dirty tree" },
    { path: wt("fuzzy-search"), name: "fuzzy-search", head: "g1", branch: "feat/fuzzy-search",
      detached: false, ahead: 9, behind: 74, dirty: false, tree_hash: "g1", gates: [],
      verdict: "unverified", verdict_detail: "no `test` gate has been recorded" },
    { path: wt("narrow-layout"), name: "narrow-layout", head: "t1", branch: "fix/web-narrow-layout",
      detached: false, ahead: 0, behind: 190, dirty: null, tree_hash: null, gates: [],
      verdict: "unverified", verdict_detail: "the worktree's cleanliness has not been read yet" },
  ];

  const outside = (pid, name, cpu, rss, worktree, procs, command, activity, age) => ({
    pid, ppid: 1, name, command, cpu, rss_mb: rss, own_cpu: cpu, processes: procs,
    slotted: false, slot: null, worktree, matched: name,
    activity: activity || "active", age_seconds: age == null ? m(9) : age,
  });

  const pr = (number, title, branch, over) => Object.assign({
    number, title, branch, base: "main", url: "#", draft: false, author: "dev",
    updated_ts: ago(d(1)), additions: 100, deletions: 20, labels: [],
    mergeable: "MERGEABLE", behind_trunk: 0, worktree: null,
    head_sha: `${number}a7c3e91f0b4d2e6c8a1f5b3d9e0c7a2b4f6d8e1c`.slice(0, 40),
    verdict: "unverified", verdict_detail: "no `test` gate has been recorded",
    bucket: "active", checks: "none", checks_detail: null,
  }, over);

  const pulls = [
    pr(412, "feat(api): paginate the search endpoint", "feat/api-search-pagination", {
      updated_ts: ago(h(5)), additions: 212, deletions: 48, labels: ["backend"], behind_trunk: 0,
      worktree: wt("search-pagination"), verdict: "verified",
      verdict_detail: "the `test` gate passed on this exact tree", bucket: "green",
      checks: "passed", review: "APPROVED" }),
    pr(409, "fix(ui): keep the sidebar width on reload", "fix/ui-sidebar-width", {
      updated_ts: ago(d(2)), additions: 640, deletions: 121, labels: ["web", "backend"], behind_trunk: 6,
      worktree: wt("sidebar-width"), verdict: "verified",
      verdict_detail: "the `test` gate passed on this exact tree", bucket: "green", checks: "passed" }),
    pr(403, "feat(api): rate-limit the export endpoint", "feat/api-export-rate-limit", {
      updated_ts: ago(d(3)), additions: 158, deletions: 22, labels: ["backend"], behind_trunk: 31,
      worktree: wt("export-rate-limit"), verdict: "verified",
      verdict_detail: "the `test` gate passed on this exact tree", bucket: "green", checks: "passed" }),
    pr(405, "feat(web): rebuild the settings page", "feat/web-settings-page", {
      updated_ts: ago(d(4)), additions: 1880, deletions: 96, labels: ["web"], behind_trunk: 41,
      worktree: wt("settings-page"), verdict: "skipped",
      verdict_detail: "the `lint` gate passed but skipped 3 hook(s): cargo clippy, cargo test, eslint",
      bucket: "active", checks: "failed", checks_failing: ["unit (node 20)"], review: "CHANGES_REQUESTED" }),
    pr(401, "feat(core): scope every account to a tenant", "feat/tenant-accounts", {
      updated_ts: ago(d(6)), additions: 930, deletions: 402, labels: ["backend", "web", "api"],
      behind_trunk: 19, mergeable: "CONFLICTING", worktree: wt("tenant-accounts"), verdict: "stale",
      verdict_detail: "the `test` gate is stale: it ran 19 commits ago", bucket: "active", checks: "passed" }),
    pr(415, "feat(web): invoice export — part 2, CSV rows", "feat/web-invoice-export", {
      updated_ts: ago(m(6)), additions: 770, deletions: 33, labels: ["web"], behind_trunk: 2,
      worktree: wt("invoice-export-pt2"), verdict: "unverified",
      verdict_detail: "the worktree has uncommitted changes, and the gates refuse a dirty tree",
      bucket: "active", checks: "running" }),
    pr(410, "refactor(api): share one database connection pool", "refactor/shared-db-pool", {
      updated_ts: ago(d(1)), additions: 304, deletions: 288, labels: ["backend"], behind_trunk: 9,
      mergeable: "UNKNOWN", bucket: "active", checks: "passed", review: "REVIEW_REQUIRED", author: "alice" }),
    pr(407, "feat(jobs): retry failed webhook deliveries with backoff", "feat/webhook-retry", {
      updated_ts: ago(d(3)), additions: 412, deletions: 60, behind_trunk: null, bucket: "active", author: "bob" }),
    pr(356, "feat(search): typo-tolerant search", "feat/fuzzy-search", {
      updated_ts: ago(d(38)), additions: 2140, deletions: 310, labels: ["backend", "web"], behind_trunk: 74,
      mergeable: "CONFLICTING", worktree: wt("fuzzy-search"), bucket: "stale", checks: "failed",
      checks_failing: ["build"] }),
    pr(348, "fix(web): narrow screens — width caps + modal cleanup", "fix/web-narrow-layout", {
      updated_ts: ago(d(44)), additions: 880, deletions: 240, labels: ["web"], behind_trunk: 190,
      mergeable: "CONFLICTING", worktree: wt("narrow-layout"), bucket: "stale" }),
    pr(331, "feat(web): drag-and-drop file upload", "feat/web-file-upload", {
      updated_ts: ago(d(51)), additions: 1620, deletions: 84, labels: ["web", "backend"], behind_trunk: 280,
      mergeable: "CONFLICTING", bucket: "stale" }),
  ];

  const account = (id, email, plan, rest) => ({ id, email, plan, state: "ok", expires_at: null,
    subscribed_at: NOW - d(40), usage: null, error: "", checked_at: ago(m(2)), ...rest });
  const limitId = { "5 hours": "five_hour", Weekly: "seven_day", "Weekly, Fable": "seven_day:fable" };
  const usage = (minutes, limits, reset_credits = 0) => ({ updated_at: ago(m(minutes)), reset_credits,
    credits_expire_at: null, limits: limits.map(([label, used_percentage, left, model = null]) =>
      ({ id: limitId[label], label, used_percentage, resets_at: NOW + left, model })) });
  const snap = {
    now: NOW, project,
    capabilities: {
      reprioritize: lanes.control,
      // The control script cannot name the analyzer pool, so it gets no buttons.
      queues: [
        { name: "build lanes", control: lanes.control },
        { name: "analyzer lanes", control: {
          reprioritize: false,
          reason: "this pool is not the control script's default and the board has not been told how to name it (`control_pool`)",
        } },
      ],
    },
    panels: {
      accounts: panelOf("accounts", "Accounts", {
        checking: false, providers: [
          { id: "claude", label: "Claude", api_plan: "API billing", in_use: "claude-z9", switched_at: null, accounts: [
            account("claude-z9", "one@example.com", "Max 20x", {
              usage: usage(2, [["Weekly", 44, d(4) + h(3)], ["Weekly, Fable", 93, d(4) + h(3), "Fable"]]) }),
            account("claude-a1", "two@example.com", "Max 5x", {
              usage: usage(6, [["5 hours", 12, h(2)], ["Weekly", 22, d(3) + h(20)], ["Weekly, Fable", 8, d(3) + h(20), "Fable"]]) }),
            account("claude-b2", "three@example.com", "Pro", { state: "expiring", expires_at: NOW + d(2),
              usage: usage(48, [["5 hours", 3, h(4)], ["Weekly", 71, d(1) + h(2)]]) }),
            account("claude-c3", "four@example.com", "Max 20x", { state: "signed_out" }),
          ] },
          { id: "codex", label: "Codex", api_plan: "API key", in_use: "codex-y8", switched_at: null, accounts: [
            account("codex-y8", "one@example.com", "Plus", { subscribed_at: null,
              usage: usage(9, [["5 hours", 18, h(3)], ["Weekly", 63, d(2) + h(5)]], 1) }),
            account("codex-x7", "sk-proj-***qk7f2", "API key", { usage: usage(9, []) }),
          ] },
        ],
      }),
      lanes: panelOf("lanes", "build lanes", lanes, { ttl: 1 }),
      lanes_extra: {
        name: "lanes_extra", title: "other lane pools", present: true, ok: true, ts: ago(3),
        stale: false, error: null, data: [
          panelOf("pool:lanes:analyzer lanes", "analyzer lanes", {
            dir: "/tmp/build-slots-analyzer", exists: true, total: 2, reserve: 0,
            long_hold_seconds: 180, name: "analyzer lanes",
            slots: [
              // Finished but never released: alive, idle and past its pool's mark.
              { n: 1, occupied: true, pid: 44120, since: ago(m(6) + 12), label: "eslint",
                worktree: wt("settings-page"), branch: "feat/web-settings-page",
                alive: true, reserved: false, malformed: null },
              { n: 2, occupied: true, pid: 44177, since: ago(41), label: "typecheck",
                worktree: wt("invoice-export-pt2"), branch: "feat/web-invoice-export",
                alive: true, reserved: false, malformed: null },
            ],
            waiters: [
              { pid: 44201, arrival: ago(28), label: "eslint", priority: "normal",
                worktree: wt("cache-warmup"), branch: "fix/cache-warmup", cap: 2, alive: true,
                format_version: 2, rank: 1, malformed: null },
            ],
            control: {
              reprioritize: false,
              reason: "this pool is not the control script's default and the board has not been told how to name it (`control_pool`)",
              path: "scripts/build-slot.sh",
            },
            typical: { eslint: { median: 38, low: 31, high: 52, count: 8, broad: false } },
          }, { ttl: 1 }),
        ],
      },
      history: panelOf("history", "lane history", {
        path: "/tmp/build-slots/history.log", exists: true, events_read: 468, samples: 8,
        typical: {
          // Lane 1 is running well past what its label usually takes.
          "vite build and vitest run --coverage --reporter=dot":
            { median: m(9), low: m(6), high: m(21), count: 8, broad: false },
          // Too spread for one number, and lane 2 leads on its wedge anyway.
          "cargo-release": { median: m(20), low: m(11), high: m(72), count: 6, broad: true },
          // cargo-test has one recorded hold, so its lane makes no typical claim.
        },
      }),
      processes: panelOf("processes", "outside the lanes", {
        lanes_known: true, heavy: [], heavy_count: 12, load: [499.1, 421.0, 388.4],
        cores: 12, load_per_core: 41.6, cpu_busy: 97.4, pressure: "critical",
        level: "alarm", condition: "strained",
        level_reason: "Machine overloaded: load 499 on 12 cores and memory pressure is critical. Uncapped builds are using about 4 of the 12 cores and holding 7.0 GB.",
        alert_unslotted: 3,
        // Running builds, a daemon and leftovers: the classes the headline keeps apart.
        unslotted: [
          outside(42711, "cargo", 118, 1840, "cache-warmup", 14,
            "cargo clippy --workspace --all-targets -- -D warnings"),
          outside(40437, "cargo", 96, 1512, "event-replay", 11,
            "cargo test --workspace"),
          outside(89975, "rocket_api-9ea37b20", 71, 980, "streaming-export", 1,
            "target/release/deps/rocket_api-9ea37b20 --ignored --nocapture bulk_import_benchmark"),
          outside(99467, "node", 63, 2140, null, 1,
            "node node_modules/.bin/esbuild src/index.ts --bundle --minify --outdir=dist"),
          outside(76436, "python3", 44, 704, "search-pagination", 3,
            "python3 -m pytest tests/api"),
          outside(48431, "node", 0.4, 207, null, 1,
            "node ... node_modules/typescript/lib/tsserver.js", "daemon", h(31)),
          // A watcher working for lane 1's build from an unrelated process tree.
          outside(51204, "node", 176.0, 1980, null, 4,
            "node ... node_modules/.bin/vite build --watch", "serving", h(4)),
          outside(61880, "rustc", 0.0, 512, "health-check", 1,
            "rustc --crate-name rocket_api --edition=2024", "remnant", h(2) + m(23)),
          outside(61989, "rustc", 0.0, 388, null, 1,
            "rustc --crate-name rocket_core --edition=2024", "remnant", m(41)),
        ],
        // Shown in the reserved lane, never counted in `unslotted`.
        interactive: [
          { kind: "Workbench", label: "Workbench is building", pid: 39322, cpu: 512.0,
            rss_mb: 2870, processes: 6, pids: [39322, 39410],
            command: "/opt/workbench/bin/java ... GradleDaemon 8.14" },
        ],
        interactive_unshown: 0,
        unslotted_count: 10, unslotted_cpu: 568.4, unslotted_rss_mb: 10263,
        active_count: 5, active_cpu: 392, active_rss_mb: 7176,
        daemon_count: 1, daemon_rss_mb: 207,
        serving_count: 1, serving_cpu: 176,
        remnant_count: 2,
        slotted_count: 3, patterns: [],
        // Lane 2 is wedged: alive and doing nothing. Keyed by pool, since each
        // pool has its own lane 1.
        lane_activity: {
          "build lanes": {
            "1": {
              found: true, processes: 11, cpu_percent: 312.0, cpu_seconds: 1840.0,
              idle_pid: null, idle_name: null, idle_depth: 0, idle_command: null, wedged: false,
            },
            "2": {
              found: true, processes: 3, cpu_percent: 0.0, cpu_seconds: 31.2,
              idle_pid: 41902, idle_name: "sccache", idle_depth: 2,
              idle_command: "sccache /Users/dev/.rustup/bin/rustc --crate-name rocket_core",
              wedged: true,
            },
          },
          // Judged against its own pool's mark, not the compile pool's.
          "analyzer lanes": {
            "1": {
              found: true, processes: 2, cpu_percent: 0.0, cpu_seconds: 4.1,
              idle_pid: 44133, idle_name: "node", idle_depth: 1,
              idle_command: "node node_modules/.bin/eslint --format=unix web/src",
              wedged: true,
            },
            "2": {
              found: true, processes: 2, cpu_percent: 96.0, cpu_seconds: 33.0,
              idle_pid: null, idle_name: null, idle_depth: 0, idle_command: null, wedged: false,
            },
          },
        },
      }, { ttl: 10 }),
      pools: {
        name: "pools", title: "device pools", present: true, ok: true, ts: ago(2), stale: false, error: null, data: [
          panelOf("pool:browsers", "browsers", {
            dir: "/tmp/browser-pool", exists: true, key: "id", fields: ["pid", "epoch", "worktree"],
            leases: [
              { key: "B41C9E02-0000-4E4E-9C2A-3D9B21C0FF11", owner: 39880, since: ago(m(2) + 30), alive: true,
                extra: { worktree: wt("search-pagination") }, malformed: null },
              { key: "C7A01D44-1111-4F0A-8E31-77B0C2A19E55", owner: null, since: null, alive: null,
                extra: {}, malformed: "the owner pid is unreadable" },
            ],
            waiters: [{ pid: 41377, arrival: ago(m(14)), deadline: ago(-m(76)), label: "tenant-accounts",
              priority: "normal", worktree: wt("tenant-accounts"), alive: true, rank: null }],
          }, { ttl: 1 }),
          panelOf("pool:databases", "databases", {
            dir: "/tmp/db-pool", exists: true, key: "slot", fields: ["pid", "epoch"],
            leases: [
              { key: "1", owner: 38104, since: ago(m(11)), alive: true, extra: {}, malformed: null },
              { key: "3", owner: 29551, since: ago(h(3) + m(12)), alive: false, extra: {}, malformed: null },
            ],
          }, { ttl: 1 }),
        ],
      },
      worktrees: panelOf("worktrees", "worktrees & gate state", {
        count: 94, gates: ["test", "lint"], gate_dir: ".gate-runs", fetch_age: h(4) + m(20),
        trunk_ref: "origin/main", ahead_behind_error: null, cleanliness_pending: 3,
      }),
      github: panelOf("github", "merge queue", {
        repo: "mintkite/rocket", trunk: "main", count: 10, loading: false, stale_days: 30, behind_warn: 25,
      }, { ttl: 120, ts: ago(310), stale: true, ok: false,
           error: "gh pr list: HTTP 401: Bad credentials" }),
    },
    summary: { ready: [412, 409] },
    worktrees, pulls,
    // Built as the snapshot builds it, so the shape cannot drift.
    branch_prs: Object.fromEntries(pulls.filter(p => p.branch).map(p => [p.branch, { number: p.number, url: p.url, title: p.title }])),
    todos: [
      work("1a2b3c4d5e6f", "Send rate-limit headers from the public API", { started_at: ago(m(18)), running: true, category: "b2c3d4" }),
      work("2b3c4d5e6f70", "Add a health check endpoint for the load balancer", { started_at: ago(m(41)), running: true, category: "b2c3d4" }),
      work("3c4d5e6f7081", "Invoice export: write the CSV rows", { started_at: ago(h(2)), running: true, category: "a1b2c3" }),
      work("4d5e6f708192", null, { started_at: ago(h(26)), auto_title: "Find the slow queries behind the search page",
        prompt: "/srv/state/rocket/drops/1-a/pasted.png why is this page so slow??" }),
      work("6f708192a3b4", "Move the changelog into the docs site", { started_at: ago(d(4)), category: "c3d4e5" }),
      work("5e6f708192a3", "Let the invoice PDF follow dark mode", { model: "opus", effort: "max", issues: [386] }),
    ],
    // What a host's `/host/api/boards` would answer, with `?hosted=1`.
    host_boards: [
      { name: "shop", root: "/src/shop", repo: "oatandrye/shop", running: true },
      { name: "cursors", root: "/src/cursors", repo: "upstream/cursors", running: true },
      { name: "rocket", root: "/src/rocket", repo: "mintkite/rocket", running: true },
      { name: "sandbox", root: "/src/sandbox", repo: "tinker/sandbox", running: false },
      // Another org's repo of the same name.
      { name: "rocket-lumen", root: "/src/lumen/rocket", repo: "lumen-labs/rocket", running: true },
      { name: "old-site", root: "/src/old-site", repo: "mintkite/old-site", running: false, hidden: true },
    ],
    // What the other repos' `/api/state` and `/api/workflow` would answer through the host.
    host_repos: {
      shop: {
        state: { project: { trunk: "main", repo: "oatandrye/shop", work_prefix: "/pr " }, features: {}, pulls: [], todos: [
          { id: "aw1", title: "Move the pricing page to the new grid", session: "shop-work-aw1" },
          { id: "aw2", title: "Send receipts from the new template", session: "shop-work-aw2", running: true }],
          settings: { palette: "umber", prompts: "on", work_view: { by: "category", show: {} }, categories: [{ id: "c1", name: "Checkout", note: "" }] } },
        workflow: { work_choosing: { aw1: { kind: "question", at: ago(m(6)),
          text: "Should the old pricing URL redirect, or answer 410?" } },
          work_cards: { aw2: { facts: { said: "The template renders. Checking the totals against three old receipts." } } } },
      },
      cursors: {
        state: { project: { trunk: "main", repo: "upstream/cursors", work_prefix: "/create ", accent: { day: "#7a4cc2", night: "#b99af0" } },
          settings: { palette: "nord", prompts: "off", coordinator_merge: false }, features: {}, todos: [], pulls: [
          { number: 88, title: "fix: decode an empty cursor as the first page", base: "main", state: "OPEN" }] },
        workflow: { workflow: { 88: { attention: ago(m(41)), converge: { stop: "needs-input", at: ago(m(41)),
          questions: ["Is an empty cursor the first page, or an error?"] } } } },
      },
      "rocket-lumen": {
        state: { project: { trunk: "main", repo: "lumen-labs/rocket" }, features: {}, pulls: [], todos: [] },
        workflow: {},
      },
    },
    // What `/api/refs` would answer, one of each status.
    refs: {
      "mintkite/rocket#398": "issue_open", "mintkite/rocket#371": "merged", "mintkite/rocket#355": "closed",
      "mintkite/rocket-web#88": "draft", "upstream/cursors#77": "issue_skipped", "upstream/cursors#64": "issue_completed",
    },
    // What `/api/ref` would answer for the popup on a mention. #355 stands for GitHub not answering.
    ref_cards: {
      "mintkite/rocket#398": { author: "erin", repo: "mintkite/rocket", state: "issue_open", title: "Search returns every match in one response", event: "opened", at: ago(h(50)),
        opening: "A broad query such as <code>a</code> returns every match at once, and the page freezes while it draws them.", labels: ["bug", "api"], comments: 3 },
      "mintkite/rocket#371": { author: "alice", repo: "mintkite/rocket", state: "merged", title: "feat(export): page through large exports", event: "merged", at: ago(h(30)),
        opening: "An export of a large account used to time out. It is now read a page at a time, with the same cursor the search endpoint takes.",
        head: "feat/export-pages", base: "main", labels: [], additions: 212, deletions: 48, check_list: [] },
      "mintkite/rocket#431": { author: "bob-k", repo: "mintkite/rocket", state: "open", title: "fix(sync): retry a stalled header download", event: "opened", at: ago(h(3)),
        opening: "A peer that sends no header for 30 seconds is dropped, and its request goes to the next one, up to three tries.",
        head: "fix/header-retry", base: "main", labels: ["sync"], additions: 96, deletions: 14, check_list: [] },
      "mintkite/rocket-web#88": { author: "renovate", bot: true, repo: "mintkite/rocket-web", state: "draft", title: "feat: load search results as you scroll", event: "opened", at: ago(h(5)), opening: "",
        head: "renovate:feat/load-search-results-while-scrolling-the-page", base: "release/2.4", labels: ["frontend"], additions: 1204, deletions: 77, check_list: [{ state: "failed" }, { state: "passed" }, { state: "running" }] },
      "upstream/cursors#77": { author: "kim", repo: "upstream/cursors", state: "issue_skipped", title: "Support signed cursors", event: "closed", at: ago(h(400)),
        opening: "It would help to sign a cursor, so a client cannot change it.", labels: [], comments: 1 },
      "upstream/cursors#64": { author: "ghost", repo: "upstream/cursors", state: "issue_completed", title: "Cursor decoding panics on an empty string", event: "closed", at: ago(h(900)),
        opening: "<code>decode(&quot;&quot;)</code> panics instead of returning an error.", labels: ["bug"], comments: 0 },
    },
    // The people `/api/mentionable` would answer.
    people: [
      { login: "alice", name: "Alice Nguyen", avatar: "" }, { login: "bob-k", name: "Bob Keller", avatar: "" },
      { login: "carol", name: "Carol Díaz", avatar: "" }, { login: "dev", name: "Dev Account", avatar: "" },
      { login: "erin", name: "Erin Alvarez", avatar: "" }, { login: "kim", name: "", avatar: "" },
    ],
    // What `/api/pr-conversation` would answer, with every kind of timeline entry an open pull request can show.
    issues: fixtureIssues(ago),
    // What `/api/pulls` and its counts would answer, filtered here as GitHub's search would.
    ...fixturePulls(ago),
    issue_options: { labels: Object.entries(FIXTURE_LABELS).map(([name, color]) => ({ name, color })), milestones: ["v2.3", "v2.4"] },
    issue_details: fixtureIssueDetails(ago),
    pr_conversation: {
      412: {
        author: "dev", bot: false, created: ago(h(6)),
        description: { body: "Pages the search endpoint, so a broad query no longer returns every match at once.\n\n"
          + "## Change\n\n- `GET /search` takes `cursor` and `limit`, 50 by default and 200 at most.\n"
          + "- The response carries `next_cursor` until the last page.\n\n"
          + "## What to test\n\n1. Search for `a`, expect 50 results and a `next_cursor`.\n"
          + "2. Follow the cursor to the end, expect no repeats.\n\nCloses #398" },
        reviewers: [
          { author: "alice", bot: false, state: "APPROVED" },
          { author: "kestrel-review", bot: true, state: "COMMENTED" },
          { author: "carol", bot: false, state: "REQUESTED" },
        ],
        issues: [{ number: "398", url: "https://github.com/mintkite/rocket/issues/398", title: "Search returns every match in one response" }],
        timeline: [
          { kind: "commit", sha: "5a2c8e4b6d1f3a5c7e9b0d2f4a6c8e0b1d3f5a7c", subject: "feat(api): paginate the search endpoint",
            author: "dev", checks: "passed", at: ago(h(5) + m(40)) },
          { kind: "review_requested", author: "dev", bot: false, who: "alice", at: ago(h(5) + m(38)) },
          { kind: "comment", author: "codecov", bot: true, at: ago(h(5) + m(30)),
            id: "C1", digest: "c1", url: "https://github.com/mintkite/rocket/pull/412#issuecomment-1", can: ["hide", "react"], reactions: [{ content: "THUMBS_UP", count: 2, mine: true, who: ["alice", "dev"] }, { content: "EYES", count: 1, mine: false, who: ["ben"] }], html: `<p>Patch coverage is <strong>94.2%</strong>. ⚠️ 3 lines are not covered.</p>
<table><thead><tr><th>File</th><th align="right">Patch</th></tr></thead><tbody>
<tr><td><code>src/api/search.rs</code></td><td align="right">88.0%</td></tr>
<tr><td><code>src/api/cursor.rs</code></td><td align="right">100.0%</td></tr></tbody></table>
<details><summary><strong>Coverage diff</strong></summary>
<div><pre><span class="gh-pl-md">- Coverage   88.52%</span>\n<span class="gh-pl-mi1">+ Coverage   88.91%</span></pre></div></details>` },
          { kind: "comment", author: "github-actions", bot: true, at: ago(h(5) + m(20)),
            id: "C2", digest: "c2", url: "https://github.com/mintkite/rocket/pull/412#issuecomment-2", can: ["hide", "react"], reactions: [], html: `<p>The slow tests do not run on every push. Start them here:</p>
<ul class="gh-contains-task-list">
<li class="gh-task-list-item"><input type="checkbox" aria-label="Task" data-ghtask="0"> <strong>Run them once</strong> on the current commit</li>
<li class="gh-task-list-item"><input type="checkbox" aria-label="Task" checked data-ghtask="1"> <strong>Run them on every push</strong>, starting now</li>
</ul>` },
          { kind: "review", id: "R1", author: "kestrel-review", bot: true, state: "COMMENTED", at: ago(h(5)),
            body: "**Reviewed.** Two suggestions, neither blocking.\n\n- A `limit` above 200 is passed through unchecked.\n- The cursor carries the raw row id." },
          { kind: "thread", id: "T1", review: "R1", path: "src/api/search.rs", line: 30, side: "RIGHT",
            resolved: true, outdated: false, at: ago(h(5)),
            excerpt: [
              { kind: "add", old: null, new: 27, text: "pub const MAX_LIMIT: u32 = 200;" },
              { kind: "add", old: null, new: 28, text: "" },
              { kind: "add", old: null, new: 29, text: "pub fn search(index: &Index, query: &SearchQuery) -> Page {" },
              { kind: "add", old: null, new: 30, text: "    let limit = query.limit.unwrap_or(DEFAULT_LIMIT).min(MAX_LIMIT) as usize;" },
            ],
            comments: [
              { author: "kestrel-review", bot: true, at: ago(h(5)),
                body: "A `limit` above `MAX_LIMIT` reaches the query as is. Clamp it here." },
              { author: "dev", bot: false, at: ago(h(4) + m(10)), body: "Clamped in 7b3d9f1." },
            ] },
          { kind: "thread", id: "T2", review: "R1", path: "src/api/cursor.rs", line: 13, side: "RIGHT",
            resolved: false, outdated: false, at: ago(h(5)),
            excerpt: [
              { kind: "add", old: null, new: 10, text: "        .decode(raw)" },
              { kind: "add", old: null, new: 11, text: "        .ok()" },
              { kind: "add", old: null, new: 12, text: "        .and_then(|b| String::from_utf8(b).ok()?.parse().ok())" },
              { kind: "add", old: null, new: 13, text: "        .unwrap_or(0)" },
            ],
            comments: [
              { author: "kestrel-review", bot: true, at: ago(h(5)),
                html: `<p dir="auto">A cursor that does not decode starts again at the first page, which a client takes for fresh results. Answer 400 instead.</p>
<div class="gh-js-suggested-changes-blob"><div><div>Suggested change</div></div>
<div class="gh-blob-wrapper"><table><tbody>
<tr><td class="gh-blob-num gh-blob-num-deletion">13</td><td class="gh-blob-code-inner gh-blob-code-deletion gh-blob-code-marker-deletion">        <span class="gh-pl-kos">.</span><span class="gh-pl-en gh-x">unwrap_or</span><span class="gh-pl-kos gh-x">(</span><span class="gh-pl-c1 gh-x">0</span><span class="gh-pl-kos">)</span></td></tr>
<tr><td class="gh-blob-num gh-blob-num-addition">13</td><td class="gh-blob-code-inner gh-blob-code-addition gh-blob-code-marker-addition">        <span class="gh-pl-kos">.</span><span class="gh-pl-en gh-x">ok_or</span><span class="gh-pl-kos gh-x">(</span><span class="gh-pl-v gh-x">BadCursor</span><span class="gh-pl-kos">)</span></td></tr>
</tbody></table></div><div></div></div>` },
            ] },
          { kind: "comment", author: "dev", bot: false, at: ago(h(4) + m(5)),
            body: "Thanks. The clamp is in. The cursor stays readable for now, see #398. #371 does the same for exports, and [#355](https://github.com/mintkite/rocket/pull/355) was the first try. "
            + "The client side is mintkite/rocket-web#88, waiting on upstream/cursors#77 and https://github.com/upstream/cursors/issues/64#issuecomment-1." },
          { kind: "force_pushed", author: "dev", bot: false, before: "1f0e2d3c4b5a69788796a5b4c3d2e1f00f1e2d3c",
            after: "7b3d9f1e5a2c4b6d8e0f1a2b3c4d5e6f7a8b9c0d", at: ago(h(3) + m(10)) },
          { kind: "commit", sha: "7b3d9f1e5a2c4b6d8e0f1a2b3c4d5e6f7a8b9c0d", subject: "test(api): page through a large result",
            author: "dev", checks: "passed", at: ago(h(3)) },
          { kind: "review", id: "R2", author: "alice", bot: false, state: "CHANGES_REQUESTED", at: ago(h(2) + m(40)),
            body: "Nice and small. One thing before this goes in: see the comment on the last page." },
          { kind: "thread", id: "T3", review: "R2", path: "src/api/search.rs", line: 102, side: "RIGHT",
            resolved: false, outdated: true, at: ago(h(2) + m(40)),
            excerpt: [
              { kind: "ctx", old: 97, new: 99, text: "    let next = rows.last().map(cursor::encode);" },
              { kind: "ctx", old: 98, new: 100, text: "    Ok(Page {" },
              { kind: "ctx", old: 99, new: 101, text: "        rows," },
              { kind: "add", old: null, new: 102, text: "        next_cursor: next," },
            ],
            comments: [
              { author: "alice", bot: false, at: ago(h(2) + m(40)),
                body: "The last page still carries a `next_cursor`, so a client asks once more for nothing." },
              { author: "dev", bot: false, at: ago(h(2) + m(20)),
                body: "Right. It is `None` now when the page comes back short." },
            ] },
          { kind: "closed", author: "dev", bot: false, at: ago(h(2) + m(10)) },
          { kind: "reopened", author: "dev", bot: false, at: ago(h(2) + m(9)) },
          { kind: "draft", author: "dev", bot: false, at: ago(h(2)) },
          { kind: "ready", author: "dev", bot: false, at: ago(h(1)) },
          { kind: "review", id: "R3", author: "alice", bot: false, state: "APPROVED", body: "", at: ago(m(45)) },
          { kind: "review_requested", author: "dev", bot: false, who: "carol", at: ago(m(40)) },
        ],
      },
      // Reviewed twice by a bot, so its first round shows as one line.
      409: {
        author: "dev", bot: false, created: ago(d(2)),
        description: { body: "Keeps the sidebar as wide as it was left when the page loads again." },
        reviewers: [{ author: "kestrel-review", bot: true, state: "APPROVED" }],
        timeline: [
          { kind: "commit", sha: "3c1d5e7f9a0b2c4d6e8f0a1b3c5d7e9f0a2b4c6d", subject: "fix(ui): keep the sidebar width on reload",
            author: "dev", checks: "passed", at: ago(d(1) + h(9)) },
          { kind: "review", id: "W1", author: "kestrel-review", bot: true, state: "DISMISSED", was: "CHANGES_REQUESTED", at: ago(d(1) + h(8)),
            body: "**Changes requested:** 1 blocker and 1 suggestion in threads." },
          { kind: "thread", id: "WT1", review: "W1", path: "web/src/sidebar.ts", line: 18, side: "RIGHT",
            resolved: true, outdated: true, at: ago(d(1) + h(8)), excerpt: [],
            comments: [
              { author: "kestrel-review", bot: true, at: ago(d(1) + h(8)), url: "https://github.com/mintkite/rocket/pull/409#discussion_r1", body: "**Blocker** · Correctness\n\n**A width of 0 hides the sidebar for good**\n\nClamp it to the smallest width." },
              { author: "dev", bot: false, at: ago(d(1) + h(3)), body: "Clamped." },
            ] },
          { kind: "thread", id: "WT2", review: "W1", path: "web/src/sidebar.ts", line: 31, side: "RIGHT",
            resolved: false, outdated: false, at: ago(d(1) + h(8)),
            excerpt: [{ kind: "add", old: null, new: 31, text: "  localStorage.setItem(KEY, String(width));" }],
            comments: [
              { author: "kestrel-review", bot: true, at: ago(d(1) + h(8)), body: "**Suggestion** · Performance\n\n**The width is written on every move of the pointer**\n\nWrite it once the drag ends." },
            ] },
          { kind: "comment", author: "dev", bot: false, at: ago(d(1) + h(2)), body: "The blocker is fixed. Is the write on every move worth a change?" },
          { kind: "commit", sha: "8e0f2a4b6c8d0e1f3a5b7c9d1e3f5a7b9c0d2e4f", subject: "fix(ui): clamp the stored sidebar width",
            author: "dev", checks: "passed", at: ago(d(1) + h(1)) },
          { kind: "review", id: "W2", author: "kestrel-review", bot: true, state: "APPROVED", at: ago(d(1)),
            body: "**Approved.** 1 suggestion is still open, and it does not block.\n\n"
              + "The blocker is fixed ([view thread](https://github.com/mintkite/rocket/pull/409#discussion_r1))." },
        ],
      },
    },
    pr_files: {
      412: { head: "7b3d9f1e5a2c", files: withTexts([
        { path: "src/api/search.rs", status: "modified", additions: 24, deletions: 6, viewed: false,
          patch: "@@ -18,12 +18,30 @@ use crate::index::Index;\n pub struct SearchQuery {\n     pub q: String,\n+    /// Where the last page ended, as `next_cursor` gave it.\n+    pub cursor: Option<String>,\n+    /// How many results to return, 50 by default and 200 at most.\n+    pub limit: Option<u32>,\n }\n \n-pub fn search(index: &Index, query: &SearchQuery) -> Vec<Hit> {\n-    index.find(&query.q).collect()\n+pub const DEFAULT_LIMIT: u32 = 50;\n+pub const MAX_LIMIT: u32 = 200;\n+\n+pub fn search(index: &Index, query: &SearchQuery) -> Page {\n+    let limit = query.limit.unwrap_or(DEFAULT_LIMIT).min(MAX_LIMIT) as usize;\n+    let start = query.cursor.as_deref().map(decode_cursor).unwrap_or(0);\n+    let hits: Vec<Hit> = index.find(&query.q).skip(start).take(limit + 1).collect();\n+    let more = hits.len() > limit;\n+    Page {\n+        hits: hits.into_iter().take(limit).collect(),\n+        next_cursor: more.then(|| encode_cursor(start + limit)),\n+    }\n }\n \n // \"total\" is counted lazily, since a broad query can match millions.\n" },
        { path: "src/api/cursor.rs", status: "added", additions: 14, deletions: 0, viewed: false,
          patch: "@@ -0,0 +1,14 @@\n+use base64::Engine;\n+\n+/// An opaque cursor, so clients cannot rely on it being an offset.\n+pub fn encode_cursor(offset: usize) -> String {\n+    base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(offset.to_string())\n+}\n+\n+pub fn decode_cursor(raw: &str) -> usize {\n+    base64::engine::general_purpose::URL_SAFE_NO_PAD\n+        .decode(raw)\n+        .ok()\n+        .and_then(|b| String::from_utf8(b).ok()?.parse().ok())\n+        .unwrap_or(0)\n+}\n" },
        { path: "docs/api.md", status: "modified", additions: 6, deletions: 1, viewed: true,
          patch: "@@ -40,7 +40,12 @@ Searches the index.\n ## GET /search\n \n-Returns every match for `q`.\n+Returns up to `limit` matches for `q`, 50 by default and 200 at most.\n+\n+Pass the `next_cursor` of one page as `cursor` to read the next. The last page\n+has no `next_cursor`.\n+\n+A cursor is opaque. Do not build one yourself.\n \n ## GET /health\n \n" },
        { path: "clients/android/app/src/main/kotlin/com/example/shop/search/SearchResultsViewModel.kt", status: "modified", additions: 3, deletions: 2, viewed: false,
          patch: "@@ -21,5 +21,6 @@ class SearchResultsViewModel(private val api: SearchApi) {\n     fun load(query: String) {\n         scope.launch {\n-            hits.value = api.search(query)\n+            val page = api.search(query, cursor = next)\n+            hits.value += page.hits\n         }\n     }\n@@ -31,3 +32,3 @@ class SearchResultsViewModel(private val api: SearchApi) {\n     fun clear() {\n-        hits.value = emptyList()\n+        hits.value = emptyList<Hit>().also { next = null }\n     }\n" },
        { path: "clients/android/app/src/main/kotlin/com/example/shop/settings/PageSize.kt", status: "added", additions: 2, deletions: 0, viewed: false,
          patch: "@@ -0,0 +1,2 @@\n+/** How many results one page holds. */\n+const val PAGE_SIZE = 50\n" },
        { path: "assets/search-empty.png", status: "added", additions: 0, deletions: 0, viewed: false, patch: null,
          before: null, after: drawing("assets/search-empty.png", 8980, "#83c287") },
        { path: "assets/search-icon.svg", status: "modified", additions: 1, deletions: 1, viewed: false,
          patch: "@@ -1,3 +1,3 @@\n <svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 52 32\">\n-  <g stroke=\"#79aaf2\">\n+  <g stroke=\"#e1af4a\">\n     <circle cx=\"24\" cy=\"14\" r=\"8\"/>\n",
          before: drawing("assets/search-icon.svg", 312, "#79aaf2"), after: drawing("assets/search-icon.svg", 312, "#e1af4a") },
        { path: "assets/Inter.woff2", status: "modified", additions: 0, deletions: 0, viewed: false, patch: null,
          before: { path: "assets/Inter.woff2", blob: "f1", size: 108204 }, after: { path: "assets/Inter.woff2", blob: "f2", size: 111268 } },
      ], "docs/api.md", "clients/android/app/src/main/kotlin/com/example/shop/search/SearchResultsViewModel.kt") },
    },
    // What `/api/pr-commits` would answer, and `/api/pr-commit` for each of its commits.
    ...fixtureCommits(ago),
    // What `/api/workflow` would answer. The invoice card opened #415, so it is drawn on that card.
    workflow_api: {
      workflow: {
        415: { work_session: "running" },
        401: { converge: { stage: "converge", stop: "base-conflict", running: false, stale: false,
                           moved: false, at: ago(h(2) + m(20)) } },
        // Needs you: a converge that asked a question, and a session stopped on an approval.
        405: { converge_session: "idle", attention: ago(h(3)),
               converge: { stage: "publish", stop: "needs-input", running: false, stale: false, moved: false,
                           at: ago(h(3)), questions: ["Should the settings page keep the old URL as a redirect?"] } },
        407: { work_session: "idle", attention: ago(m(50)),
               choosing: { session: "work", kind: "command", at: ago(m(25)), text: "Replay the slow queries against the staging database",
                           titled: false, reason: "It connects to a host outside this machine" } },
        // At rest with nothing asked, so it stays in its column with a quiet idle chip.
        412: { attention: ago(m(50)) },
      },
      work_folded: { "3c4d5e6f7081": ["415"] },
      work_attention: { "1a2b3c4d5e6f": ago(m(4)), "2b3c4d5e6f70": ago(m(6)) },
      work_waits: {
        "1a2b3c4d5e6f": { plan: true },
        "4d5e6f708192": { verdict: "failed", detail: "the `lint` gate exited 1" },
      },
      work_cards: {
        "1a2b3c4d5e6f": { stage: "plan", branch: "", prs: [],
          facts: { said: "The plan has **two steps**: a counter per key in Redis, then the three headers.", at: ago(m(4)), agent: "claude", model: "claude-opus-5-5", effort: "high", context: 48000, subagents: 3, turns: 2, files: 0 } },
        "2b3c4d5e6f70": { stage: "build", branch: "feat/health-check", prs: [],
          facts: { said: "The endpoint answers. Writing the test for a database that is down.", at: ago(m(1)), agent: "codex", model: "gpt-6-luna", effort: "ultra", context: 96000, subagents: 0, turns: 1, files: 4 } },
        "3c4d5e6f7081": { stage: "review", branch: "feat/web-invoice-export", prs: [
          { number: 415, title: "feat(web): invoice export — part 2, CSV rows", state: "open" },
          { number: 371, title: "refactor(billing): split the invoice query", state: "merged" },
        ], facts: { said: "Columns are in. `npm test` passes.", at: ago(m(9)), agent: "claude", model: "claude-sonnet-5-5", effort: "medium", context: 152000, subagents: 5, turns: 6, files: 11 } },
        "4d5e6f708192": { stage: "build", branch: "fix/slow-search", prs: [],
          facts: { said: "Two queries have no index. I added both and the page loads in 80 ms.", at: ago(h(25)), agent: "claude", model: "claude-opus-5-5", effort: "xhigh", context: 61000, subagents: 1, turns: 4, files: 2 } },
        "6f708192a3b4": { stage: "merged", branch: "docs/changelog-page", prs: [
          { number: 366, title: "docs: publish the changelog as a page", state: "merged" },
          { number: 362, title: "docs: one changelog entry per line", state: "merged" },
          { number: 355, title: "docs: generate the changelog from commits", state: "closed" },
        ], facts: { gone: true } },
      },
      busy: [], pins: [],
    },
  };
  return configured(Object.assign(snap, extras(), { panels: Object.assign(snap.panels, extraPanels()) }));
}

// ---------------------------------------------------------------------------
// The agent view's sessions, as the driver's events (`docs/agent-driver.md`).
// ---------------------------------------------------------------------------
/* Pull request 431's session driven by `agent` (`claude` or `codex`): two finished
   turns, and a third stopped on an approval and a question. With `&flow=1` the third is a
   `/converge` whose run goes on, and with `&flow=done` the run has ended. With `&flow=again`
   an earlier `/converge` ended before the one that goes on. With `&tasks=1`
   the third starts two agents and a command in the background, and one agent is back. With
   `&watch=1` the third leaves Claude to watch a release, and it wakes itself 23 times. The
   reader writes into one of those turns, another session writes once, and a turn fails. */
function makeAgentFixture(agent) {
  const codex = agent === "codex";
  const NOW = Date.parse("2026-07-26T14:32:10+10:00") / 1000;
  const cwd = "/Users/dev/repo/.claude/worktrees/fix-header-retry";
  const session = "rocket-pr-431";
  const events = [];
  let seq = 0, clock = 0, turn = null, item = 0, cost = 0;
  const ev = (type, fields) => events.push(Object.assign({ seq: ++seq, at: clock, session, type }, fields));
  const next = () => `i${++item}`;
  const start = (id, at, text) => {
    clock = at; turn = id;
    ev("state", { state: "working" });
    ev("turn.start", { turn });
    ev("message", { turn, item: next(), role: "user", text });
  };
  const say = (wait, text, phase) => {
    clock += wait;
    ev("message", Object.assign({ turn, item: next(), role: "assistant", text }, codex ? { phase } : {}));
  };
  const tool = (wait, kind, title, details = {}, end = {}, took = 1, parent = null) => {
    clock += wait;
    const id = next();
    const own = Object.assign({ turn, item: id, kind, title }, parent ? { parent } : {}, details);
    ev("tool.start", own);
    clock += took;
    ev("tool.end", Object.assign({}, own, { status: "completed" }, end));
    return id;
  };
  const command = (wait, cmd, output, took, end = {}, parent) =>
    tool(wait, "command", cmd, { cwd }, Object.assign({ exit_code: 0, output }, end), took, parent);
  const read = (wait, path, parent) => codex
    ? command(wait, `sed -n '1,220p' ${path}`, "", 0.1, {}, parent)
    : tool(wait, "tool", `Read ${path}`, {}, {}, 0.1, parent);
  const grep = (wait, pattern, parent) => codex
    ? command(wait, `rg -n "${pattern}"`, "", 0.2, {}, parent)
    : tool(wait, "tool", `Grep ${pattern}`, {}, {}, 0.2, parent);
  // Claude edits one file per call. Codex patches several in one.
  const edit = (wait, paths) => {
    const changes = paths.map(path => ({ path, change: "update" }));
    if (codex) tool(wait, "file_change", paths.join(", "), { changes });
    else changes.forEach((c, i) => tool(i ? 2 : wait, "file_change", c.path, { changes: [c] }));
  };
  // The plan's limits as the driver reports them, each turn using more of them.
  let fiveHour = 26, week = 9;
  const limits = () => ev("usage", { limits: Object.assign(codex ? { plan: "pro" } : {}, {
    five_hour: { used_percentage: fiveHour, resets_at: NOW + 7800 },
    seven_day: { used_percentage: week, resets_at: NOW + 410000 } }) });
  limits();
  // What the agent can be called with, as its driver lists them. Claude also takes commands.
  ev("skills", { skills: [["pr", "Plan, implement, push and open the PR"], ["fixup", "Fix unresolved review comments"],
    ["check", "Review the PR for merge-readiness"], ["converge", "Review and fix until READY"],
    ["rebase", "Rebase onto the base branch"], ["merge", "Merge, then tear down the worktree"]]
    .map(([name, description]) => ({ name, description, kind: "skill" }))
    .concat(codex ? [] : [{ name: "compact", description: "Free up context by summarizing the conversation so far", kind: "command" },
      { name: "context", description: "Show current context usage", kind: "command" }]) });
  const spend = (turnCost, tokens) => {
    cost += turnCost;
    fiveHour += Math.round(turnCost * 4);
    week += Math.round(turnCost);
    limits();
    if (codex) {
      ev("usage", { turn, tokens: { total: tokens * 3 }, last: { total: tokens }, context_window: 258000 });
    } else {
      ev("usage", { turn, last: { total: tokens }, context_window: 200000 });
      ev("usage", { turn, tokens: { input: tokens * 3 - 900, cached_input: tokens * 3 - 4000, output: 900, total: tokens * 3 },
        cost_usd: turnCost, total_cost_usd: +cost.toFixed(2), context_window: 200000 });
    }
  };
  const end = (at, turnCost, tokens) => {
    clock = at;
    spend(turnCost, tokens);
    ev("turn.end", { turn, status: "completed" });
    ev("state", { state: "idle" });
  };
  const sigil = codex ? "$" : "/";
  const headers = "crates/sync/src/headers.rs", tests = "crates/sync/tests/header_sync.rs", peer = "crates/net/src/peer.rs";
  const testOk = "running 14 tests\n..............\ntest result: ok. 14 passed; 0 failed; 0 ignored; finished in 0.21s";
  const testFail = "running 14 tests\ntest headers::tests::header_sync_retries_after_stall ... FAILED\n\n"
    + "thread 'headers::tests::header_sync_retries_after_stall' panicked at crates/sync/tests/header_sync.rs:61:5:\n"
    + "assertion failed: started.elapsed() < Duration::from_secs(32)\n  left: 32.41s\n\n"
    + "test result: FAILED. 13 passed; 1 failed; 0 ignored; finished in 33.12s";

  const t1 = NOW - 3 * 3600 - 12 * 60;
  start("t1", t1, `${sigil}pr Retry a stalled header download: when no peer sends a header for 30s, drop it and ask the next one, up to 3 tries.`);
  say(5, "I'll start with how header requests are tracked today.", "commentary");
  read(2, headers); grep(3, "fn request_headers"); read(3, peer);
  say(46, "Plan: stamp each request with when it was sent, mark a peer stalled after `STALL_TIMEOUT`, and hand its request to the next peer. After three tries the sync reports an error.", "commentary");
  edit(150, [headers, peer, tests]);
  command(300, "cargo test --lib header_sync", testOk.replace("0.21s", "31.40s"), 34);
  command(120, "git push -u origin fix/header-retry", "To github.com:mintkite/rocket.git\n * [new branch]      fix/header-retry -> fix/header-retry", 2.1);
  command(50, "gh pr create --fill --base main", "https://github.com/mintkite/rocket/pull/431", 3.3);
  say(28, "Opened #431: a stalled peer is dropped after 30s and the request moves on, up to three tries.", "final_answer");
  end(t1 + 760, 1.92, 41000);

  const t2 = NOW - 82 * 60;
  start("t2", t2, "alice asks for a backoff between retries instead of retrying at once. Address it and push.");
  read(4, headers);
  edit(74, [headers]);
  command(41, "cargo test --lib header_sync", testOk.replace("0.21s", "31.52s"), 33.8);
  command(13, "git push", "To github.com:mintkite/rocket.git\n   a41d77e..6c1e0a2  fix/header-retry -> fix/header-retry", 1.9);
  say(17, "Retries now back off. Pushed as `6c1e0a2`.\n\n| Try | Asks | Wait before it |\n|---|---|---:|\n"
    + "| 1 | The **next** peer | 1s |\n| 2 | The one after | 2s |\n| 3 | Any peer left in `peer.rs` | 4s |\n\nAfter the third the sync reports an error.", "final_answer");
  end(t2 + 185, 0.58, 52000);

  const flow = codex ? null : new URLSearchParams(location.search).get("flow");
  if (flow) {
    const converge = (id, at, run, ends, done) => {
      start(id, at, "/converge");
      say(6, "The branch is current with `main`, so I'll start the review now.", "commentary");
      const call = tool(4, "tool", "Workflow", {}, {}, 0.1);
      ev("workflow", makeFlowFixture(id, call, clock, ends, done, run));
      if (!done) ev("workflow.now", { turn, item: call, run, text: `Edit ${headers}` });
      say(5, "Converge is running on `fix/header-retry` against `origin/main`, with up to five cycles. I'll report when it finishes or needs a decision.", "final_answer");
      end(clock + 1, 0.12, 54000);
    };
    if (flow === "again") converge("t3", NOW - 70 * 60, "wf_430", NOW - 45 * 60, true);
    converge(flow === "again" ? "t4" : "t3", NOW - 24 * 60, "wf_431", NOW, flow === "done");
    return { session, agent, events, model: "opus", models: [["opus", "Opus 5.5"], ["sonnet", "Sonnet 5.5"]], mode: { permission_mode: "acceptEdits" } };
  }
  if (!codex && new URLSearchParams(location.search).get("tasks")) {
    start("t3", NOW - 14 * 60, "Check whether the masternode list and filter header syncs can stall the same way, and run the whole suite. Do it in the background.");
    say(5, "I'll check both sync paths in parallel, with the workspace suite beside them.", "commentary");
    const launch = (kind, title, details = {}) => {
      clock += 1;
      const own = Object.assign({ turn, item: next(), kind, title }, details);
      ev("tool.start", own);
      ev("tool.end", Object.assign({}, own, { status: "completed" }, kind === "agent"
        ? { background: true, output: "Async agent launched successfully." } : { exit_code: 0, output: "Command running in background with ID: bk7q2." }));
      return { item: own.item, kind, title, started: clock };
    };
    const mnlist = launch("agent", "Check the masternode list sync for the same stall");
    const filters = launch("agent", "Check the filter header sync for the same stall");
    const suite = launch("command", "cargo test --workspace", { cwd });
    const listed = [Object.assign({}, mnlist, { title: "Masternode list sync" }), Object.assign({}, filters, { title: "Filter header sync" }),
      Object.assign({}, suite, { title: "Run the whole workspace suite" })];
    ev("tasks", { tasks: listed });
    say(3, "Two agents and the workspace suite are running in the background. I'll report as each one comes back.", "final_answer");
    end(clock + 1, 0.21, 56000);
    grep(20, "request_mnlistdiff", mnlist.item); read(30, "crates/sync/src/filters.rs", filters.item);
    read(40, "crates/sync/src/mnlist.rs", mnlist.item); grep(50, "request_with_backoff", filters.item);
    ev("tasks", { tasks: [listed[0], listed[2]] });
    start("t4", NOW - 6 * 60, "Agent \"Check the filter header sync for the same stall\" completed");
    events[events.length - 1].origin = "task";
    say(7, "The filter header sync is fine. It already retries through `request_with_backoff`, so a silent peer cannot stall it.", "final_answer");
    end(clock + 1, 0.04, 57000);
    clock = NOW - 40;
    ev("tool.start", { turn: "t3", item: next(), kind: "tool", title: "Read crates/sync/src/qrinfo.rs", parent: mnlist.item });
    return { session, agent, events, model: "opus", models: [["opus", "Opus 5.5"], ["sonnet", "Sonnet 5.5"]], mode: { permission_mode: "acceptEdits" } };
  }
  if (!codex && new URLSearchParams(location.search).get("watch")) {
    const checks = ["tail -n 20 /tmp/release-check.done", "just slots", "gh run list --branch release/2.4.0 --limit 5"];
    // A turn Claude starts itself `ago` minutes back. A timer logs no notice, a task logs its own.
    // `sent` is a message the reader sends while it runs.
    const woke = (ago, notice, report, steps = 1, sent = "") => {
      clock = NOW - ago * 60;
      turn = `w${ago}`;
      ev("state", { state: "working" });
      ev("turn.start", { turn });
      if (notice) ev("message", { turn, item: next(), role: "user", text: notice, origin: "task" });
      checks.slice(0, steps).forEach(check => command(1, check, "", 1.5));
      if (sent) ev("message", { turn, item: next(), role: "user", text: sent });
      say(2, report, "final_answer");
      end(clock + 1, 0.1 + 0.04 * steps, 60000);
    };
    const watch = "2.4.0 builds and test runs";
    const expired = (ago, report) => woke(ago, watch, report);
    start("t3", NOW - 76 * 60, "Cut the 2.4.0 release. Bump the versions, start the iOS and Android builds and both full test runs, then keep an eye on them until both builds are uploaded. Check every 5 minutes and stay quiet if nothing changed.");
    command(8, "scripts/bump-version.sh 2.4.0", "", 2); command(6, "git push -u origin release/2.4.0", "", 3);
    command(5, "just release-build ios android", "Command running in background with ID: b41xe.", 1);
    command(4, "just test-all ios android", "Command running in background with ID: b7n2q.", 1);
    say(9, "**2.4.0 is bumped to iOS 65 and Android 63**, and all four jobs are started:\n\n- the iOS and Android release builds\n- the full test run for each\n\n"
      + "I'll check every 5 minutes and only speak up when something changes.", "final_answer");
    end(clock + 1, 1.12, 58000);
    woke(71, "", "No change. Both builds are compiling, and both test runs are waiting for a build slot.");
    woke(66, "", "No change.");
    expired(65, "No change. The watch on the four jobs expired with nothing new, so I restarted it.");
    woke(61, "", "The Android build is done and signed. It won't go to Play's internal track until its full test run passes, and that run is still waiting for a build slot.", 2);
    woke(56, "", "No change. The iOS build is compiling the shared core, which is slow on this machine.");
    expired(55, "No change. The watch expired again, so I restarted it.");
    woke(51, "", "No change.");
    woke(49, "Background command \"Run the full Android test suite\" completed (exit code 0)",
      "All 4,536 Android tests pass. Android 63 is on Play's internal track now, so internal testers get it within the hour.", 2);
    woke(46, "", "**The iOS test run failed 2 of its 175 tests.** Build 64 passed both, so I'm running the two alone on the same commit to see whether they fail by themselves.\n\n"
      + "1. **Onboarding walk-through:** the colour picker never appeared.\n2. **Tutorial:** timed out waiting for the map.", 3);
    expired(45, "No change. The watch expired, so I restarted it.");
    woke(41, "", "Both iOS tests that failed in the full run pass when run alone on the same commit. That points at the test machine being short of memory, not at the app.", 2);
    start("t4", NOW - 38 * 60, "are those two test failures a real bug or just flaky? i dont want to ship if its real");
    read(3, "ios/UITests/OnboardingTests.swift"); read(2, "ios/UITests/TutorialTests.swift");
    command(4, "just test ios OnboardingTests TutorialTests --repeat 5", "Executed 10 tests, with 0 failures", 48);
    say(6, "**They're flaky, not a bug in the app.** Both tests pass 5 times out of 5 alone, and both failed in the full run at the moment the machine ran out of free memory: "
      + "three other builds were compiling beside it.\n\nI'll run the full suite once more when the build queue is empty, so the release still gets a clean run before it goes out.", "final_answer");
    end(clock + 1, 0.61, 61000);
    woke(36, "", "No change. The iOS archive is second in line for a build slot.");
    expired(35, "No change. The watch expired again, so I restarted it.");
    start("p33", NOW - 33 * 60, "Another Claude session sent a message: <cross-session-message from=\"uds:/tmp/cc-socks/21353.sock\" from-name=\"Play listing\">"
      + "The 2.4.0 release notes are in the Play listing now, in all four languages. Tell me when Android 63 leaves the internal track.</cross-session-message>");
    say(4, "Thanks. Android 63 is on the internal track only, and I'll tell you when it moves on.", "final_answer");
    end(clock + 1, 0.09, 61000);
    woke(31, "", "No change.");
    woke(26, "", "The iOS archive has its build slot and is building.");
    expired(25, "No change. The watch expired again, so I restarted it.");
    woke(21, "", "**No, nothing goes to testers until you say so.** The upload only puts iOS 65 into TestFlight. Giving it to a tester group is a separate step, and I'll ask before I take it.\n\n"
      + "Nothing else changed at this check: the archive is compiling.", 1, "dont give the build to the testers before i say so");
    const down = "API Error: Can't reach the API server. Check your internet or DNS (ENOTFOUND)";
    clock = NOW - 19 * 60;
    turn = "w19";
    ev("state", { state: "working" });
    ev("turn.start", { turn });
    say(40, down, "final_answer");
    ev("turn.end", { turn, status: "failed", error: down });
    ev("state", { state: "idle" });
    start("w18", NOW - 18 * 60, `Your last turn stopped on an error: ${down}. Check where you were and carry on with what was interrupted, restarting any subagent or workflow that died with it.`);
    checks.forEach(check => command(1, check, "", 1.5));
    say(3, "I'm back after the API error and nothing was lost: the archive kept compiling and the timer is still set.", "final_answer");
    end(clock + 1, 0.31, 61500);
    woke(16, "", "The iOS 65 build is finished and is uploading to TestFlight now. I confirmed it's the tester build, from commit `4ef4b85`, with a clean tree.", 3);
    woke(14, "Background command \"Upload iOS 65 to TestFlight\" completed (exit code 0)", "iOS 65 is uploaded to TestFlight, and the release is tagged `v2.4.0-65`.", 2);
    expired(13, "Nothing new since iOS 65 was uploaded and tagged. The watch had timed out, so I restarted it.");
    woke(11, "", "No change. Build 65 is processed in TestFlight and not yet given to any tester group.");
    woke(6, "", "No change.");
    woke(1, "", "No change. Both builds are out, and the second full iOS test run is still waiting for an empty build queue.");
    return { session, agent, events, model: "opus", models: [["opus", "Opus 5.5"], ["sonnet", "Sonnet 5.5"]], mode: { permission_mode: "acceptEdits" } };
  }
  start("t3", NOW - 30 * 60, "CI's macOS job fails `header_sync_retries_after_stall`. Fix it, then push.");
  say(4, "Let me reproduce it first.", "commentary");
  command(2, "cargo test --lib header_sync", testFail, 33.4, { status: "failed", exit_code: 101 });
  say(2, "The test sleeps 31s on the real clock and asserts the retry came within 32s. A loaded macOS runner wakes the stall check late, so the retry lands past that window. I'll give `HeaderSync` a clock the test can move instead.", "commentary");
  read(4, headers);
  edit(30, [headers, tests]);
  command(21, "cargo test --lib header_sync", testOk, 2.1);
  clock += 5;
  const review = next();
  const reviewer = { turn, item: review, kind: "agent", title: "Review the retry change" };
  ev("tool.start", reviewer);
  read(2, headers, review); grep(4, "STALL_TIMEOUT", review); read(3, "docs/sync.md", review);
  command(6, "gh pr view 431 --json body", "{\"body\": \"Drops a peer that sends no header for 20s and asks the next one…\"}", 1.2, {}, review);
  clock += 26;
  ev("tool.end", Object.assign({}, reviewer, { status: "completed",
    output: "## Verdict\n\nThe change is sound.\n\n- The stall check reads the injected clock.\n- The test no longer sleeps.\n\n"
      + "**One mismatch:** `STALL_TIMEOUT` is 30s in `headers.rs`, but the PR description and `docs/sync.md` say 20s." }));
  say(9, "The test now passes in 0.2s instead of sleeping for 31s, so I'll push it.\n\nThe reviewer also found that the PR description and `docs/sync.md` say the stall timeout is 20s, while the code uses 30s. Only you can say which is meant, so I'm asking that alongside the push.", "commentary");
  spend(0.57, 84200);
  clock += 3;
  const push = next();
  const ask = { turn, item: push, kind: "command", title: "git push origin fix/header-retry", cwd };
  ev("tool.start", ask);
  ev("approval.request", Object.assign({ request: "r1" }, ask, codex
    ? { reason: "Push the test fix to the PR branch so CI reruns.", choices: ["accept", "accept_session", "decline", "cancel"] }
    : { choices: ["accept", "accept_session", "decline"], description: "Push the test fix so CI runs again", scope: "git push" }));
  ev("approval.request", { request: "r2", kind: "question", turn, item: next(), title: "Stall timeout", choices: ["accept", "decline"],
    questions: [{ id: "q1", header: "Stall timeout", other: true, secret: false,
      question: "The code drops a stalled peer after 30s. The PR description and docs/sync.md say 20s. Which is right?",
      options: [
        { label: "30s, fix the description and docs (Recommended)", description: "What the code and CI have run so far." },
        { label: "20s, change the code", description: "Faster failover, more retries on slow peers." },
        { label: "Make it a setting", description: "Add `sync.stall_timeout`, default 30s." }] },
      { id: "q2", header: "Follow-ups", other: true, secret: false, multiple: true,
        question: "The reviewer also noted two smaller things outside this PR. Which should I file as issues?",
        options: [
          { label: "Windows retried this test once last week", description: "Possibly the same real-clock problem." },
          { label: "`docs/sync.md` describes the old retry loop", description: "Written before the backoff." }] }] });
  ev("state", { state: "waiting_approval" });

  return codex
    ? { session, agent, events, model: "codex:gpt-5.5-codex", effort: "ultra",
      models: [["codex:gpt-5.5-codex", "GPT-5.5 Codex"], ["codex:gpt-5.5", "GPT-5.5"], ["codex:gpt-5.5-mini", "GPT-5.5 mini"]],
      mode: { approval_policy: "on-request", sandbox: "workspace-write" } }
    : { session, agent, events, model: "opus", effort: "high",
      models: [["opus", "Opus 5.5"], ["sonnet", "Sonnet 5.5"], ["haiku", "Haiku 5.5"]],
      mode: { permission_mode: "acceptEdits" } };
}

/* A session's backlog: three prompts queued, one already sent. `?upnext=held` holds it, and
   `?upnext=counting` has the top one about to go. */
function makeBacklogFixture() {
  const NOW = Date.parse("2026-07-26T14:32:10+10:00") / 1000;
  const mode = qs("upnext");
  return {
    items: [
      { id: "b1", prompt: "Once the suite is green, update docs/sync.md to describe the backoff between retries.", created_at: NOW - 900 },
      { id: "b2", prompt: "Run /check on the branch and fix what it finds.", created_at: NOW - 800 },
      { id: "b3", prompt: "Rebase on main, then push.", created_at: NOW - 700 },
    ],
    sent: [
      { id: "b0", prompt: "alice asks for a backoff between retries instead of retrying at once. Address it and push.", sent_at: NOW - 80 * 60 },
    ],
    held: mode === "held",
    sends_at: mode === "counting" ? Date.now() / 1000 + 4 : null,
  };
}

/* A converge run as the driver reports it: fixing in its second cycle, or `done` after three. */
function makeFlowFixture(turn, item, started, at, done, run = "wf_431") {
  const headers = "crates/sync/src/headers.rs", tests = "crates/sync/tests/header_sync.rs";
  const step = (cycle, phase, models, seconds, result, more = {}) =>
    Object.assign({ cycle, phase, models, agents: models.length, state: "done", seconds, result, hold: false }, more);
  const find = (id, cycle, state, title, file, line, by, why, ruled, commit = null) =>
    ({ id, cycle, state, title, file, line, by, why, ruled, commit, severity: state === "later" ? "suggestion" : "warning" });
  const steps = [
    step(1, "Review", ["Opus 5.5", "Sonnet 5.5"], 103, "2 to check, 2 notes"), step(1, "Verify", ["Opus 5.5"], 21, "2 confirmed"),
    step(1, "Fix", ["Opus 5.5"], 660, "2 fixed"),
    step(2, "Review", ["Opus 5.5", "Sonnet 5.5"], 98, "2 to check"), step(2, "Verify", ["Opus 5.5"], 16, "1 confirmed, 1 rejected"),
  ].concat(done ? [step(2, "Fix", ["Opus 5.5"], 240, "1 fixed"), step(3, "Review", ["Sonnet 5.5"], 9, "Nothing critical"),
    step(3, "Verdict", ["Opus 5.5"], 86, "Ready"), step(3, "Gate", ["Haiku 5.5", "Sonnet 5.5"], 190, "Passed")]
    : [step(2, "Fix", ["Opus 5.5"], null, "", { state: "running" })]);
  return {
    turn, item, run, name: "converge", status: done ? "completed" : "running", started, ended: done ? at - 30 : null, earlier: 0,
    outcome: done ? "ready" : null, phases: ["Review", "Verify", "Fix", "Verdict", "Gate"], bot: false, budget: 5, steps,
    findings: [
      find("1.1", 1, "fixed", "A peer that answers late is dropped for good", headers, 212, ["Opus 5.5", "Sonnet 5.5"],
        "`mark_stalled` removes the peer, so one slow reply costs a connection that still works.", "Confirmed. Nothing adds the peer back.", "34da2da"),
      find("1.2", 1, "fixed", "The retry count survives a finished sync", headers, 240, ["Opus 5.5"],
        "`tries` is never reset, so the next stall starts at the limit and reports an error at once.", "Confirmed by tracing two syncs in a row.", "6aee7c6"),
      find("1.3", 1, "later", "The backoff has no test of its own", tests, 88, ["Sonnet 5.5"], "The waits of 1s, 2s and 4s are only covered through a full sync.", ""),
      find("1.4", 1, "later", "`STALL_TIMEOUT` could say its unit", headers, 18, ["Sonnet 5.5"], "Every other timeout here ends in `_SECS`.", ""),
      find("2.5", 2, done ? "fixed" : "fixing", "Two stalled requests can go to the same peer", headers, 231, ["Opus 5.5"],
        "Both pick the first idle peer before either marks it busy.", "Confirmed. The pick and the mark need one lock.", done ? "1947ae0" : null),
      find("2.6", 2, "rejected", "The injected clock is never advanced in release builds", headers, 64, ["Sonnet 5.5"], "`Clock::now` looks like it returns a fixed value.",
        "The fixed clock is behind `#[cfg(test)]`. Release builds use `Instant::now`."),
    ],
  };
}

// The commits of #412 as `/api/pr-commits` lists them, and each one's files by hash, as
// `/api/pr-commit` answers.
const withTexts = (files, ...paths) => files.map(f => (paths.includes(f.path) ? { ...f, text: fixtureText(f.path, f.patch) } : f));

/* The whole text of the file `path` that `patch` changes, for the demo's diffs to expand into. */
// What a Stop does in the demo: the lane comes free, or the build leaves the list.
async function fixtureStop({ pool, lane, pid }) {
  const { lanes, lanes_extra, processes } = HOST_MACHINE.panels;
  const d = processes.data, said = "Fixture, so nothing ran.";
  if (lane == null) {
    const gone = d.unslotted.find(h => h.pid === pid);
    d.unslotted = d.unslotted.filter(h => h !== gone);
    d[gone.activity === "active" ? "active_count" : "remnant_count"] -= 1;
    return { ok: true, message: `stopped ${gone.name} (pid ${pid}). ${said}` };
  }
  const slot = [lanes, ...lanes_extra.data].find(p => p.title === pool).data.slots.find(s => s.n === lane);
  const label = slot.label;
  Object.assign(slot, { occupied: false, pid: null, since: null, label: null, worktree: null, branch: null, alive: null });
  return { ok: true, message: `stopped ${label} in lane ${lane}. ${said}` };
}

async function fixtureNext(picks) {
  HOST_MACHINE.panels.lanes.data.next = picks;
  return { ok: true };
}

function fixtureText(path, patch) {
  // The unchanged lines before each hunk and after the last.
  const around = {
    "docs/api.md": [`# Search API\n\nAnswers searches over the product index. Every answer is JSON in UTF-8.\n\n## Base address\n
\`https://api.example.com/v1\`\n\n## Authentication\n\nSend your key in the \`Authorization\` header:\n\n    Authorization: Bearer <key>\n
A request without a key is answered with 401.\n\n## Limits\n\nA key may send 60 requests in a minute. Past that the answer is 429, with the
seconds to wait in \`Retry-After\`.\n\n## Errors\n\nAn error carries a \`code\` and a \`message\`:\n\n    { "code": "bad_query", "message": "q is empty" }\n
A code never changes its meaning.\n
| Code | Status |\n| --- | --- |\n| \`bad_query\` | 400 |\n| \`no_key\` | 401 |\n| \`too_many\` | 429 |\n| \`too_long\` | 414 |\n| \`internal\` | 500 |\n\nSearches the index.\n`,
      `Answers 200 while the index can be read.\n\n    { "ok": true, "documents": 48210 }\n\n## POST /documents\n
Adds documents to the index, 1000 at most in one request.\n\n    [{ "id": "p1", "title": "Red boots" }]\n
The answer counts what was added and lists what was refused.\n\n## DELETE /documents/{id}\n
Removes one document. Removing one that is not there is not an error.\n\n## Versions\n
The version is part of the address. A new field can appear in an answer at any
time, so ignore the ones you do not know.`],
    "clients/android/app/src/main/kotlin/com/example/shop/search/SearchResultsViewModel.kt": [`package com.example.shop.search\n
import androidx.lifecycle.viewModelScope\nimport com.example.shop.api.Hit\nimport com.example.shop.api.SearchApi
import kotlinx.coroutines.CoroutineScope\nimport kotlinx.coroutines.flow.MutableStateFlow\nimport kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.launch\n\n/** Holds what the search screen shows. */\nclass SearchResultsViewModel(private val api: SearchApi) {
    private val scope = CoroutineScope(Dispatchers.Main)\n    private val hits = MutableStateFlow(emptyList<Hit>())\n    private var next: String? = null\n
    val results: StateFlow<List<Hit>> = hits\n\n    /** Reads the results of \`query\`. */\n    // The list keeps its place while this runs.`,
      `\n    fun retry(query: String) {\n        load(query)\n    }\n`, `}`],
  }[path].map(part => part.split("\n"));
  const lines = parsePatch(patch).flatMap(r => (r.type === "hunk" ? around.shift() : r.type === "del" ? [] : [r.text]));
  return `${[...lines, ...around.shift()].join("\n")}\n`;
}

function fixtureCommits(ago) {
  const H = 3600, M = 60, D = 86400;
  const file = (path, status, patch, previous = null) => {
    const lines = (patch || "").split("\n");
    return { path, previous, status, patch, ...(path === "docs/api.md" ? { text: fixtureText(path, patch) } : {}), additions: lines.filter(l => l[0] === "+").length, deletions: lines.filter(l => l[0] === "-").length };
  };
  const made = [
    ["9e1c5a7f0b2d4c6e8a0b1c2d3e4f5a6b7c8d9e0f", "docs(api): describe the cursor", "dev", M * 25, ["docs"],
      "A client had no way to learn that a cursor is opaque, and two of them built their own from an offset.\n\nThe page now says what `next_cursor` is for and that the last page has none.",
      [file("docs/api.md", "modified", "@@ -40,7 +40,12 @@ Searches the index.\n ## GET /search\n \n-Returns every match for `q`.\n+Returns up to `limit` matches for `q`, 50 by default and 200 at most.\n+\n+Pass the `next_cursor` of one page as `cursor` to read the next. The last page\n+has no `next_cursor`.\n+\n+A cursor is opaque. Do not build one yourself.\n \n ## GET /health\n ")]],
    ["1d4f6a8c0e2b4d6f8a1c3e5b7d9f0a2c4e6b8d0f", "fix(api): reject a cursor from another query", "alice", H, ["api"],
      "A cursor only says how far the last page got, so one taken from a search for `boots` paged through\nthe results for `hats` without complaint.\n\n- The cursor now carries a hash of its query.\n- A cursor whose hash does not match is answered with 400.\n\nCo-authored-by: dev",
      [file("src/api/cursor.rs", "modified", "@@ -3,8 +3,15 @@ use base64::Engine;\n /// An opaque cursor, so clients cannot rely on it being an offset.\n-pub fn encode_cursor(offset: usize) -> String {\n-    base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(offset.to_string())\n+pub fn encode_cursor(query: &str, offset: usize) -> String {\n+    let raw = format!(\"{:x}:{offset}\", query_hash(query));\n+    base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(raw)\n }\n+\n+/// Ties a cursor to the query it was made for.\n+fn query_hash(query: &str) -> u64 {\n+    let mut hasher = DefaultHasher::new();\n+    query.hash(&mut hasher);\n+    hasher.finish()\n+}\n"),
        file("src/api/search.rs", "modified", "@@ -31,5 +31,8 @@ pub fn search(index: &Index, query: &SearchQuery) -> Page {\n     let limit = query.limit.unwrap_or(50).min(200) as usize;\n-    let start = query.cursor.as_deref().map(decode_cursor).unwrap_or(0);\n+    let start = match query.cursor.as_deref() {\n+        Some(raw) => decode_cursor(&query.q, raw)?,\n+        None => 0,\n+    };\n     let hits: Vec<Hit> = index.find(&query.q).skip(start).take(limit + 1).collect();\n")]],
    ["7b3d9f1e5a2c4b6d8e0f1a2b3c4d5e6f7a8b9c0d", "test(api): page through a large result", "dev", H * 3, ["api"],
      "Walks 430 hits in pages of 50 and checks that no hit is skipped or repeated.",
      [file("tests/api/search_pages.rs", "added", "@@ -0,0 +1,14 @@\n+use rocket_api::{search, Index, SearchQuery};\n+\n+#[test]\n+fn pages_cover_every_hit_once() {\n+    let index = Index::with_hits(430);\n+    let mut seen = Vec::new();\n+    let mut cursor = None;\n+    loop {\n+        let page = search(&index, &SearchQuery { q: \"a\".into(), cursor, limit: None });\n+        seen.extend(page.hits);\n+        cursor = match page.next_cursor { Some(c) => Some(c), None => break };\n+    }\n+    assert_eq!(seen.len(), 430);\n+}\n")]],
    ["c4a8e2f60b1d3c5e7a9f0b2d4c6e8a1f3b5d7c9e", "Merge branch 'main' into feat/api-search-pagination", "dev", H * 4, [], "", null],
    ["5a2c8e4b6d1f3a5c7e9b0d2f4a6c8e0b1d3f5a7c", "feat(api): paginate the search endpoint", "dev", H * 5 + M * 40, ["api", "android", "assets"],
      "The search answered with every match at once, which took seconds for a common word and filled the phone's memory.\n\nIt now returns one page and a cursor for the next. The Android client reads the pages as the list is scrolled.",
      [file("src/api/search.rs", "modified", "@@ -18,12 +18,22 @@ use crate::index::Index;\n pub struct SearchQuery {\n     pub q: String,\n+    /// Where the last page ended, as `next_cursor` gave it.\n+    pub cursor: Option<String>,\n+    /// How many results to return, 50 by default and 200 at most.\n+    pub limit: Option<u32>,\n }\n \n-pub fn search(index: &Index, query: &SearchQuery) -> Vec<Hit> {\n-    index.find(&query.q).collect()\n+pub fn search(index: &Index, query: &SearchQuery) -> Page {\n+    let limit = query.limit.unwrap_or(50).min(200) as usize;\n+    let start = query.cursor.as_deref().map(decode_cursor).unwrap_or(0);\n+    let hits: Vec<Hit> = index.find(&query.q).skip(start).take(limit + 1).collect();\n+    let more = hits.len() > limit;\n+    Page { hits: hits.into_iter().take(limit).collect(), next_cursor: more.then(|| encode_cursor(start + limit)) }\n }\n"),
        file("src/api/cursor.rs", "added", "@@ -0,0 +1,9 @@\n+use base64::Engine;\n+\n+/// An opaque cursor, so clients cannot rely on it being an offset.\n+pub fn encode_cursor(offset: usize) -> String {\n+    base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(offset.to_string())\n+}\n+\n+pub fn decode_cursor(raw: &str) -> usize {\n+    raw.parse().unwrap_or(0)\n+}\n"),
        file("clients/android/app/src/main/kotlin/com/example/shop/search/SearchResultsViewModel.kt", "modified", "@@ -21,5 +21,6 @@ class SearchResultsViewModel(private val api: SearchApi) {\n     fun load(query: String) {\n         scope.launch {\n-            hits.value = api.search(query)\n+            val page = api.search(query, cursor = next)\n+            hits.value += page.hits\n         }\n     }\n"),
        file("clients/android/app/src/main/kotlin/com/example/shop/settings/PageSize.kt", "added", "@@ -0,0 +1,2 @@\n+/** How many results one page holds. */\n+const val PAGE_SIZE = 50\n"),
        file("assets/search-empty.png", "added", null)]],
    ["3f7b1d9e5c0a2e4f6b8d0c1e3a5f7b9d1c3e5a7f", "refactor(index): return hits as an iterator", "alice", D + H * 2, ["index"],
      "A page takes the first few hits, so collecting all of them first was wasted work.",
      [file("src/index/mod.rs", "modified", "@@ -44,7 +44,6 @@ impl Index {\n-    pub fn find(&self, q: &str) -> Vec<Hit> {\n-        self.entries.iter().filter(|e| e.matches(q)).map(Hit::from).collect()\n+    pub fn find<'a>(&'a self, q: &'a str) -> impl Iterator<Item = Hit> + 'a {\n+        self.entries.iter().filter(move |e| e.matches(q)).map(Hit::from)\n     }\n"),
        file("src/index/hits.rs", "renamed", null, "src/index/hit.rs")]],
    ["8c2e6a0f4b9d1e3c5a7f9b0d2e4c6a8f1b3d5e7c", "chore: bump base64 to 0.22", "dev", D + H * 4, [""], "",
      [file("Cargo.toml", "modified", "@@ -12,3 +12,3 @@ serde = \"1\"\n-base64 = \"0.21\"\n+base64 = \"0.22\"\n tokio = { version = \"1\", features = [\"rt\"] }\n")]],
  ];
  const files = {};
  const commits = made.map(([sha, subject, author, age, areas, body, changed], i) => {
    const merge = !changed;
    if (!merge) files[sha] = changed;
    const own = changed || [];
    return { sha, subject, body, author, ts: ago(age), unpushed: i === 0, merge, brought: merge ? 6 : 0, from_base: merge, areas,
      files: merge ? 1 : own.length, additions: own.reduce((n, f) => n + f.additions, 0), deletions: own.reduce((n, f) => n + f.deletions, 0),
      paths: merge ? ["src/api/search.rs"] : own.map(f => f.path) };
  });
  return { pr_commits: { 412: commits }, pr_commit: files };
}

const FIXTURE_LABELS = { bug: "d73a4a", enhancement: "4fb3bf", epic: "8b63d9", docs: "3b82d0", "priority: high": "e0792a", "priority: low": "8a94a6" };

/* Answers `/api/pulls`, ten to a page so the pages show, and `/api/pulls/counts`. */
function fixturePulls(ago) {
  const H = 3600, D = 86400;
  const iso = s => new Date(ago(s) * 1000).toISOString();
  const lab = name => ({ name, color: FIXTURE_LABELS[name] || "8a94a6" });
  const P = (number, title, author, age, over) => Object.assign({
    number, title, author, state: "open", draft: false, bot: false, pull: true, review: "REVIEW_REQUIRED", asks: false,
    checks: "success", labels: [], updated: iso(age), closed: "", comments: 2, additions: 120, deletions: 30,
    url: "#", conflict: false, base: "main", head: branch(title), reviewers: [],
    check_counts: { success: { passed: 24 }, failure: { passed: 21, failed: 3 }, pending: { passed: 17, running: 7 } }[over.checks ?? "success"],
  }, over);
  const branch = title => title.toLowerCase().replace(/\(.*?\)/, "").replace(/: /, "/").replace(/[^a-z0-9/]+/g, "-").split("-").slice(0, 5).join("-");
  const by = (author, state, bot = false) => ({ author, state, bot });
  const rows = [
    P(433, "feat(web): dark mode for the invoice PDF preview", "carol", 40 * 60, { checks: "pending", labels: [lab("enhancement")] }),
    P(431, "fix(sync): retry a stalled header download", "alice", 2 * H, { asks: true, comments: 4, additions: 96, deletions: 14, reviewers: [by("dev", "REQUESTED")] }),
    P(432, "chore(deps): bump serde from 1.0.210 to 1.0.215", "dependabot", 6 * H, { bot: true, review: "", comments: 0, additions: 8, deletions: 8,
      html: `<p>Bumps <a href="https://github.com/serde-rs/serde" target="_blank" rel="noopener">serde</a> from 1.0.210 to 1.0.215.</p>
<details><summary>Release notes</summary><blockquote><h2>v1.0.215</h2><ul><li>Produce a warning when several fields have the same name.</li></ul></blockquote></details>
<details><summary>Commits</summary><ul><li><code>8939af4</code> Release 1.0.215</li><li><code>fa5d58c</code> Use <code>ui</code> test syntax that does not interfere with rustfmt</li></ul></details>` }),
    P(430, "fix(api): return 404 rather than 500 for a missing tenant", "dmitri", 9 * H, { review: "APPROVED", labels: [lab("bug")], reviewers: [by("alice", "APPROVED"), by("carol", "APPROVED")] }),
    P(429, "feat(ios): widget for unpaid invoices", "erin", 20 * H, { checks: "failure", review: "CHANGES_REQUESTED", comments: 11, additions: 1210, reviewers: [by("bob", "CHANGES_REQUESTED"), by("kestrel-review", "APPROVED", true), by("frank", "REQUESTED"), by("gwen", "REQUESTED")] }),
    P(427, "feat(wallet): label every address it hands out", "bob", D, { asks: true, comments: 7, additions: 410, deletions: 52, conflict: true, reviewers: [by("dev", "REQUESTED")] }),
    P(410, "refactor(api): share one database connection pool", "alice", D + H, { additions: 304, deletions: 288 }),
    P(428, "docs: how a release is cut", "carol", D + 4 * H, { review: "APPROVED", labels: [lab("docs")], deletions: 0, reviewers: [by("erin", "APPROVED")] }),
    P(426, "refactor(core): split the tenant service", "dmitri", 2 * D, { draft: true, checks: "pending", review: "" }),
    P(425, "feat(android): haptics on swipe to archive", "erin", 2 * D + 5 * H, { base: "release/2.3" }),
    P(424, "chore(deps): bump tokio from 1.40 to 1.41", "renovate", 3 * D, { bot: true, checks: "failure", review: "" }),
    P(423, "fix(web): table header overlaps the filter row in Safari", "frank", 3 * D + 2 * H, { review: "APPROVED", labels: [lab("bug")] }),
    P(421, "feat(api): bulk export endpoint", "alice", 4 * D, { draft: true, checks: "", review: "" }),
    P(414, "feat(web): keyboard shortcuts sheet", "gwen", 11 * D, { checks: "failure", labels: [lab("enhancement")] }),
    P(392, "feat(api): webhooks v2", "bob", 41 * D, { review: "CHANGES_REQUESTED", comments: 23, labels: [lab("priority: high")], reviewers: [by("alice", "CHANGES_REQUESTED")] }),
    P(422, "fix(api): rate limiter counts a retried request twice", "frank", 3 * H, { state: "merged", closed: iso(3 * H), review: "APPROVED", labels: [lab("bug")] }),
    P(416, "feat(web): invoices can leave as a CSV file", "carol", 2 * D, { state: "merged", closed: iso(2 * D), review: "APPROVED" }),
    P(413, "feat(api): soft delete for invoices", "alice", 3 * D, { state: "closed", closed: iso(3 * D), review: "CHANGES_REQUESTED" }),
  ];
  const REVIEW = { approved: "APPROVED", changes: "CHANGES_REQUESTED", required: "REVIEW_REQUIRED" };
  const CHECKS = { passed: "success", failed: "failure", running: "pending" };
  const matching = f => {
    const q = (f.q || "").toLowerCase();
    const who = f.author === "@me" ? "dev" : (f.author || "").replace(/^-/, "").replace("@me", "dev").replace("[bot]", "");
    return rows.filter(r => r.state === f.state
      && (!who || (f.author.startsWith("-") ? r.author !== who : r.author === who))
      && (!f.review || (f.review === "asks_you" ? r.asks : r.review === REVIEW[f.review]))
      && (!f.checks || r.checks === CHECKS[f.checks])
      && (!f.label || r.labels.some(l => l.name === f.label))
      && (f.draft !== "hide" || !r.draft) && (f.draft !== "only" || r.draft)
      && (!q || `#${r.number} ${r.title}`.toLowerCase().includes(q)));
  };
  return {
    pr_detail: Object.fromEntries(rows.map(r => [r.number, {
      ...r, state: r.state.toUpperCase(), branch: r.head, labels: r.labels.map(l => l.name),
      check_list: Object.entries(r.check_counts || {}).flatMap(([state, count]) =>
        Array.from({ length: count }, (_, i) => ({ name: `Test ${state} ${i + 1}`, state, workflow: "CI" }))),
    }])),
    pull_list: (f, page) => {
      const found = matching(f);
      return { ok: true, total: found.length, page, pages: Math.max(1, Math.ceil(found.length / 10)),
        results: found.slice((page - 1) * 10, page * 10) };
    },
    pull_counts: f => {
      const held = rows.filter(r => r.state === f.state);
      const people = [...new Map(held.map(r => [r.author, { value: r.author + (r.bot ? "[bot]" : ""), bot: r.bot }])).values()];
      const labels = [...new Map(held.flatMap(r => r.labels).map(l => [l.name, l])).values()];
      const count = (name, values) => Object.fromEntries(values.map(v => [v, matching({ ...f, [name]: v }).length]));
      return { ok: true, viewer: "dev", people, labels, avatars: {}, counts: {
        state: count("state", ["open", "merged", "closed"]), review: count("review", ["asks_you", ...Object.keys(REVIEW)]),
        checks: count("checks", Object.keys(CHECKS)), draft: count("draft", ["hide", "only"]),
        author: count("author", ["@me", "-@me", ...people.map(p => p.value)]), label: count("label", labels.map(l => l.name)) } };
    },
  };
}

/* What `/api/issues` would answer. The closed ones stand for its `state=closed` page. */
function fixtureIssues(ago) {
  const H = 3600, D = 86400;
  const epics = { 394: "epic: searchable archive for every account", 350: "epic: every record scoped to a tenant" };
  const pulls = { 412: "feat(api): paginate the search endpoint", 415: "feat(web): invoice export — part 2, CSV rows" };
  const row = ([number, title, labels, milestone, comments, updated, created, extra = {}]) => ({
    number, title, url: `https://github.com/mintkite/rocket/issues/${number}`, state: extra.state || "issue_open",
    author: extra.author || "dev", bot: false, created: ago(created), updated: ago(updated), closed: extra.state ? ago(updated) : null,
    labels: labels.map(name => ({ name, color: FIXTURE_LABELS[name] })), milestone, comments, parts: extra.parts || null,
    parent: extra.parent ? { number: extra.parent, title: epics[extra.parent] } : null,
    pull: extra.pull ? { number: extra.pull, title: pulls[extra.pull], url: `https://github.com/mintkite/rocket/pull/${extra.pull}`, state: "open" } : null,
  });
  const issues = [
    [394, epics[394], ["epic", "priority: high"], "v2.3", 9, 2 * H, 61 * D, { parts: [2, 5] }],
    [398, "feat(api): search returns every match in one response", ["enhancement", "priority: high"], "v2.3", 2, 3 * H, 24 * D, { parent: 394, pull: 412, author: "ana" }],
    [400, "fix(api): rate limiter counts a retried request twice", ["bug"], null, 1, 11 * H, 14 * H],
    [399, "fix: review follow-ups from #409", [], null, 0, 20 * H, 20 * H],
    [397, "feat(core): tenant-scoped audit log", ["enhancement"], "v2.4", 7, 1 * D, 52 * D, { parent: 350 }],
    [396, "feat(web): invoices can leave as a CSV file", ["enhancement"], "v2.3", 3, 2 * D, 19 * D, { pull: 415 }],
    [395, "fix(android): list jumps to the top after a sync", ["bug"], null, 2, 3 * D, 15 * D, { author: "ben" }],
    [393, "refactor(web): settings forms share one save handler", [], null, 0, 5 * D, 7 * D],
    [389, "test(api): pagination past the last page", [], null, 0, 6 * D, 9 * D, { parent: 394 }],
    [386, "feat(web): let the invoice PDF follow dark mode", ["enhancement"], null, 2, 10 * D, 33 * D],
    [383, "fix(core): archive job keeps a database lock while uploading", ["bug", "priority: high"], "v2.3", 8, 11 * D, 28 * D],
    [380, "feat(ios): widget for unpaid invoices", ["enhancement"], "v2.4", 5, 13 * D, 70 * D, { author: "ana" }],
    [368, "fix(web): table header overlaps the filter row in Safari", ["bug"], null, 1, 21 * D, 25 * D],
    [365, "chore(infra): pin the CI image by digest", [], null, 0, 23 * D, 23 * D],
    [359, "docs: write down how a release is cut", ["docs"], null, 0, 30 * D, 30 * D],
    [350, epics[350], ["epic"], "v2.4", 12, 46 * D, 120 * D, { parts: [4, 9] }],
    [336, "fix(ios): haptics fire twice on delete", ["bug", "priority: low"], null, 0, 66 * D, 66 * D],
    [314, "Desktop: tooltip flickers at the edge of the window", ["bug", "priority: low"], null, 0, 104 * D, 104 * D, { author: "ben" }],
  ].map(row);
  const closed_issues = [
    [392, "fix(core): migration lint reads the wrong trunk", ["bug"], null, 2, 4 * H, 2 * D, { state: "issue_completed" }],
    [390, "feat(web): sidebar keeps its width", ["enhancement"], "v2.3", 1, 2 * D, 20 * D, { state: "issue_completed" }],
    [361, "feat(web): export to the old spreadsheet format", ["enhancement"], null, 4, 9 * D, 40 * D, { state: "issue_skipped" }],
  ].map(row);
  return { issues, closed_issues, total: issues.length, closed: closed_issues.length };
}

/* What `/api/issue` would add to the row, for the one issue with a whole conversation. */
function fixtureIssueDetails(ago) {
  const H = 3600, D = 86400;
  const ref = (number, title, state, kind = "issues") => ({ number, title, state, url: `https://github.com/mintkite/rocket/${kind}/${number}` });
  return {
    398: {
      // As GitHub renders it, so the task boxes are real ones.
      description: { id: "fixture-398", digest: "d", can: ["react"], reactions: [{ content: "THUMBS_UP", count: 4, mine: false, who: ["alice", "ana", "ben", "kim"] }, { content: "HEART", count: 1, mine: true, who: ["dev"] }], html: `<p><code>GET /v1/search</code> builds the whole result set before it answers. An account with 40,000 invoices waits eleven seconds, and the phone apps give up after ten.</p>
<h2>What to do</h2>
<ul class="gh-contains-task-list">
<li class="gh-task-list-item"><input type="checkbox" aria-label="Task" checked data-ghtask="0"> Agree on the shape of the cursor</li>
<li class="gh-task-list-item"><input type="checkbox" aria-label="Task" data-ghtask="1"> Add a <code>cursor</code> and a <code>limit</code>, 50 rows by default</li>
<li class="gh-task-list-item"><input type="checkbox" aria-label="Task" data-ghtask="2"> Keep the old shape while a client sends neither</li>
</ul>
<h2>Done when</h2>
<p>A search on the largest test account answers its first page in under 200 ms.</p>
<pre><code>GET /v1/search?q=rail&amp;limit=50
{ "rows": [ … ], "next": "eyJpZCI6…" }
</code></pre>` },
      parent: ref(394, "epic: searchable archive for every account", "issue_open"),
      children: [], pulls: [ref(412, "feat(api): paginate the search endpoint", "open", "pull")],
      timeline: [
        { kind: "labels", author: "ana", at: ago(24 * D), added: [{ name: "enhancement", color: FIXTURE_LABELS.enhancement }], removed: [] },
        { kind: "milestone", author: "dev", at: ago(22 * D), title: "v2.3", on: true },
        { kind: "comment", author: "ben", at: ago(15 * D), body: "The Android app hits this too. Its timeout is eight seconds, so it fails on smaller accounts." },
        { kind: "renamed", author: "dev", at: ago(14 * D), before: "feat(api): search is slow", after: "feat(api): search returns every match in one response" },
        { kind: "mentioned", author: "dev", at: ago(2 * D), closes: true, ref: ref(412, "feat(api): paginate the search endpoint", "open", "pull") },
        { kind: "comment", author: "dev", at: ago(3 * H), body: "The cursor stays readable in the first version. #389 covers the page past the end." },
      ],
    },
  };
}

/* The events a driver would send back for `cmd`, so the fixture's view answers. A new
   turn starts and then waits, since nothing really runs. */
function agentFixtureReply(view, cmd) {
  const m = view.m;
  const last = view.events[view.events.length - 1] || { seq: 0, at: 0 };
  let seq = last.seq, at = last.at;
  const out = [];
  const ev = (type, fields) => out.push(Object.assign({ seq: ++seq, at: at += 2, session: view.session, type }, fields));
  const cur = agentCurrent(m);
  const open = () => agentPending(m).filter(r => !out.some(e => e.type === "approval.resolved" && e.request === r.request));
  const stop = () => {
    for (const r of open()) ev("approval.resolved", { request: r.request, decision: null });
    ev("turn.end", { turn: cur.id, status: "interrupted" });
    ev("state", { state: "idle" });
  };
  if (cmd.command === "approve") {
    const r = m.reqs[cmd.request];
    ev("approval.resolved", { request: r.request, decision: cmd.decision, answers: cmd.answers });
    if (r.kind === "command") {
      const yes = cmd.decision === "accept" || cmd.decision === "accept_session";
      ev("tool.end", Object.assign({ turn: r.turn, item: r.item, kind: r.kind, title: r.title, status: yes ? "completed" : "declined" },
        yes ? { exit_code: 0, output: "To github.com:mintkite/rocket.git\n   6c1e0a2..9b3f4d7  fix/header-retry -> fix/header-retry" } : {}));
    }
    const left = open();
    if (cmd.decision === "cancel") stop();
    else ev("state", { state: !left.length ? "working" : left[0].kind === "question" ? "waiting_input" : "waiting_approval" });
  } else if (cmd.command === "interrupt" && cur) {
    stop();
  } else if (cmd.command === "stop_workflow") {
    const { after, doing, type, seq: _, at: __, ...run } = m.runs.find(r => r.item === cmd.item);
    ev("workflow", Object.assign({}, run, { status: "stopped", outcome: "user", ended: now(),
      steps: run.steps.map(s => (s.state === "running" ? Object.assign({}, s, { state: "stopped" }) : s)),
      findings: run.findings.map(f => (f.state === "fixing" ? Object.assign({}, f, { state: "open" }) : f)) }));
  } else if (cmd.command === "stop_task") {
    ev("tasks", { tasks: m.tasks.filter(task => task.item !== cmd.item) });
  } else if (cmd.command === "send") {
    const turn = `t${m.turns.length + 1}`;
    ev("state", { state: "working" });
    ev("turn.start", { turn });
    ev("message", { turn, item: `${turn}-prompt`, role: "user", text: cmd.text });
  } else if (cmd.command === "steer" && view.agent === "codex" && cur) {
    ev("message", { turn: cur.id, item: `steer-${seq + 1}`, role: "user", text: cmd.text });
  } else if (cmd.command === "steer") {
    ev("queued", { messages: [...m.queued, { item: `queued-${seq + 1}`, text: cmd.text }] });
  } else if (cmd.command === "unqueue") {
    ev("queued", { messages: m.queued.filter(q => q.item !== cmd.item) });
  } else if (cmd.command === "aside") {
    const asked = { aside: `aside-${seq + 1}`, thread: cmd.thread };
    ev("aside", { ...asked, question: cmd.text });
    ev("aside", { ...asked, answer: /doing|left/i.test(cmd.text)
      ? "The test fix is done: `header_sync` passes in 0.2s. I still have to push it, and I need your answer on the 20s or 30s stall timeout."
      : "The test slept 31s on the real clock and expected the retry within 32s. CI's macOS runners are busy, so the retry landed just past that window." });
  }
  return out;
}

// The tab and popup read the same questions. Each one owns its event sequence.
const ASK_FIXTURE = new Map();
let ASK_SEQUENCE = 0;
function askFixtureEvents(session) { return ASK_FIXTURE.get(session)?.events || []; }

function askFixture(action, { session, text, model, query = "" }) {
  if (!ASK_SEQUENCE) {
    for (const [question, answer] of [
      ["Could we group retries by cause?", "Group by the first failing check. Keep the newest run open and fold earlier attempts underneath."],
      ["What’s waiting on #412?", "Check the browser run in App runner before retrying it."],
      ["Could the queue stop jumping while I’m reading it?",
        "Remember the first visible pull request and its distance from the top. After a refresh, put that card back at the same offset.\n\nChecks and reviews can still update immediately. If the card disappears, use the next visible one."],
    ]) askFixtureSend("", question, "sonnet", answer);
  }
  if (action === "delete") ASK_FIXTURE.delete(session);
  if (action === "send") session = askFixtureSend(session, text, model);
  const questions = [...ASK_FIXTURE.values()].filter(q => q.events.some(ev =>
    ev.text?.toLowerCase().includes(query.toLowerCase()))).map(({ events, ...q }) => q).reverse();
  return { questions, session };
}

function askFixtureSend(session, text, model, answer = "This is a sample answer. Try turning it into an editable task prompt.") {
  const name = session || sessionNames().ask + "-" + String(++ASK_SEQUENCE).padStart(12, "0");
  const q = ASK_FIXTURE.get(name) || { session: name, title: text, agent: "claude", events: [], replies: 0 };
  const turn = String(++q.replies);
  q.at = now();
  q.model = model;
  q.events.push(...[
    { type: "turn.start" },
    { type: "message", role: "user", item: turn + "-q", text },
    { type: "message", role: "assistant", item: turn + "-a", text: answer },
    { type: "turn.end", status: "completed" },
  ].map((ev, i) => ({ ...ev, turn, seq: q.events.length + i + 1, at: q.at })));
  ASK_FIXTURE.delete(name);
  ASK_FIXTURE.set(name, q);
  return name;
}

// Exercise the same form and review flow without touching any file.
const FIXTURE_FIELDS = {
  "github.repo": [""], "github.trunk": ["main"], "github.trunk_patterns": [[]],
  "accounts.enabled": [true, true], "worktrees.dirty_check": ["background", true, ["background", "off"]],
  "github.required_approvers": [[]], "github.stale_days": [30], "github.behind_warn": [25],
  "github.cache_seconds": [120, true], "github.probe_seconds": [5, true],
  "github.verdict": ["checks", false, ["checks", "artifacts", "none"]], "github.required_checks": [[]],
  "gate.labels": [[]], "gate.run": [""], "actions.preset": ["", false, ["pullman"]],
  "work.prefix": [""], "converge.push": ["each-fix", false, ["each-fix", "ready"]],
  "coordinator.every_minutes": [30, true], "coordinator.heartbeat_minutes": [120, true],
  "coordinator.health_every_minutes": [60, true], "coordinator.disk_alarm_gb": [50, true],
  "appruns.runner": [""], "appruns.lanes.ios.preferred": ["", true], "processes.alarm_rss_gb": [8, true],
};
const FIXTURE_CONFIG = {
  ok: true, paths: { project: "/Users/dev/repo/.pullman.toml", personal: "~/.config/pullman/rocket.toml" },
  project: { "github.repo": "mintkite/rocket", "github.trunk": "main", "github.required_checks": ["test", "lint"] },
  personal: { "coordinator.every_minutes": 20 },
  fields: Object.fromEntries(Object.entries(FIXTURE_FIELDS).map(([k, [value, local, choices = []]]) =>
    [k, { default: value, private: local, choices }])),
};
function fixtureConfiguration({ action, scope, changes }) {
  if (action === "review") {
    const diff = [];
    for (const [key, value] of Object.entries(changes)) {
      if (key in FIXTURE_CONFIG[scope]) diff.push(`-${key} = ${JSON.stringify(FIXTURE_CONFIG[scope][key])}`);
      if (value !== null) diff.push(`+${key} = ${JSON.stringify(value)}`);
    }
    return { ok: true, diff };
  }
  if (action === "save") {
    for (const [key, value] of Object.entries(changes)) {
      if (value === null) delete FIXTURE_CONFIG[scope][key];
      else FIXTURE_CONFIG[scope][key] = value;
    }
  }
  return FIXTURE_CONFIG;
}
