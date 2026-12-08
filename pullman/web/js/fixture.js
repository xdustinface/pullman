"use strict";

// ---------------------------------------------------------------------------
// The bundled fixture, for styling and screenshots without a live board.
// ---------------------------------------------------------------------------
function makeFixture(calm) {
  const NOW = Date.parse("2026-07-26T14:32:10+10:00") / 1000;
  const ago = s => NOW - s;
  const m = n => n * 60, h = n => n * 3600, d = n => n * 86400;
  const wt = p => `/Users/dev/repo/.claude/worktrees/${p}`;

  const project = {
    name: "rocket", root: "/Users/dev/repo", config: "/Users/dev/repo/.pullman.toml",
    repo: "acme/rocket", trunk: "main", trunk_patterns: [],
    accent: { day: "#2659b8", night: "#79aaf2" },
    theme: { day: {}, night: {} },
    sessions: { pr_prefix: "rocket-pr-", ask: "rocket-ask", coordinator: "rocket-coordinator" },
    actions: {
      review: "/check {pr}", fix: "/fix", converge: "/converge {pr}", rebase: "/rebase {base}", merge: "/merge {pr}",
      audit: "/pr-audit {pr}",
    },
    buttons: [{ id: "audit", label: "PR Audit", hint: "Read-only audit of the pull request" }],
    work_prefix: "/pr ", gate_run: "make gate",
  };
  // Every feature is on unless `?features=a,b` names a subset.
  const ALL_FEATURES = ["github", "worktrees", "lanes", "leases", "processes", "providers", "appruns",
    "app_run", "app_pair", "accounts", "trunk_red", "coordinator", "gate", "gate_verdicts", "work_prefix", "machine",
    "to_review", "review", "fix", "converge", "rebase", "merge"];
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
        completed: done ? at + i * 9 + 60 + i * 47 : null, url: state === "queued" ? null : "#" };
    });
  };
  const configured = snap => {
    snap.pulls = snap.pulls.map(p => Object.assign({}, p, { check_list: checkList(p) }));
    if (verdict !== "artifacts") judgeByGitHub(snap, verdict);
    for (const [name, f] of Object.entries(PANEL_FEATURE)) {
      if (!features[f] && snap.panels[name]) snap.panels[name] = { name, title: name, present: false, reason: null };
    }
    if (!features.coordinator) delete snap.coordinator;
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
    return snap;
  };
  // A work card as `todos.load` returns it, with the snapshot's session stamps.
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
    settings: {
      model: "opus", default_model_label: "Claude default", config_model: "sonnet",
      models: [{ id: "fable", label: "Fable" }, { id: "opus", label: "Opus" }, { id: "sonnet", label: "Sonnet" },
        { id: "haiku", label: "Haiku" }],
      prompts: "off", permission_mode: "bypassPermissions", config_permission_mode: null,
      editor: "zed", editors: [{ id: "zed", label: "Zed" }, { id: "default", label: "System default" }],
      ...(features.lanes ? { lanes: 4, lanes_max: 6, lanes_min: 2, lanes_agents: 3 } : {}),
      mode: "system", palette: "pullman", keys: {},
    },
    coordinator: {
      supervisor: { state: "running", passed_at: ago(m(4)) },
      report: calm ? {} : { merge_ready: [412], needs_you: [], summary: "#412 is ready to merge.", merge_order: [412] },
    },
  });
  const extraPanels = () => ({
    review: panelOf("review", "to review", {
      why: { 431: "approved by manki-review, self-reviewed", 427: "approved by manki-review, self-reviewed at its head" },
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
      link: { url: "https://ci.example.com/acme/rocket/nightly", label: "Open the nightly run" },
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
    snap.summary.verdict = snap.summary.verdict.map(seg =>
      seg.label === "ready to merge" ? Object.assign({}, seg, { n: ready.length, tone: ready.length ? "ok" : "idle" }) : seg);
    Object.assign(snap.panels.github.data, { verdict: mode, required_checks: [] });
    const passed = mode === "checks" ? "passed its checks" : "is up for review";
    const after = mode === "checks" ? "its checks run again on the rebased branch" : "it needs a fresh look after that";
    snap.items = snap.items.filter(i => i.kind !== "pr" || !/conflicts/.test(i.title));
    for (const p of snap.pulls.filter(p => p.bucket === "green" && p.mergeable === "CONFLICTING")) {
      snap.items.unshift({ key: `pr-${p.number}`, severity: "stuck", kind: "pr", rank: 3,
        title: `#${p.number} ${passed} but conflicts with ${p.base}`,
        why: `${p.base} moved underneath it. It cannot be merged until the conflict is resolved, and ${after}.`,
        since: p.updated_ts, meta: p.title, command: null, url: p.url });
    }
  };

  if (calm) {
    const lanes = {
      dir: "/tmp/build-slots", exists: true, total: 4, reserve: 1,
      long_hold_seconds: 1800, slow_wait_seconds: 600,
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
              long_hold_seconds: 180, slow_wait_seconds: 60, name: "analyzer lanes",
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
          cores: 12, load_per_core: 1.53, pressure: "normal",
          level: "informational", level_reason: "Machine healthy: load 18 on 12 cores, memory normal.",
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
          remnant_count: 1, remnant_rss_mb: 382, remnant_pids: [8199],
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
          repo: "acme/rocket", trunk: "main", count: 3, loading: false, stale_days: 30, behind_warn: 25,
        }, { ttl: 120, ts: ago(20) }),
      },
      summary: {
        verdict: [
          { tone: "ok", n: null, label: "nothing is stuck", sub: null, sub_since: null },
          { tone: "ok", n: 2, label: "ready to merge", sub: null, sub_since: null },
          { tone: "idle", n: null, label: "nobody is waiting", sub: null, sub_since: null },
          { tone: "accent", n: 1, label: "of 4 lanes running", sub: null, sub_since: null },
          { tone: "idle", n: 2, label: "building outside the cap", sub: null, sub_since: null },
        ],
        stuck: [], ready: [412, 409], lanes_running: 1, lanes_total: 4, waiting: 0, unslotted: 2,
      },
      items: [
        { key: "processes-remnants", severity: "attention", kind: "process", rank: 16,
          title: "1 idle leftover is holding 382 MB",
          why: "Each one is idle and has lost the caller that was waiting on it, so nothing will collect its output. Killing them frees the memory and affects nothing else.",
          since: null, meta: "health-check", command: "kill 8199", url: null },
      ],
      worktrees, pulls,
      branch_prs: Object.fromEntries(pulls.filter(p => p.branch).map(p => [p.branch, { number: p.number, url: p.url, title: p.title }])),
    };
    return configured(Object.assign(snap, extras(), { panels: Object.assign(snap.panels, extraPanels()) }));
  }

  const lanes = {
    dir: "/tmp/build-slots", exists: true, total: 4, reserve: 1,
    long_hold_seconds: 1800, slow_wait_seconds: 600,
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

  const items = [
    { key: "processes-unslotted", severity: "stuck", kind: "process", rank: 4,
      title: "5 builds are running outside the cap while the machine struggles",
      why: "These builds hold no lane, so the cap never saw them and the lanes above read calm while they run. Machine overloaded: load 499 on 12 cores and memory pressure is critical. Uncapped builds are using about 4 of the 12 cores and holding 7.0 GB.",
      since: null, meta: "streaming-export, cache-warmup, event-replay, audit-log, node",
      command: "ps -Aww -o pid,ppid,pcpu,rss,command | sort -k3 -rn | head -20", url: null },
    { key: "analyzer-lanes-lane-1-long", severity: "stuck", kind: "lane", rank: 5,
      title: "Lane 1 of analyzer lanes is over budget and nothing in it is running",
      why: "pid 44120 is past this pool's 3m mark and its whole process tree (2 process(es)) is using 0.0% CPU, with 4s of CPU time in total. That is what a wedged build looks like rather than a slow one. The deepest idle process under it is node (pid 44133), which is the one to kill: killing the wrapper holding the lane would leak the lane instead of freeing it.",
      since: ago(m(6) + 12),
      meta: "node node_modules/.bin/eslint --format=unix web/src",
      command: "kill 44133", url: null },
    { key: "lane-2-long", severity: "stuck", kind: "lane", rank: 5,
      title: "Lane 2 is over budget and nothing in it is running",
      why: "pid 39880 is past this pool's 30m mark and its whole process tree (3 process(es)) is using 0.0% CPU, with 31s of CPU time in total. That is what a wedged build looks like rather than a slow one. The deepest idle process under it is sccache (pid 41902), which is the one to kill: killing the wrapper holding the lane would leak the lane instead of freeing it.",
      since: ago(m(41) + 30),
      meta: "sccache /Users/dev/.rustup/bin/rustc --crate-name rocket_core",
      command: "kill 41902", url: null },
    { key: "gate-ci-cache-keys", severity: "stuck", kind: "gate", rank: 1,
      title: "The gate in ci-cache-keys is red",
      why: "the `lint` gate exited 1", since: null, meta: "fix/ci-cache-keys",
      command: "bash scripts/check-gates.sh --dir " + wt("ci-cache-keys") + " test lint", url: null },
    { key: "lease-databases-3", severity: "stuck", kind: "lease", rank: 2,
      title: "A databases lease is held by a process that is gone",
      why: "3 is leased to pid 29551, which is not running. Until it is released the device is unavailable to everything else.",
      since: ago(h(3) + m(12)), meta: null,
      command: "bash scripts/db-pool.sh release --slot 3", url: null },
    { key: "pr-356", severity: "stuck", kind: "pr", rank: 3,
      title: "#356 passed its gate but conflicts with main",
      why: "main moved underneath it. It cannot be merged until the conflict is resolved, and the gate has to run again after that.",
      since: ago(d(38)), meta: "feat(search): typo-tolerant search",
      command: "git -C " + wt("fuzzy-search") + " rebase origin/main", url: "#" },
    { key: "prrun-feat/tenant-accounts", severity: "stuck", kind: "prrun", rank: 4,
      title: "#401 converge stopped: its base moved and now conflicts with it",
      why: "Rebase the branch onto its base and resolve the conflict, then start a fresh converge rather than resuming this one.",
      since: ago(h(2) + m(20)), meta: null, command: null, url: "#" },
    { key: "lane-3", severity: "attention", kind: "lane", rank: 10,
      title: "Lane 3 is held by a process that is gone",
      why: "pid 31022 exited without releasing it. The next build to ask for a lane reclaims it automatically, so this only costs while nothing is building.",
      since: ago(m(41) + 5), meta: "cargo-release · tenant-accounts", command: null, url: null },
    { key: "waiter-40218", severity: "attention", kind: "queue", rank: 12,
      title: "make check has been waiting for a lane",
      why: "pid 40218 is number 1 in the queue at high priority.",
      since: ago(m(12) + 40), meta: "fix/ui-sidebar-width", command: null, url: null },
    { key: "gate-stale-tenant-accounts", severity: "attention", kind: "gate", rank: 14,
      title: "The gate artifact in tenant-accounts no longer matches the tree",
      why: "the `test` gate is stale: it ran 19 commits ago. A stale artifact is not a pass.",
      since: null, meta: "feat/tenant-accounts",
      command: "make check   # in " + wt("tenant-accounts"), url: "#" },
    { key: "processes-remnants", severity: "attention", kind: "process", rank: 16,
      title: "2 idle leftovers are holding 900 MB",
      why: "Each one is idle and has lost the caller that was waiting on it, so nothing will collect its output. Killing them frees the memory and affects nothing else.",
      since: null, meta: "rustc, health-check", command: "kill 61880 61989", url: null },
    { key: "pr-idle-348", severity: "attention", kind: "pr", rank: 30,
      title: "#348 has not moved in 44 days",
      why: "190 commits behind main, conflicts with trunk", since: ago(d(44)),
      meta: "fix(web): narrow screens — width caps + modal cleanup", command: null, url: "#" },
  ];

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
      accounts: panelOf("accounts", "Claude accounts", {
        active: "one", refreshing: false, accounts: [
          { name: "one", logged_in: true, active: true, email: "one@example.com", plan: "Max 20x",
            limits: { updated_at: ago(m(2)), seven_day: { used_percentage: 40, resets_at: NOW + d(4) + h(3) } } },
          { name: "two", logged_in: true, active: false, email: "two@example.com", plan: "Max 5x",
            limits: { updated_at: ago(m(6)), seven_day: { used_percentage: 22, resets_at: NOW + d(3) + h(20) } } },
          { name: "three", logged_in: true, active: false, email: "three@example.com", plan: "Pro",
            limits: { updated_at: ago(m(48)), seven_day: { used_percentage: 71, resets_at: NOW + d(1) + h(2) } } },
          { name: "four", logged_in: false, active: false, email: "", plan: "", limits: null },
          { name: "five", logged_in: true, active: false, email: "five@example.com", plan: "Max 20x",
            probe_failed_at: ago(h(3)), limits: { updated_at: ago(h(3)), seven_day: { used_percentage: 10, resets_at: NOW + d(2) } } },
        ],
        codex: { plan_type: "plus", checking: false, check_failed: null,
          limits: { updated_at: ago(m(9)), seven_day: { used_percentage: 63, resets_at: NOW + d(2) + h(5) } } },
      }),
      lanes: panelOf("lanes", "build lanes", lanes, { ttl: 1 }),
      lanes_extra: {
        name: "lanes_extra", title: "other lane pools", present: true, ok: true, ts: ago(3),
        stale: false, error: null, data: [
          panelOf("pool:lanes:analyzer lanes", "analyzer lanes", {
            dir: "/tmp/build-slots-analyzer", exists: true, total: 2, reserve: 0,
            long_hold_seconds: 180, slow_wait_seconds: 60, name: "analyzer lanes",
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
        cores: 12, load_per_core: 41.6, pressure: "critical",
        level: "alarm",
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
          outside(76436, "rustc", 44, 704, "audit-log", 1,
            "rustc --crate-name serde_derive --edition=2021"),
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
        remnant_count: 2, remnant_rss_mb: 900, remnant_pids: [61880, 61989],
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
        repo: "acme/rocket", trunk: "main", count: 10, loading: false, stale_days: 30, behind_warn: 25,
      }, { ttl: 120, ts: ago(310), stale: true, ok: false,
           error: "gh pr list: HTTP 401: Bad credentials" }),
    },
    summary: {
      verdict: [
        { tone: "bad", n: 4, label: "stuck", sub: null, sub_since: null },
        { tone: "ok", n: 2, label: "ready to merge", sub: null, sub_since: null },
        { tone: "warn", n: 3, label: "waiting", sub: "worst", sub_since: ago(m(12) + 40) },
        { tone: "accent", n: 2, label: "of 4 lanes running", sub: null, sub_since: null },
        { tone: "bad", n: 5, label: "building outside the cap", sub: null, sub_since: null },
        { tone: "idle", n: null, label: "2/2 analyzer lanes busy", sub: "1 waiting", sub_since: null },
      ],
      stuck: ["processes-unslotted", "lane-2-long", "gate-ci-cache-keys", "lease-databases-3", "pr-356"],
      ready: [412, 409], lanes_running: 2, lanes_total: 3, waiting: 3, unslotted: 9,
    },
    items, worktrees, pulls,
    // Built as the snapshot builds it, so the shape cannot drift.
    branch_prs: Object.fromEntries(pulls.filter(p => p.branch).map(p => [p.branch, { number: p.number, url: p.url, title: p.title }])),
    todos: [
      work("1a2b3c4d5e6f", "Send rate-limit headers from the public API", { started_at: ago(m(18)), running: true }),
      work("2b3c4d5e6f70", "Add a health check endpoint for the load balancer", { started_at: ago(m(41)), running: true }),
      work("3c4d5e6f7081", "Invoice export: write the CSV rows", { started_at: ago(h(2)), running: true }),
      work("4d5e6f708192", "Find the slow queries behind the search page", { started_at: ago(h(26)) }),
      work("5e6f708192a3", "Let the invoice PDF follow dark mode", { model: "opus" }),
    ],
    // What `/api/workflow` would answer. The invoice card opened #415, so it is drawn on that card.
    workflow_api: {
      workflow: {
        415: { work_session: "running" },
        401: { converge: { stage: "converge", stop: "base-conflict", running: false, stale: false,
                           moved: false, at: ago(h(2) + m(20)) } },
      },
      work_folded: { "3c4d5e6f7081": "415" },
      work_attention: { "2b3c4d5e6f70": ago(m(6)) },
      work_waits: {
        "1a2b3c4d5e6f": { plan: true },
        "4d5e6f708192": { verdict: "failed", detail: "the `lint` gate exited 1" },
      },
      busy: [], pins: [],
    },
  };
  return configured(Object.assign(snap, extras(), { panels: Object.assign(snap.panels, extraPanels()) }));
}
