"use strict";

// Only the server decides which keys and files this board can edit. Drafts last
// across sections so related settings can be validated and saved together.
const FILE_SECTIONS = {
  github: ["GitHub & reviews", "Choose how Pullman reads pull requests and when to flag them."],
  gates: ["Gates & checks", "Decide what counts as a passing build."],
  commands: ["Actions", "Choose commands for new tasks and pull requests."],
  devices: ["App runs", "Set the runner and the devices offered for each lane."],
  resources: ["Process alerts", "Adjust resource warnings for this board on your machine."],
};
const FILE_FIELDS = {
  "github.repo": ["general", "Repository", "GitHub owner and repository, such as mintkite/rocket."],
  "github.trunk": ["general", "Base branch", "Pull requests targeting this branch are treated as independent."],
  "github.trunk_patterns": ["general", "Other base branches", "Patterns like release-* also count as base branches."],
  "accounts.enabled": ["general", "Show agent accounts", "Show account switching and usage on this board. Manage sign-ins in Accounts."],
  "worktrees.dirty_check": ["general", "Uncommitted changes", "Check worktrees in the background or skip this scan."],
  "worktrees.cache_seconds": ["general", "Worktree refresh", "Seconds between scans of your worktrees."],
  "github.author": ["github", "Filter by author", "GitHub login to follow. Use @me for your own pull requests."],
  "github.check_noise_seconds": ["gates", "Early check failures", "Treat failures faster than this many seconds as infrastructure issues."],
  "github.required_approvers": ["github", "Required approvals", "These GitHub users must approve the latest commit before merge."],
  "github.stale_days": ["github", "Stale after", "Flag pull requests after this many days without activity."],
  "github.behind_warn": ["github", "Behind base", "Ask for a fresh gate run when the last pass is this many commits behind the base."],
  "github.limit": ["github", "Pull request limit", "Maximum number of pull requests to fetch."],
  "github.cache_seconds": ["github", "Queue refresh", "Seconds between full updates from GitHub."],
  "github.probe_seconds": ["github", "Check for changes", "Seconds between quick checks. Set to 0 to use full updates only."],
  "review.ttl": ["github", "Review reminders", "Seconds to reuse results from the review command."],
  "github.verdict": ["gates", "Build verdict", "Use GitHub checks, local gate artifacts, or skip the build verdict."],
  "github.required_checks": ["gates", "Required checks", "With GitHub checks selected, leave blank to count every check."],
  "gate.labels": ["gates", "Gate labels", "Names of the local artifacts that must pass for an artifact verdict."],
  "gate.run": ["gates", "Gate command", "Command the board uses to run the gate. Use only a command you trust."],
  "actions.preset": ["commands", "PR commands", "Choose a command set. Individual commands in the file take precedence."],
  "work.prefix": ["commands", "Task prefix", "Text added before a new task prompt, including any trailing space."],
  "converge.push": ["commands", "Push fixes", "Push after each fix or wait until the review is ready and the gate passes."],
  "trunk_red.lead": ["commands", "Automatic trunk repair", "Make a task for each breakage of the trunk, keep its session going and restart the reviews that waited."],
  "coordinator.every_minutes": ["coordinator", "Wake interval", "Minimum minutes between wakes when there is work to do."],
  "coordinator.heartbeat_minutes": ["coordinator", "Idle check-in", "Minutes to wait before waking with no new work."],
  "coordinator.health_every_minutes": ["coordinator", "Health check", "Minutes between checks for new machine alerts."],
  "coordinator.disk_alarm_gb": ["coordinator", "Low disk space", "Warn when free space falls below this many GB."],
  "coordinator.swap_alarm_gb": ["coordinator", "High swap use", "Warn when swap use exceeds this many GB."],
  "coordinator.fresh_above_tokens": ["coordinator", "Conversation limit", "Start fresh on the next wake above this token count."],
  "coordinator.fresh_when_idle_tokens": ["coordinator", "After an hour idle", "Use this token limit after an hour of silence."],
  "appruns.runner": ["devices", "Runner", "Path to the trusted script the Run button starts."],
  "appruns.ttl": ["devices", "Refresh interval", "Seconds between updates to app run status."],
  "processes.alert_unslotted": ["resources", "Builds outside lanes", "Highlight this many simultaneous builds running outside a lane."],
  "processes.alarm_rss_gb": ["resources", "Memory use", "Warn when builds outside lanes use this many GB of memory."],
  "processes.wedge_cpu_percent": ["resources", "Stalled builds", "Flag long-running lanes below this CPU percentage."],
};
function fileField(key) {
  if (FILE_FIELDS[key]) return FILE_FIELDS[key];
  const [, , lane, name] = key.split(".");
  const details = {
    preferred: ["Preferred device", "Part of a device ID to offer first before the lane has run."],
    platform: ["Platform", "Platform name passed to the runner."],
    pr_labels: ["PR labels", "Labels that suggest this lane for a pull request."],
  }[name];
  return details && ["devices", `${lane} · ${details[0]}`, details[1]];
}

function sectionKeys(id) {
  // The host takes these limits from `machine.toml`, so the board's own have no effect on this page.
  if (id === "resources" && HOST_MACHINE) return [];
  return (STATE?.settings?.configuration || []).filter(k => fileField(k)?.[0] === id);
}
function configurationKeywords(id) {
  return sectionKeys(id).map(k => k + " " + fileField(k).slice(1).join(" ")).join(" ");
}
function configurationSections() {
  return Object.entries(FILE_SECTIONS).filter(([id]) => sectionKeys(id).length)
    .map(([id, [label, blurb]]) => ({ id, label, group: "Repository", blurb, pane: () => "" }));
}

const FILE_EDIT = {
  view: null, drafts: { project: {}, personal: {} }, targets: {}, busy: false, error: "", saved: "", review: null,
};
/* Whether a configuration edit is not saved yet, also while Settings is closed. */
const filesDrafted = () => Object.values(FILE_EDIT.drafts).some(draft => Object.keys(draft).length > 0);
function fileButton(action, title, key = "", style = "linkbtn") {
  return `<button class="${style}" data-file-action="${action}" data-field="${esc(key)}"${FILE_EDIT.busy ? " disabled" : ""}>${esc(title)}</button>`;
}
function fileValue(value) {
  return Array.isArray(value) ? value.join("\n") : String(value);
}
/* Whether an override can hold `value`. The server refuses empty text except for these two keys. */
function canPin(key, value) {
  return value !== "" || key === "work.prefix" || key === "gate.run";
}
/* Drops a file's drafts, and each drafted field goes back to showing the value in force. */
function dropDrafts(scope) {
  for (const key of Object.keys(FILE_EDIT.drafts[scope])) delete FILE_EDIT.targets[key];
  FILE_EDIT.drafts[scope] = {};
}
/* Shows `key` for one file. A new override starts from the project's value, so it can be saved
   unchanged. A value the server refuses is not drafted. */
function targetFile(key, scope) {
  const { view, drafts, targets } = FILE_EDIT;
  targets[key] = scope;
  if (Object.hasOwn(view.personal, key)) return;
  const shared = view.project[key] ?? view.fields[key].default;
  if (scope === "project") {
    if (fileValue(drafts.personal[key]) === fileValue(shared)) delete drafts.personal[key];
  } else if (canPin(key, shared)) drafts.personal[key] ??= shared;
}
function fileRow(key) {
  const { view, targets, drafts } = FILE_EDIT;
  const [, label, help] = fileField(key);
  const field = view.fields[key];
  const personalOnly = field.private || !view.paths.project;
  const override = Object.hasOwn(view.personal, key);
  const scope = personalOnly ? "personal" : targets[key] || (override ? "personal" : "project");
  const shared = view.project[key] ?? field.default;
  const initial = scope === "personal" ? view.personal[key] ?? shared : shared;
  const draft = drafts[scope][key];
  const removing = draft === null && scope === "personal";
  const value = removing ? shared : draft === null ? field.default : draft ?? initial;
  const bool = typeof field.default === "boolean";
  const list = Array.isArray(field.default);
  const number = typeof field.default === "number";
  const choices = bool ? [true, false] : field.choices;
  const attr = `data-file-key="${esc(key)}" data-scope="${scope}" aria-label="${esc(label)}"${removing ? " disabled" : ""}`;
  let control;
  if (choices.length) {
    const title = x => bool ? (x ? "On" : "Off") : x || "No preset";
    control = `<select ${attr}>` + (field.default === "" && (scope === "project" || !shared) ? '<option value="">No preset</option>' : "")
      + choices.map(x => `<option value="${esc(String(x))}"${x === value ? " selected" : ""}>${esc(title(x))}</option>`).join("") + "</select>";
  } else if (list) {
    control = `<textarea rows="2" ${attr} placeholder="One per line">${esc(fileValue(value))}</textarea>`;
  } else {
    control = `<input type="${number ? "number" : "text"}"${number ? ' step="any"' : ""} ${attr} value="${esc(String(value))}">`;
  }
  const meta = [scope === "personal" ? "Only me" : "Project"];
  if (!personalOnly) {
    if (scope === "project") {
      meta.push(fileButton("personal", override ? "Edit my override" : "Override for me only", key));
      if (override) meta.push("You keep your override");
    } else meta.push(fileButton("project", "Edit project value", key));
  }
  if (scope === "personal" && override) {
    const reset = view.paths.project ? "Remove my override" : "Use default";
    meta.push(fileButton(removing ? "undo" : "remove", removing ? "Undo reset" : reset, key));
  }
  meta.push(`<code>${esc(key)}</code>`);
  return settingRow({ id: key, label, help: help + (list ? " One per line." : ""), control, meta });
}

function fileFooter() {
  const { drafts, review, view, error, saved, busy } = FILE_EDIT;
  let content = error ? `<div role="alert">${esc(error)}</div>` : esc(saved);
  if (review) {
    const diff = review.diff.map(line => `<span class="${line.startsWith("+") ? "added" : line.startsWith("-") ? "removed" : ""}">${esc(line)}</span>`).join("\n");
    const overrides = review.scope === "project" ? Object.keys(review.changes).filter(k => Object.hasOwn(view.personal, k)) : [];
    content += `<strong>${esc(view.paths[review.scope])}</strong><pre>${diff}</pre>`
      + (overrides.length ? `Your personal values still apply for ${esc(overrides.join(", "))}. ` : "")
      + `Saving writes this file without committing. Restart the board to apply changes.
      <div>${fileButton("cancel", "Keep editing")} ${fileButton("save", "Save file", "", "rbtn go")}</div>`;
  } else {
    for (const scope of ["project", "personal"]) {
      const keys = Object.keys(drafts[scope]);
      if (!keys.length) continue;
      content += `<div><span>${scope === "project" ? "Project" : "Only me"} · ${keys.length} pending</span>`
        + fileButton("discard", "Discard", scope) + fileButton("review", "Review changes", scope, "rbtn go") + "</div>";
    }
    if (error) content += fileButton("reload", "Reload files and discard drafts");
  }
  return content || (busy ? "Reading configuration…" : "");
}

function configurationPane(id) {
  const keys = sectionKeys(id);
  if (!keys.length) return "";
  const edit = FILE_EDIT;
  if (!edit.view && !edit.busy && !edit.error) fileRequest("read");
  const rows = edit.view ? keys.filter(k => edit.view.fields[k]).map(fileRow).join("") : "";
  const title = id === "coordinator" ? "Schedule & health" : "Configuration";
  return `<div class="file-fields"><h2>${title}</h2>`
    + (rows ? `<fieldset class="rows"${edit.busy || edit.review ? " disabled" : ""}>${rows}</fieldset>` : "")
    + `<div id="file-footer" aria-live="polite">${fileFooter()}</div></div>`;
}

async function fileRequest(action, scope) {
  const edit = FILE_EDIT;
  if (edit.busy) return;
  const request = { action };
  if (action === "save") {
    const { confirmation, revision, changes, scope } = edit.review;
    Object.assign(request, { confirmation, revision, changes, scope });
  } else if (action === "review") {
    Object.assign(request, { scope, changes: edit.drafts[scope], revision: edit.view.revision });
  }
  edit.busy = true;
  edit.error = edit.saved = "";
  if (action !== "read") renderSettings();
  try {
    const response = FIXTURE ? await fixtureConfiguration(request) : await (await fetchWithin(`${API}configuration`, {
      method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(request),
    }, 15000)).json();
    if (!response.ok) throw Error(response.error || response.message || "Could not read configuration.");
    if (action === "review") edit.review = { ...request, ...response };
    else {
      edit.view = response;
      if (action === "save") {
        dropDrafts(request.scope);
        edit.saved = FIXTURE ? "Updated the example for this preview." : "Saved. Restart the board to apply changes.";
      }
      edit.review = null;
    }
  } catch (err) {
    edit.error = err.message;
    edit.review = null;
  } finally {
    edit.busy = false;
    renderSettings();
  }
}

document.addEventListener("input", ev => {
  const input = ev.target;
  const key = input.dataset?.fileKey;
  if (!key || FILE_EDIT.busy || FILE_EDIT.review) return;
  const { view, drafts } = FILE_EDIT;
  const scope = input.dataset.scope;
  const fallback = view.fields[key].default;
  // The prefix goes straight before the prompt, so its trailing space is part of it.
  const raw = key === "work.prefix" ? input.value : input.value.trim();
  const value = Array.isArray(fallback) ? raw.split("\n").map(x => x.trim()).filter(Boolean)
    : typeof fallback === "number" && raw ? Number(raw) : typeof fallback === "boolean" ? raw === "true" : raw;
  const before = view[scope][key] ?? view.project[key] ?? fallback;
  // An override can hold the project's current value, so a later project change does not apply.
  const pins = scope === "personal" && view.paths.project && !view.fields[key].private
    && !Object.hasOwn(view.personal, key) && canPin(key, value);
  if (!pins && fileValue(before) === fileValue(value)) delete drafts[scope][key];
  else drafts[scope][key] = raw === "" && view.fields[key].choices.length ? null : value;
  FILE_EDIT.error = FILE_EDIT.saved = "";
  el("file-footer").innerHTML = fileFooter();
  // The field and footer no longer match the markup last drawn, so the next draw must not be skipped.
  SETTINGS_DRAWN = "";
});

document.addEventListener("click", ev => {
  const button = ev.target instanceof Element && ev.target.closest("[data-file-action]");
  if (!button || FILE_EDIT.busy) return;
  const { fileAction: action, field: key } = button.dataset;
  const edit = FILE_EDIT;
  if (action === "review" || action === "save") return fileRequest(action, key);
  if (action === "reload") {
    edit.drafts = { project: {}, personal: {} };
    edit.view = null;
    edit.targets = {};
    edit.error = "";
  }
  if (action === "cancel") edit.review = null;
  if (action === "personal" || action === "project") targetFile(key, action);
  if (action === "remove") edit.drafts.personal[key] = null;
  if (action === "undo") delete edit.drafts.personal[key];
  if (action === "discard") {
    dropDrafts(key);
    edit.error = "";
  }
  renderSettings();
});
