"use strict";

// ---------------------------------------------------------------------------
// The bundled fixture. It exists so the page can be styled, screenshotted and
// reviewed without a live machine, and it is the only place a scenario switch
// exists: the live board shows whatever the machine is actually doing.
// ---------------------------------------------------------------------------
function makeFixture(calm) {
  const NOW = Date.parse("2026-07-26T14:32:10+10:00") / 1000;
  const ago = s => NOW - s;
  const m = n => n * 60, h = n => n * 3600, d = n => n * 86400;
  const wt = p => `/Users/dev/repo/.claude/worktrees/${p}`;

  const project = {
    name: "patchly", root: "/Users/dev/repo", config: "/Users/dev/repo/.board.toml",
    repo: "patchly-gold/patchly", trunk: "dev",
    accent: { day: "#506b3d", night: "#85aa5d" },
  };
  const panelOf = (name, title, data, extra) => Object.assign(
    { name, title, present: true, ok: true, ts: ago(3), stale: false, error: null, reason: null, ttl: 15, data },
    extra || {});

  if (calm) {
    const lanes = {
      dir: "/tmp/build-slots", exists: true, total: 4, reserve: 1,
      long_hold_seconds: 1800, slow_wait_seconds: 600,
      slots: [
        { n: 1, occupied: true, pid: 41220, since: ago(m(2) + 5), label: "cargo-test", worktree: wt("coverage-pyramid"),
          branch: "fix/coverage-pyramid-invalidate", alive: true, reserved: false, malformed: null },
        { n: 2, occupied: false, pid: null, since: null, label: null, worktree: null, branch: null, alive: null, reserved: false, malformed: null },
        { n: 3, occupied: false, pid: null, since: null, label: null, worktree: null, branch: null, alive: null, reserved: false, malformed: null },
        { n: 4, occupied: false, pid: null, since: null, label: null, worktree: null, branch: null, alive: null, reserved: true, malformed: null },
      ],
      waiters: [],
      control: { reprioritize: true, path: "scripts/build-slot.sh" },
    };
    const worktrees = [
      { path: wt("coverage-pyramid"), name: "coverage-pyramid", head: "a1", branch: "fix/coverage-pyramid-invalidate",
        detached: false, ahead: 2, behind: 0, dirty: false, tree_hash: "aa", gates: [],
        verdict: "verified", verdict_detail: "the `ios` gate passed on this exact tree" },
      { path: wt("stack-opacity-lock"), name: "stack-opacity-lock", head: "b2", branch: "feat/stack-layer-opacity-lock",
        detached: false, ahead: 3, behind: 1, dirty: false, tree_hash: "bb", gates: [],
        verdict: "verified", verdict_detail: "the `ios` gate passed on this exact tree" },
    ];
    const pulls = [
      { number: 2869, title: "fix: rebuild the coverage pyramid on a filter change", branch: "fix/coverage-pyramid-invalidate",
        url: "#", draft: false, updated_ts: ago(h(3)), additions: 212, deletions: 48, labels: ["core"],
        mergeable: "MERGEABLE", behind_trunk: 0, worktree: wt("coverage-pyramid"), verdict: "verified",
        verdict_detail: "the `ios` gate passed on this exact tree", bucket: "green", checks: "none" },
      { number: 2866, title: "feat: per-layer opacity lock survives a restart", branch: "feat/stack-layer-opacity-lock",
        url: "#", draft: false, updated_ts: ago(h(9)), additions: 640, deletions: 121, labels: ["ios", "core"],
        mergeable: "MERGEABLE", behind_trunk: 1, worktree: wt("stack-opacity-lock"), verdict: "verified",
        verdict_detail: "the `ios` gate passed on this exact tree", bucket: "green", checks: "none" },
      { number: 2871, title: "feat(android): map Tools port — PR 2, layer rows", branch: "feat/android-map-tools-layers",
        url: "#", draft: false, updated_ts: ago(m(40)), additions: 770, deletions: 33, labels: ["android"],
        mergeable: "MERGEABLE", behind_trunk: 0, worktree: null, verdict: "no_worktree",
        verdict_detail: "there is no local worktree on this branch, so its gate state is unknown",
        bucket: "active", checks: "none" },
    ];
    return {
      now: NOW, project,
      capabilities: {
      reprioritize: lanes.control, checks_are_authoritative: false,
      // Per queue: the control script knows its default pool and has no way to
      // name the analyzer one, so that queue is offered no buttons at all.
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
            { pid: 5012, ppid: 1, name: "cargo", command: "cargo check -p patchly-core",
              cpu: 41.0, rss_mb: 210, own_cpu: 3.0, processes: 3, slotted: false, slot: null,
              worktree: "layer-name-budget", matched: "cargo",
              activity: "active", age_seconds: m(2) },
            { pid: 7767, ppid: 1, name: "rustc", command: "rustc --crate-name patchly_core",
              cpu: 22.0, rss_mb: 96, own_cpu: 22.0, processes: 1, slotted: false, slot: null,
              worktree: "zoom-perf-diag", matched: "rustc",
              activity: "active", age_seconds: m(1) },
            { pid: 8120, ppid: 1, name: "java",
              command: "java ... org.gradle.launcher.daemon.bootstrap.GradleDaemon 8.14",
              cpu: 0.6, rss_mb: 640, own_cpu: 0.6, processes: 1, slotted: false, slot: null,
              worktree: null, matched: "java GradleDaemon",
              activity: "daemon", age_seconds: h(6) },
            { pid: 8140, ppid: 1, name: "java",
              command: "java ... org.jetbrains.kotlin.daemon.KotlinCompileDaemon",
              cpu: 0.2, rss_mb: 412, own_cpu: 0.2, processes: 1, slotted: false, slot: null,
              worktree: null, matched: "java KotlinCompileDaemon",
              activity: "daemon", age_seconds: h(6) },
            { pid: 8199, ppid: 1, name: "rustc", command: "rustc --crate-name patchly_store",
              cpu: 0.0, rss_mb: 382, own_cpu: 0.0, processes: 1, slotted: false, slot: null,
              worktree: "watercourse-tap", matched: "rustc",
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
            panelOf("pool:simulators", "simulators", {
              dir: "/tmp/sim-pool", exists: true, key: "udid", fields: ["pid", "epoch", "worktree"],
              leases: [{ key: "B41C9E02-0000-4E4E-9C2A-3D9B21C0FF11", owner: 41220, since: ago(m(2)),
                alive: true, extra: { worktree: wt("coverage-pyramid") }, malformed: null }],
            }, { ttl: 1 }),
            panelOf("pool:emulators", "emulators", {
              dir: "/tmp/emu-pool", exists: true, key: "slot", fields: ["pid", "epoch"], leases: [],
            }, { ttl: 1 }),
          ],
        },
        worktrees: panelOf("worktrees", "worktrees & gate state", {
          count: 2, gates: ["ios", "hooks"], gate_dir: ".gate-runs", fetch_age: m(11),
          trunk_ref: "origin/dev", ahead_behind_error: null, cleanliness_pending: 0,
        }),
        github: panelOf("github", "merge queue", {
          repo: "patchly-gold/patchly", trunk: "dev", count: 3, loading: false, stale_days: 30, behind_warn: 25,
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
        stuck: [], ready: [2869, 2866], lanes_running: 1, lanes_total: 4, waiting: 0, unslotted: 2,
      },
      items: [
        // Even a calm machine leaves the odd corpse behind. It is worth a nudge
        // with the command to clear it, and nothing louder.
        { key: "processes-remnants", severity: "attention", kind: "process", rank: 16,
          title: "1 idle leftover is holding 382 MB",
          why: "Each one is idle and has lost the caller that was waiting on it, so nothing will collect its output. Killing them frees the memory and affects nothing else.",
          since: null, meta: "watercourse-tap", command: "kill 8199", url: null },
      ],
      worktrees, pulls,
      branch_prs: Object.fromEntries(pulls.filter(p => p.branch).map(p => [p.branch, { number: p.number, url: p.url, title: p.title }])),
    };
  }

  const lanes = {
    dir: "/tmp/build-slots", exists: true, total: 4, reserve: 1,
    long_hold_seconds: 1800, slow_wait_seconds: 600,
    slots: [
      // A label as long as the ones real builds carry, so the fixture exercises
      // a lane row that has more to say than one line holds.
      { n: 1, occupied: true, pid: 38104, since: ago(m(14) + 22),
        label: "gradle compile for testDebugUnitTest lintDebug", worktree: wt("map-tools-port-pr2"),
        branch: "feat/android-map-tools-layers", alive: true, reserved: false, malformed: null },
      { n: 2, occupied: true, pid: 39880, since: ago(m(41) + 30), label: "ios-xcframework", worktree: wt("coverage-pyramid"),
        branch: "fix/coverage-pyramid-invalidate", alive: true, reserved: false, malformed: null },
      { n: 3, occupied: true, pid: 31022, since: ago(m(41) + 5), label: "ios-xcframework", worktree: wt("nz-region-model"),
        branch: "feat/nz-country-subregion", alive: false, reserved: false, malformed: null },
      { n: 4, occupied: false, pid: null, since: null, label: null, worktree: null, branch: null, alive: null, reserved: true, malformed: null },
    ],
    waiters: [
      { pid: 40218, arrival: ago(m(12) + 40), label: "just gate", priority: "high", worktree: wt("stack-opacity-lock"),
        branch: "feat/stack-layer-opacity-lock", cap: 3, alive: true, format_version: 2, rank: 1, malformed: null },
      { pid: 40301, arrival: ago(m(6) + 12), label: "ktlint", priority: "normal", worktree: wt("android-settings-port"),
        branch: "feat/android-settings-port", cap: 3, alive: true, format_version: 2, rank: 2, malformed: null },
      { pid: 40355, arrival: ago(m(1) + 55), label: "android-build", priority: "normal", worktree: wt("emu-pool-profiles"),
        branch: "fix/emu-pool-small-profile", cap: 3, alive: true, format_version: 1, rank: 3, malformed: null,
        cap_note: "sees only 3 of 4 lanes (its own cap)" },
      // A ticket caught mid-write: it has a pid and nothing else to say about
      // where the build came from, which the row states rather than leaves blank.
      { pid: 40402, arrival: ago(m(1) + 10), label: "gradle compile for testDebugUnitTest lintDebug",
        priority: "normal", worktree: null, branch: null, cap: 3, alive: true,
        format_version: 2, rank: 4, malformed: null },
    ],
    control: { reprioritize: true, path: "scripts/build-slot.sh" },
  };

  const worktrees = [
    { path: wt("emu-pool-profiles"), name: "emu-pool-profiles", head: "e1", branch: "fix/emu-pool-small-profile",
      detached: false, ahead: 1, behind: 0, dirty: false, tree_hash: "e1", gates: [],
      verdict: "failed", verdict_detail: "the `hooks` gate exited 1" },
    { path: wt("nz-region-model"), name: "nz-region-model", head: "n1", branch: "feat/nz-country-subregion",
      detached: false, ahead: 11, behind: 19, dirty: false, tree_hash: "n1", gates: [],
      verdict: "stale", verdict_detail: "the `ios` gate is stale: it ran 19 commits ago" },
    { path: wt("android-settings-port"), name: "android-settings-port", head: "s1", branch: "feat/android-settings-port",
      detached: false, ahead: 7, behind: 41, dirty: false, tree_hash: "s1", gates: [],
      verdict: "skipped", verdict_detail: "the `hooks` gate passed but skipped 3 hook(s): cargo clippy, cargo test, ktlint" },
    { path: wt("coverage-pyramid"), name: "coverage-pyramid", head: "c1", branch: "fix/coverage-pyramid-invalidate",
      detached: false, ahead: 2, behind: 0, dirty: false, tree_hash: "c1", gates: [],
      verdict: "verified", verdict_detail: "the `ios` gate passed on this exact tree" },
    { path: wt("stack-opacity-lock"), name: "stack-opacity-lock", head: "k1", branch: "feat/stack-layer-opacity-lock",
      detached: false, ahead: 3, behind: 6, dirty: false, tree_hash: "k1", gates: [],
      verdict: "verified", verdict_detail: "the `ios` gate passed on this exact tree" },
    { path: wt("map-tools-port-pr2"), name: "map-tools-port-pr2", head: "m1", branch: "feat/android-map-tools-layers",
      detached: false, ahead: 4, behind: 2, dirty: true, tree_hash: null, gates: [],
      verdict: "unverified", verdict_detail: "the worktree has uncommitted changes, and the gates refuse a dirty tree" },
    { path: wt("gazetteer-search"), name: "gazetteer-search", head: "g1", branch: "feat/offline-gazetteer-search",
      detached: false, ahead: 9, behind: 74, dirty: false, tree_hash: "g1", gates: [],
      verdict: "unverified", verdict_detail: "no `ios` gate has been recorded" },
    { path: wt("android-tier3-floor"), name: "android-tier3-floor", head: "t1", branch: "fix/android-tier3-width-caps",
      detached: false, ahead: 0, behind: 190, dirty: null, tree_hash: null, gates: [],
      verdict: "unverified", verdict_detail: "the worktree's cleanliness has not been read yet" },
  ];

  const outside = (pid, name, cpu, rss, worktree, procs, command, activity, age) => ({
    pid, ppid: 1, name, command, cpu, rss_mb: rss, own_cpu: cpu, processes: procs,
    slotted: false, slot: null, worktree, matched: name,
    activity: activity || "active", age_seconds: age == null ? m(9) : age,
  });

  const pr = (number, title, branch, over) => Object.assign({
    number, title, branch, url: "#", draft: false, author: "dev",
    updated_ts: ago(d(1)), additions: 100, deletions: 20, labels: [],
    mergeable: "MERGEABLE", behind_trunk: 0, worktree: null,
    head_sha: `${number}a7c3e91f0b4d2e6c8a1f5b3d9e0c7a2b4f6d8e1c`.slice(0, 40),
    verdict: "unverified", verdict_detail: "no `ios` gate has been recorded",
    bucket: "active", checks: "none", checks_detail: null,
  }, over);

  const pulls = [
    pr(2869, "fix: rebuild the coverage pyramid on a filter change", "fix/coverage-pyramid-invalidate", {
      updated_ts: ago(h(5)), additions: 212, deletions: 48, labels: ["core"], behind_trunk: 0,
      worktree: wt("coverage-pyramid"), verdict: "verified",
      verdict_detail: "the `ios` gate passed on this exact tree", bucket: "green" }),
    pr(2866, "feat: per-layer opacity lock survives a restart", "feat/stack-layer-opacity-lock", {
      updated_ts: ago(d(2)), additions: 640, deletions: 121, labels: ["ios", "core"], behind_trunk: 6,
      worktree: wt("stack-opacity-lock"), verdict: "verified",
      verdict_detail: "the `ios` gate passed on this exact tree", bucket: "green" }),
    pr(2858, "feat(android): port the Settings screens", "feat/android-settings-port", {
      updated_ts: ago(d(4)), additions: 1880, deletions: 96, labels: ["android"], behind_trunk: 41,
      worktree: wt("android-settings-port"), verdict: "skipped",
      verdict_detail: "the `hooks` gate passed but skipped 3 hook(s): cargo clippy, cargo test, ktlint",
      bucket: "active" }),
    pr(2844, "feat: generalize LibraryState to country/sub-region", "feat/nz-country-subregion", {
      updated_ts: ago(d(6)), additions: 930, deletions: 402, labels: ["core", "ios", "android"],
      behind_trunk: 19, mergeable: "CONFLICTING", worktree: wt("nz-region-model"), verdict: "stale",
      verdict_detail: "the `ios` gate is stale: it ran 19 commits ago", bucket: "active" }),
    pr(2871, "feat(android): map Tools port — PR 2, layer rows", "feat/android-map-tools-layers", {
      updated_ts: ago(m(6)), additions: 770, deletions: 33, labels: ["android"], behind_trunk: 2,
      worktree: wt("map-tools-port-pr2"), verdict: "unverified",
      verdict_detail: "the worktree has uncommitted changes, and the gates refuse a dirty tree",
      bucket: "active", checks: "running" }),
    pr(2867, "refactor: fold live coverage into the tile pyramid", "refactor/live-coverage-fold", {
      updated_ts: ago(d(1)), additions: 304, deletions: 288, labels: ["core"], behind_trunk: 9,
      mergeable: "UNKNOWN", bucket: "active" }),
    pr(2853, "feat(pipeline): WA historic tenement whole-table re-extract", "feat/wa-historic-reextract", {
      updated_ts: ago(d(3)), additions: 412, deletions: 60, behind_trunk: null, bucket: "active" }),
    pr(2701, "feat: offline gazetteer place-name search", "feat/offline-gazetteer-search", {
      updated_ts: ago(d(38)), additions: 2140, deletions: 310, labels: ["core", "ios"], behind_trunk: 74,
      mergeable: "CONFLICTING", worktree: wt("gazetteer-search"), bucket: "stale" }),
    pr(2689, "fix(android): Tier 3 floor — width caps + sheet unification", "fix/android-tier3-width-caps", {
      updated_ts: ago(d(44)), additions: 880, deletions: 240, labels: ["android"], behind_trunk: 190,
      mergeable: "CONFLICTING", worktree: wt("android-tier3-floor"), bucket: "stale" }),
    pr(2611, "feat: shapes — freehand polygon draw", "feat/shapes-freehand-draw", {
      updated_ts: ago(d(51)), additions: 1620, deletions: 84, labels: ["ios", "core"], behind_trunk: 280,
      mergeable: "CONFLICTING", bucket: "stale" }),
  ];

  const items = [
    { key: "processes-unslotted", severity: "stuck", kind: "process", rank: 4,
      title: "5 builds are running outside the cap while the machine struggles",
      why: "These builds hold no lane, so the cap never saw them and the lanes above read calm while they run. Machine overloaded: load 499 on 12 cores and memory pressure is critical. Uncapped builds are using about 4 of the 12 cores and holding 7.0 GB.",
      since: null, meta: "binary-tile-payload, frame-hitch, incremental-absorb, overview-detail-guard, tippecanoe",
      command: "ps -Aww -o pid,ppid,pcpu,rss,command | sort -k3 -rn | head -20", url: null },
    { key: "analyzer-lanes-lane-1-long", severity: "stuck", kind: "lane", rank: 5,
      title: "Lane 1 of analyzer lanes is over budget and nothing in it is running",
      why: "pid 44120 is past this pool's 3m mark and its whole process tree (2 process(es)) is using 0.0% CPU, with 4s of CPU time in total. That is what a wedged build looks like rather than a slow one. The deepest idle process under it is java (pid 44133), which is the one to kill: killing the wrapper holding the lane would leak the lane instead of freeing it.",
      since: ago(m(6) + 12),
      meta: "java -jar ktlint.jar --reporter=plain apps/android",
      command: "kill 44133", url: null },
    { key: "lane-2-long", severity: "stuck", kind: "lane", rank: 5,
      title: "Lane 2 is over budget and nothing in it is running",
      why: "pid 39880 is past this pool's 30m mark and its whole process tree (3 process(es)) is using 0.0% CPU, with 31s of CPU time in total. That is what a wedged build looks like rather than a slow one. The deepest idle process under it is sccache (pid 41902), which is the one to kill: killing the wrapper holding the lane would leak the lane instead of freeing it.",
      since: ago(m(41) + 30),
      meta: "sccache /Users/dev/.rustup/bin/rustc --crate-name patchly_core",
      command: "kill 41902", url: null },
    { key: "gate-emu-pool-profiles", severity: "stuck", kind: "gate", rank: 1,
      title: "The gate in emu-pool-profiles is red",
      why: "the `hooks` gate exited 1", since: null, meta: "fix/emu-pool-small-profile",
      command: "bash scripts/gate-verify.sh --dir " + wt("emu-pool-profiles") + " ios hooks", url: null },
    { key: "lease-emulators-3", severity: "stuck", kind: "lease", rank: 2,
      title: "An emulators lease is held by a process that is gone",
      why: "3 is leased to pid 29551, which is not running. Until it is released the device is unavailable to everything else.",
      since: ago(h(3) + m(12)), meta: null,
      command: "bash scripts/emu-pool.sh release --slot 3", url: null },
    { key: "pr-2701", severity: "stuck", kind: "pr", rank: 3,
      title: "#2701 passed its gate but conflicts with dev",
      why: "the gate ran and passed, then trunk moved underneath it. It cannot be merged until the conflict is resolved, and the gate has to run again after that.",
      since: ago(d(38)), meta: "feat: offline gazetteer place-name search",
      command: "git -C " + wt("gazetteer-search") + " rebase origin/dev", url: "#" },
    { key: "lane-3", severity: "attention", kind: "lane", rank: 10,
      title: "Lane 3 is held by a process that is gone",
      why: "pid 31022 exited without releasing it. The next build to ask for a lane reclaims it automatically, so this only costs while nothing is building.",
      since: ago(m(41) + 5), meta: "ios-xcframework · nz-region-model", command: null, url: null },
    { key: "waiter-40218", severity: "attention", kind: "queue", rank: 12,
      title: "just gate has been waiting for a lane",
      why: "pid 40218 is number 1 in the queue at high priority.",
      since: ago(m(12) + 40), meta: "feat/stack-layer-opacity-lock", command: null, url: null },
    { key: "gate-stale-nz-region-model", severity: "attention", kind: "gate", rank: 14,
      title: "The gate artifact in nz-region-model no longer matches the tree",
      why: "the `ios` gate is stale: it ran 19 commits ago. A stale artifact is not a pass.",
      since: null, meta: "feat/nz-country-subregion",
      command: "just gate   # in " + wt("nz-region-model"), url: "#" },
    { key: "processes-remnants", severity: "attention", kind: "process", rank: 16,
      title: "2 idle leftovers are holding 900 MB",
      why: "Each one is idle and has lost the caller that was waiting on it, so nothing will collect its output. Killing them frees the memory and affects nothing else.",
      since: null, meta: "rustc, watercourse-tap", command: "kill 61880 61989", url: null },
    { key: "pr-idle-2689", severity: "attention", kind: "pr", rank: 30,
      title: "#2689 has not moved in 44 days",
      why: "190 commits behind dev, conflicts with trunk", since: ago(d(44)),
      meta: "fix(android): Tier 3 floor — width caps + sheet unification", command: null, url: "#" },
  ];

  return {
    now: NOW, project,
    capabilities: {
      reprioritize: lanes.control, checks_are_authoritative: false,
      // Per queue: the control script knows its default pool and has no way to
      // name the analyzer one, so that queue is offered no buttons at all.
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
      }),
      lanes: panelOf("lanes", "build lanes", lanes, { ttl: 1 }),
      lanes_extra: {
        name: "lanes_extra", title: "other lane pools", present: true, ok: true, ts: ago(3),
        stale: false, error: null, data: [
          panelOf("pool:lanes:analyzer lanes", "analyzer lanes", {
            dir: "/tmp/build-slots-analyzer", exists: true, total: 2, reserve: 0,
            long_hold_seconds: 180, slow_wait_seconds: 60, name: "analyzer lanes",
            slots: [
              // A lint that finished its work and never released: alive, idle,
              // and past a mark measured in minutes rather than half an hour.
              { n: 1, occupied: true, pid: 44120, since: ago(m(6) + 12), label: "ktlint",
                worktree: wt("android-settings-port"), branch: "feat/android-settings-port",
                alive: true, reserved: false, malformed: null },
              { n: 2, occupied: true, pid: 44177, since: ago(41), label: "detekt",
                worktree: wt("map-tools-port-pr2"), branch: "feat/android-map-tools-layers",
                alive: true, reserved: false, malformed: null },
            ],
            waiters: [
              { pid: 44201, arrival: ago(28), label: "ktlint", priority: "normal",
                worktree: wt("frame-hitch"), branch: "fix/frame-hitch-zoom", cap: 2, alive: true,
                format_version: 2, rank: 1, malformed: null },
            ],
            // The control script has no way to name this pool, so the board
            // offers no buttons and says why rather than posting a guess.
            control: {
              reprioritize: false,
              reason: "this pool is not the control script's default and the board has not been told how to name it (`control_pool`)",
              path: "scripts/build-slot.sh",
            },
            typical: { ktlint: { median: 38, low: 31, high: 52, count: 8, broad: false } },
          }, { ttl: 1 }),
        ],
      },
      history: panelOf("history", "lane history", {
        path: "/tmp/build-slots/history.log", exists: true, events_read: 468, samples: 8,
        typical: {
          // Lane 1 is running well past what its label usually takes.
          "gradle compile for testDebugUnitTest lintDebug":
            { median: m(9), low: m(6), high: m(21), count: 8, broad: false },
          // ios-xcframework's holds are more than 4x apart, so it claims no single
          // number. Lane 2 is wedged anyway, so that row leads on the wedge.
          "ios-xcframework": { median: m(20), low: m(11), high: m(72), count: 6, broad: true },
          // cargo-test has only one recorded hold, so its lane makes no typical claim.
        },
      }),
      processes: panelOf("processes", "outside the lanes", {
        lanes_known: true, heavy: [], heavy_count: 12, load: [499.1, 421.0, 388.4],
        cores: 12, load_per_core: 41.6, pressure: "critical",
        level: "alarm",
        level_reason: "Machine overloaded: load 499 on 12 cores and memory pressure is critical. Uncapped builds are using about 4 of the 12 cores and holding 7.0 GB.",
        alert_unslotted: 3,
        // Five builds actually running, one daemon that lives here by design,
        // and two corpses nobody reaped: the three classes the headline has to
        // keep apart.
        unslotted: [
          outside(42711, "cargo", 118, 1840, "frame-hitch", 14,
            "cargo clippy --workspace --all-targets -- -D warnings"),
          outside(40437, "cargo", 96, 1512, "incremental-absorb", 11,
            "cargo test --workspace"),
          outside(89975, "patchly_store-9ea37b20", 71, 980, "binary-tile-payload", 1,
            "target/release/deps/patchly_store-9ea37b20 --ignored --nocapture import_real_export_benchmark"),
          outside(99467, "tippecanoe", 63, 2140, null, 1,
            "tippecanoe -o watercourses.mbtiles -Z6 -z14 watercourses.geojson"),
          outside(76436, "rustc", 44, 704, "overview-detail-guard", 1,
            "rustc --crate-name uniffi_bindgen --edition=2021"),
          outside(48431, "java", 0.4, 207, null, 1,
            "java ... org.jetbrains.kotlin.daemon.KotlinCompileDaemon", "daemon", h(31)),
          // The case from the report: burning two cores for the gradle build
          // holding lane 1, in a process tree no ancestry connects to it.
          outside(51204, "java", 176.0, 1980, null, 4,
            "java ... org.gradle.launcher.daemon.bootstrap.GradleDaemon 8.14", "serving", h(4)),
          outside(61880, "rustc", 0.0, 512, "watercourse-tap", 1,
            "rustc --crate-name patchly_store --edition=2024", "remnant", h(2) + m(23)),
          outside(61989, "rustc", 0.0, 388, null, 1,
            "rustc --crate-name patchly_core --edition=2024", "remnant", m(41)),
        ],
        // The user's own Studio build, shown in the reserved lane rather than
        // counted here. It is not in `unslotted` at all, by construction.
        interactive: [
          { kind: "studio", label: "Android Studio is running Gradle work", pid: 39322, cpu: 512.0,
            rss_mb: 2870, processes: 6, pids: [39322, 39410],
            command: "/Applications/Android Studio.app/Contents/jbr/Contents/Home/bin/java ... GradleDaemon 8.14" },
        ],
        interactive_unshown: 0,
        unslotted_count: 10, unslotted_cpu: 568.4, unslotted_rss_mb: 10263,
        active_count: 5, active_cpu: 392, active_rss_mb: 7176,
        daemon_count: 1, daemon_rss_mb: 207,
        serving_count: 1, serving_cpu: 176,
        remnant_count: 2, remnant_rss_mb: 900, remnant_pids: [61880, 61989],
        slotted_count: 3, patterns: [],
        // Lane 1 is working hard and past what its label usually takes. Lane 2
        // is alive and doing nothing: the sccache server died under memory
        // pressure and its client is blocked on a socket that never answers.
        // Keyed by pool: lane 1 exists in both, and they are different lanes.
        lane_activity: {
          "build lanes": {
            "1": {
              found: true, processes: 11, cpu_percent: 312.0, cpu_seconds: 1840.0,
              idle_pid: null, idle_name: null, idle_depth: 0, idle_command: null, wedged: false,
            },
            "2": {
              found: true, processes: 3, cpu_percent: 0.0, cpu_seconds: 31.2,
              idle_pid: 41902, idle_name: "sccache", idle_depth: 2,
              idle_command: "sccache /Users/dev/.rustup/bin/rustc --crate-name patchly_core",
              wedged: true,
            },
          },
          // An analyzer lane wedges the same way and is judged against its own
          // pool's three-minute mark, not the compile pool's half hour.
          "analyzer lanes": {
            "1": {
              found: true, processes: 2, cpu_percent: 0.0, cpu_seconds: 4.1,
              idle_pid: 44133, idle_name: "java", idle_depth: 1,
              idle_command: "java -jar ktlint.jar --reporter=plain apps/android",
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
          panelOf("pool:simulators", "simulators", {
            dir: "/tmp/sim-pool", exists: true, key: "udid", fields: ["pid", "epoch", "worktree"],
            leases: [
              { key: "B41C9E02-0000-4E4E-9C2A-3D9B21C0FF11", owner: 39880, since: ago(m(2) + 30), alive: true,
                extra: { worktree: wt("coverage-pyramid") }, malformed: null },
              { key: "C7A01D44-1111-4F0A-8E31-77B0C2A19E55", owner: null, since: null, alive: null,
                extra: {}, malformed: "the owner pid is unreadable" },
            ],
          }, { ttl: 1 }),
          panelOf("pool:emulators", "emulators", {
            dir: "/tmp/emu-pool", exists: true, key: "slot", fields: ["pid", "epoch"],
            leases: [
              { key: "1", owner: 38104, since: ago(m(11)), alive: true, extra: {}, malformed: null },
              { key: "3", owner: 29551, since: ago(h(3) + m(12)), alive: false, extra: {}, malformed: null },
            ],
          }, { ttl: 1 }),
        ],
      },
      worktrees: panelOf("worktrees", "worktrees & gate state", {
        count: 94, gates: ["ios", "hooks"], gate_dir: ".gate-runs", fetch_age: h(4) + m(20),
        trunk_ref: "origin/dev", ahead_behind_error: null, cleanliness_pending: 3,
      }),
      github: panelOf("github", "merge queue", {
        repo: "patchly-gold/patchly", trunk: "dev", count: 10, loading: false, stale_days: 30, behind_warn: 25,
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
      stuck: ["processes-unslotted", "lane-2-long", "gate-emu-pool-profiles", "lease-emulators-3", "pr-2701"],
      ready: [2869, 2866], lanes_running: 2, lanes_total: 3, waiting: 3, unslotted: 9,
    },
    items, worktrees, pulls,
    // Built the same way the snapshot builds it, so the fixture cannot drift
    // from the real shape.
    branch_prs: Object.fromEntries(pulls.filter(p => p.branch).map(p => [p.branch, { number: p.number, url: p.url, title: p.title }])),
  };
}
