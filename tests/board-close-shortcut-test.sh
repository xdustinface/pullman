#!/usr/bin/env bash
# Guard that ⌘W closes the view in front and can never close the board. The
# page claims it on the meta key alone (Ctrl-W deletes a word in the terminal),
# the chain has no entry for the board, the terminal holds it back from the
# program, and the native shell binds no ⌘W of its own.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

HTML="$PAGE_SRC"
TAURI_SRC="$PKG/shell/tauri/src/macos.rs"

for f in "$HTML" "$TAURI_SRC"; do
  [[ -f $f ]] || { fail "$f is missing"; finish; }
done

grep -qF '{ id: "close", label: "Close the open view", where: "Anywhere", keys: "meta+w",' "$PKG/web/js/keys.js" ||
  fail "close is not ⌘W alone by default in the keymap, so Ctrl-W, delete-word in the terminal, could close a view"

for view in 'data-pv' 'data-issues'; do
  grep -A1 "class=\"pvic\" $view=\"close\" aria-label=\"Close\" data-keytitle=\"close Close\"" "$HTML" | contains -F '</div>' ||
    fail "a header does not end with its × close button: $view"
done
grep -qF 'id="trash-q"' "$HTML" || fail "the deleted list has no search field"
grep -qF 'pvback' "$HTML" "$PKG/web/board.css" &&
  fail "the pull request view still has a Board button at its left"

if have node "the close chain cannot be driven"; then
  OUT=$(page_js - 2>&1 <<'JS'
const views = ["panel-machine", "issuedlg", "compose", "catdim", "reviewdim", "trashdim", "palette", "settings", "runner", "issueview", "prview"];
const shut = () => views.forEach(id => { el(id).hidden = true; });
const closed = [];
closePalette = () => closed.push("palette");
closeRunner = () => closed.push("runner");
closePRView = () => closed.push("prview");
closeSettings = () => closed.push("settings");
closeIssue = () => closed.push("issueview");
for (const id of ["palette", "settings", "runner", "issueview", "prview"]) { shut(); el(id).hidden = false; closeInnermostView(); }
shut(); el("palette").hidden = false; el("prview").hidden = false; closeInnermostView();
console.log("closed", closed.join(" "));
shut(); el("panel-machine").hidden = false; el("prview").hidden = false; closed.length = 0; closeInnermostView();
console.log("drawer", el("panel-machine").hidden, closed.length);
closeAccounts = () => { closed.push("accounts"); ACCOUNT_OPEN = false; };
shut(); el("palette").hidden = false; el("settings").hidden = false; ACCOUNT_OPEN = true; closed.length = 0;
closeInnermostView(true); el("palette").hidden = true; closeInnermostView(true); closeInnermostView(true);
console.log("accounts", closed.join(" "));
todoAction = act => { closed.push(act); el(act === "close" ? "compose" : "trashdim").hidden = true; };
shut(); el("reviewdim").hidden = false; closed.length = 0;
for (const id of ["compose", "trashdim"]) { el(id).hidden = false; closeInnermostView(true); closed.push(frontView()); }
console.log("over the review", closed.join(" "));
shut(); ["update-panel", "repo-menu"].forEach(id => { el(id).hidden = true; });
el("trashdim").hidden = false; closed.length = 0;
const box = el("trash-q");
box.value = "login";
const escape = more => {
  document.listeners.keydown.forEach(fn => fn({ key: "Escape", target: box, preventDefault() {}, stopPropagation() {}, stopImmediatePropagation() {}, ...more }));
  return `${box.value || "-"}:${closed.length}`;
};
console.log("search", escape({ isComposing: true }), escape({ keyCode: 229 }), escape(), escape());
console.log("ctrl", shortcutIs("close", { key: "w", code: "KeyW", ctrlKey: true }),
  shortcutIs("close", { key: "w", code: "KeyW", metaKey: true }));
shut(); closed.length = 0; closeInnermostView(); console.log("board", closed.length);
JS
)
  printf '%s\n' "$OUT" | contains -xF "closed palette settings runner issueview prview palette" ||
    fail "the close chain does not shut each view, innermost first: $OUT"
  printf '%s\n' "$OUT" | contains -xF "drawer true 0" ||
    fail "close shuts the pull request view under the machine drawer rather than the drawer in front of it: $OUT"
  printf '%s\n' "$OUT" | contains -xF "accounts palette accounts settings" ||
    fail "Escape does not close the palette, then the account list, then Settings under them: $OUT"
  printf '%s\n' "$OUT" | contains -xF "over the review close review trashclose review" ||
    fail "Escape shuts the column review under the composer or the trash rather than the dialog in front of it: $OUT"
  printf '%s\n' "$OUT" | contains -xF "search login:0 login:0 -:0 -:1" ||
    fail "Escape does not clear the search of the deleted list first and close the list second: $OUT"
  printf '%s\n' "$OUT" | contains -xF "ctrl false true" ||
    fail "close answers Ctrl-W, which is delete-word-backwards in the terminal: $OUT"
  printf '%s\n' "$OUT" | contains -xF "board 0" ||
    fail "close with nothing open does something, where it must leave the board alone: $OUT"

  # Closing a view goes back to the one it was opened from, driven through the real openers and
  # closers. `now` is the view in front and the hash, `close` what the × and the shortcut do.
  OUT=$(page_js - 2>&1 <<'JS'
(async () => {
  let fails = 0;
  const check = (name, got, want) => {
    if (got === want) return;
    fails++;
    console.log(`FAIL ${name}: got ${got}, want ${want}`);
  };
  FRONT_VIEWS.forEach(([, id]) => { el(id).hidden = true; });
  const tabs = ["work", "queue", "review", "pulls", "issues", "ask", "runner", "coord"].map(name => {
    const b = el("tab-" + name);
    b.dataset.boardTab = name;
    return b;
  });
  const query = document.querySelectorAll;
  document.querySelectorAll = s => s === "[data-board-tab]" ? tabs : query(s);
  const selected = () => tabs.filter(b => b.getAttribute("aria-selected") === "true").map(b => b.dataset.boardTab).join();
  const mounted = [], posted = [], live = [];
  let asking = null, refused = false, answer;
  STATE = { project: { repo: "acme/rocket", sessions: { pr_prefix: "rocket-pr-", ask: "rocket-ask", coordinator: "rocket-coordinator" } },
    features: { github: true, to_review: true }, pulls: [{ number: 1 }, { number: 2 }, { number: 3 }],
    todos: [{ id: "w", title: "Fix the door", session: "rocket-work-w", running: true }] };
  // The real one draws a newly opened view on its first tab.
  renderPRView = () => { if (PRVIEW_BUILT !== PRVIEW) { PRVIEW_BUILT = PRVIEW; PR_TAB = "session"; } };
  renderConversation = () => {}; renderPRFiles = () => {}; refreshPRFiles = () => {};
  renderRunner = () => {}; renderSettings = () => {}; renderIssues = () => {}; renderReviewTab = () => {}; renderWork = () => {};
  showPulls = () => {}; drawIssue = () => {}; readIssue = () => {}; loadIssues = () => {}; fetchDevices = () => {}; render = () => {}; renderCompose = () => {};
  renderModels = () => {}; isIssue = () => true; appRuns = () => [{ platform: "mac" }, { platform: "ios" }]; poll = async () => {};
  mountTerminal = name => mounted.push(name);
  mountAskTab = name => mounted.push(name);
  showNoSession = () => mounted.push(`none for ${PRVIEW}`);
  fetch = async url => {
    posted.push(url);
    if (url === "/api/ask" && asking) await asking;
    if (url === "/api/ask" && refused) return { ok: false, status: 409, json: async () => ({ error: "refused" }) };
    return { ok: true, status: 200, json: async () => (url === "/api/ask" ? { ok: true, questions: [{session:"rocket-ask-0123456789ab"}] } : { ok: true, sessions: live.filter(s => url.endsWith(`?pr=${s.pr}`)) }) };
  };
  const settle = () => new Promise(r => setTimeout(r, 0));
  const now = () => `${shownHash()} ${location.hash}`;
  const at = hash => `${hash} #${hash}`;
  const close = () => { closeInnermostView(); return now(); };
  const mention = number => openMention({ target: { closest: () => ({ dataset: { mention: String(number) }, hash: "" }) }, preventDefault() {} });
  const onClick = document.listeners.click.find(fn => String(fn).includes("[data-deck]"));
  const press = tab => {
    onClick({ target: { closest: s => s === "[data-deck]" ? { dataset: { deck: tab } } : null } });
    return `${selected()}: ${now()}`;
  };
  const unload = () => {
    FRONT_VIEWS.forEach(([, id]) => { el(id).hidden = true; });
    PRVIEW = null; ISSUE_OPEN = null;
  };
  const reload = () => { unload(); restoreView(); };
  viewsRestored = true;

  showDeck("work");
  check("board selection follows Tasks", selected(), "work");
  openRunner();
  check("the runner replaces Tasks on the shared row", selected(), "runner");
  todoAction("open");
  check("the prompt sheet keeps the tab of the view under it", selected(), "runner");
  todoAction("close");
  check("and so does closing the sheet", selected(), "runner");
  closeRunner();
  check("closing returns to Tasks", selected(), "work");
  openPRView(1); showPRTab("files"); mention(2); openWorkSession("rocket-work-w"); mention(3);
  check("a pull request closes to the session that mentioned it", close(), at("work=rocket-work-w"));
  check("then to the pull request before", close(), at("pr=2"));
  check("then to the first one, on the tab it showed", close(), at("pr=1/files"));
  check("and last to the panel tab it all started from", close(), " #worktab");
  openPRView(2);
  check("which starts over", close(), " #worktab");

  openPRView(1); mention(50); mention(2);
  check("an issue comes back", close(), at("issue=50"));
  check("over the panel tab it was opened from", WORK_ON, true);
  check("and the pull request under it", close(), at("pr=1"));
  mention(50); mention(1);
  check("a view already under the open one moves to the front", [now(), close(), close()].join(), [at("pr=1"), at("issue=50"), " #worktab"].join());
  openIssue(50); openIssue(51); openIssue(52, true);
  check("stepping through issues is no step back", [close(), close()].join(), [at("issue=50"), " #worktab"].join());

  // The menu behind a split button lies outside the views, so each way out has to close it.
  viewMenuHTML = () => "";
  const menuLeft = act => {
    openViewMenu({ dataset: { viewMenu: "merge" }, getBoundingClientRect: () => ({ bottom: 0, right: 0 }) });
    const opened = !el("view-menu").hidden;
    act();
    return !opened || !el("view-menu").hidden;
  };
  openPRView(1);
  check("the menu of a header closes with another pull request, a task, an issue, the next issue and each view closed",
    [() => openPRView(2), () => openWorkSession("rocket-work-w"), () => openIssue(50), () => openIssue(51, true), close, close, close].map(menuLeft).join(),
    Array(7).fill(false).join());
  close();

  openPRView(1); openRunner(); RUNNER_DEV = "ios"; setViewHash("runner=ios"); openSettings("lanes");
  check("Settings closes to the runner on its device", close(), at("runner=ios"));
  check("and the runner to its pull request", close(), at("pr=1"));
  await settle(); mounted.length = 0;
  openSettings("lanes"); showPRTab("checks"); close(); await settle();
  check("a view still open under Settings is not opened again, and keeps its new tab", `${now()} ${mounted.length}`, `${at("pr=1/checks")} 0`);
  openSettings("lanes"); openWorkSession("rocket-work-w");
  check("a session opened from Settings closes to it", [close().split("=")[0], close()].join(), ["settings", at("pr=1/checks")].join());
  todoAction("open");
  check("a sheet over a view keeps the view", close(), at("pr=1/checks"));
  close();

  openPRView(1); openPRView(2); openIssue(50, true); openSettings("lanes"); showBoard();
  check("the open repo tab leaves every view at once", `${now()} ${JSON.stringify(history.state.under)}`, " #worktab []");
  showMachine(true); showBoard();
  check("and shuts the machine drawer with no view open", el("panel-machine").hidden && el("machine-scrim").hidden, true);

  openPRView(1); openPRView(2); mention(50); reload();
  check("a reload keeps the way back", [now(), close(), close(), close()].join(), [at("issue=50"), at("pr=2"), at("pr=1"), " #worktab"].join());
  history.state = null; location.hash = "#pr=3"; reload();
  check("a link opened on its own has none", close(), " #worktab");

  // Each tab of the main panel comes back with what was open on it.
  openPRView(1); showPRTab("files"); mention(50);
  check("a tab with nothing open yet shows its list", press("queue"), "queue:  ");
  openPRView(3); press("review"); openPRView(3); press("pulls"); openWorkSession("rocket-work-w"); press("issues"); openIssue(51);
  check("each tab keeps its own view", ["work", "queue", "review", "pulls", "issues"].map(press).join(), [`work: ${at("issue=50")}`,
    `queue: ${at("pr=3")}`, `review: ${at("pr=3")}`, `pulls: ${at("work=rocket-work-w")}`, `issues: ${at("issue=51")}`].join());
  reload();
  check("also over a reload", press("pulls"), `pulls: ${at("work=rocket-work-w")}`);
  press("work");
  check("and the way back under it", [close(), close()].join(), [at("pr=1/files"), " #worktab"].join());
  check("a view closed on its tab stays closed", [press("issues"), close(), press("work"), press("issues")].join(),
    [`issues: ${at("issue=51")}`, " #issues", "work:  #worktab", "issues:  #issues"].join());
  press("review"); close();
  check("and stays open on another tab", press("queue"), `queue: ${at("pr=3")}`);
  check("the selected tab goes to its list, and stays there", [press("queue"), press("work"), press("queue")].join(),
    ["queue:  ", "work:  #worktab", "queue:  "].join());
  openPRView(1); openRunner();
  check("the tab under a board tool shows what the tool was opened over", press("queue"), `queue: ${at("pr=1")}`);
  openRunner(); press("work");
  check("and keeps it from another tab, without the tool", press("queue"), `queue: ${at("pr=1")}`);
  await openAsk(false); openPRView(2); asking = new Promise(r => { answer = r; }); close();
  check("a chat session still on its way back is a tool too", press("queue"), `queue: ${at("pr=1")}`);
  answer(); await settle();
  check("and its late answer leaves the pull request in front", now(), at("pr=1"));
  openPRView(4); press("work"); dismissPR(4);
  check("a pull request removed from another tab is not shown again", press("queue"), `queue: ${at("pr=1")}`);
  press("pulls"); STATE.todos[0].running = false;
  check("nor is a session that ended meanwhile", [press("work"), press("pulls")].join(), ["work:  #worktab", "pulls:  #pulls"].join());
  STATE.todos[0].running = true; asking = null;
  press("queue"); press("queue");
  openRunner(); openPRView(1); press("work");
  check("a board tool under a view stays part of its way back", [press("queue"), close(), close()].join(),
    [`queue: ${at("pr=1")}`, at("runner=ios"), " "].join());
  openRunner(); openPRView(5); press("work"); dismissPR(5);
  check("but does not come back alone", press("queue"), "queue:  ");
  askConfirm = async () => true;
  const removeTask = () => onClick({ target: { closest: s => s === "[data-task-remove]" ? { dataset: { taskRemove: "w" } } : null } });
  for (const [how, end] of [["removed", removeTask], ["deleted", () => todoAction("delete", "w")]]) {
    openWorkSession("rocket-work-w"); press("pulls"); openWorkSession("rocket-work-w");
    end(); await settle();
    check(`a task ${how} on one tab is not shown again on another while the board still lists it`,
      [now(), press("queue")].join(), [" #pulls", "queue:  "].join());
  }
  ENDING_WORK.clear();
  openPRView(2); press("work"); unload(); WORK_ON = viewsRestored = false;
  check("a tab pressed after a reload, before the views are restored, has its view", press("queue"), `queue: ${at("pr=2")}`);
  viewsRestored = true;
  press("queue"); press("work");

  // The session a pull request was left on comes back with it, ahead of the one a new open picks.
  const mount = mountTerminal, converging = { number: 6, pr_run: { running: true } };
  const attached = async act => { mounted.length = 0; act(); await settle(); return mounted.at(-1); };
  mountTerminal = name => { mount(name); TERM_SESSION = name; };
  STATE.pulls.push(converging);
  live.push({ name: "rocket-pr-6-review", pr: 6, kind: "review", touched: 2 }, { name: "rocket-pr-6-converge", pr: 6, kind: "converge", touched: 1 });
  check("a pull request opens on its running converge", await attached(() => openPRView(6)), "rocket-pr-6-converge");
  mountTerminal("rocket-pr-6-review"); press("queue");
  check("its tab brings back the session switched to", await attached(() => press("work")), "rocket-pr-6-review");
  press("queue"); press("work"); press("queue");
  check("also when left again before that attached", await attached(() => press("work")), "rocket-pr-6-review");
  await attached(() => openPRView(2));
  check("and so does closing a view opened from it", await attached(close), "rocket-pr-6-review");
  close(); converging.pr_run = null; WFLOW = { 6: { converge: { stop: "needs-input" } } };
  check("a new open by its hash attaches the session that asks", await attached(() => openViewForHash("pr=6", false)), "rocket-pr-6-converge");
  press("queue"); dismissPR(6);
  check("removing the pull request forgets its session", [press("work"), "pr=6" in history.state.kinds].join(), "work:  #worktab,false");
  STATE.pulls.pop(); WFLOW = {}; mountTerminal = mount;

  openPRView(1); openPRView(2); dismissPR(2);
  check("removing the open pull request goes back", now(), at("pr=1"));
  openPRView(3); await parkPR(1);
  check("one parked under another view leaves that view open, and is not gone back to", [now(), close()].join(), [at("pr=3"), " #worktab"].join());
  openWorkSession("rocket-work-w"); openPRView(3); dismissPR(3, ["w"]);
  check("nor is a task session removed with its pull request", now(), " #worktab");
  openPRView(1); openWorkSession("rocket-work-w"); openPRView(2);
  STATE.todos[0].running = false;
  check("a session that ended meanwhile is skipped", close(), at("pr=1"));
  close();
  STATE.todos[0].running = true;
  openPRView(1); openWorkSession("rocket-work-w"); openPRView(2);
  STATE.todos = [];
  check("so is one whose card is gone", close(), at("pr=1"));
  const supervisor = { lead: "working" };
  STATE.panels = { trunk_red: { data: { lead_session: "rocket-trunk-red", supervisor } } };
  openWorkSession("rocket-trunk-red"); openPRView(2);
  check("the trunk-red lead has no card and comes back while it runs", close(), at("work=rocket-trunk-red"));
  openPRView(2); supervisor.lead = "absent";
  check("and is skipped once it is gone", close(), at("pr=1"));
  close();

  openPRView(1); await openAsk(false); openPRView(2);
  asking = new Promise(r => { answer = r; });
  posted.length = 0; close(); answer(); await settle(); await settle();
  check("the chat session comes back through the board", `${now()} ${posted.includes("/api/ask")}`, `${at("work=rocket-ask-0123456789ab")} true`);
  check("with the way back still under it", close(), at("pr=1"));
  await openAsk(false); openPRView(2);
  asking = new Promise(r => { answer = r; });
  close(); openPRView(3); answer(); await settle();
  check("a late answer leaves the view opened meanwhile in front", now(), at("pr=3"));
  close(); openPRView(1); await openAsk(false); openPRView(2);
  refused = true; close(); await settle();
  check("a refused one goes on to the view under it", now(), at("pr=1"));
  refused = false; close(); await openAsk(false); openPRView(2);
  refused = true; close(); await settle();
  check("or to the main panel when there is none", now(), " #worktab");
  refused = false;
  asking = new Promise(r => { answer = r; });
  const late = openAsk(false);
  showDeck("work");
  answer(); await late;
  check("returning to Tasks while Chat starts keeps Tasks in front", now(), " #worktab");
  const boardLink = () => openBoardLink(`http://127.0.0.1:${location.port}/`);
  for (const [how, leave] of [["closing the open view", closeRunner], ["the open repo tab", showBoard], ["a link to the board", boardLink]]) {
    asking = new Promise(r => { answer = r; });
    openRunner();
    const pending = openAsk(false);
    leave();
    answer(); await pending;
    check(`so does ${how}`, now(), " #worktab");
  }
  STATE.todos = [{ id: "e", prompt: "fix the door" }];
  for (const [kind, id] of [["open"], ["edit", "e"]]) {
    asking = new Promise(r => { answer = r; });
    const pending = openAsk(false);
    todoAction(kind, id);
    answer(); await pending;
    check(`the ${kind} prompt sheet stays up too`, `${el("compose").hidden} ${TODO_EDITING} ${now()}`, `false ${id || null}  #todo`);
    todoAction("close");
  }
  STATE.todos = [];
  const tool = () => el("prview").classList.contains("boardtool"), under = [];
  await openAsk(false); under.push(tool());
  openPRView(1); under.push(tool());
  openWorkSession("rocket-coordinator"); under.push(tool());
  openWorkSession("rocket-work-w"); under.push(tool());
  check("only Chat and the coordinator open under the tab row", under.join(), "true,false,true,false");
  showBoard();
  openRunner(); await openAsk(false); openWorkSession("rocket-coordinator");
  check("a board tool opened from another one takes its place", close(), " #worktab");
  openPRView(1); openRunner(); await openAsk(false);
  check("and closes to the view under the first one", [close(), close()].join(), [at("pr=1"), " #worktab"].join());
  await settle(); mounted.length = 0;
  openPRView(2); openPRView(3); await settle();
  check("a late answer for a view already left does nothing", mounted.join(), "none for 3");
  flushPendingDismissals();
  check("leaving the page sends every removal once", posted.filter(url => url === "/api/pr/dismiss").length, 5);
  clearTimeout(toastTimer);
  console.log(`fails ${fails}`);
})();
JS
)
  printf '%s\n' "$OUT" | contains -xF "fails 0" ||
    fail "closing a view does not go back to the one it was opened from: $OUT"

  # The terminal's own key handler, driven as xterm would call it. `true` lets the
  # session have the press, `false` holds it back for the board.
  OUT=$(page_js - 2>&1 <<'JS'
let onKey = null;
Terminal = class {
  constructor() { this.options = {}; this.parser = { registerOscHandler() {} }; }
  loadAddon() {} registerLinkProvider() {} open() {} onData() {} dispose() {}
  onScroll() {} onWriteParsed() {} onResize() {}
  attachCustomKeyEventHandler(fn) { onKey = fn; }
};
requestAnimationFrame = () => {};
fillTermHistory = () => new Promise(() => {});
mountTerminal("s1");
const press = (mods, key) => onKey({ type: "keydown", key, code: "Key" + key.toUpperCase(),
  preventDefault() {}, ctrlKey: mods.includes("ctrl"), altKey: mods.includes("alt"),
  shiftKey: false, metaKey: mods.includes("meta") });
console.log("default", press("meta", "w"), press("ctrl", "w"), press("alt", "w"));
console.log("board", press("alt", "1"));
boardSetting = key => key === "keys" ? { close: "alt+w" } : undefined;
console.log("alt", press("alt", "w"), press("alt", "b"), press("ctrl", "w"));
JS
)
  printf '%s\n' "$OUT" | contains -xF "board true" ||
    fail "the terminal loses Alt+1 to a board tab behind it: $OUT"
  printf '%s\n' "$OUT" | contains -xF "default false true true" ||
    fail "the terminal does not hold ⌘W back for the board, or keeps Ctrl-W or an unbound Alt key from the session: $OUT"
  printf '%s\n' "$OUT" | contains -xF "alt false true true" ||
    fail "the terminal does not hold the board's ⌘ or Alt shortcuts back, so Close moved to Alt+W is typed into the session too: $OUT"
fi

grep -qF 'window.close' "$HTML" &&
  fail "the page closes its own window somewhere; ⌘W must only ever close a view"

grep -qE '(Cmd|CmdOrCtrl|Super)\+W"' "$TAURI_SRC" &&
  fail "$TAURI_SRC binds ⌘W in the menu bar, which takes it from the page and closes the board window"

grep -qF 'close_window' "$TAURI_SRC" &&
  fail "$TAURI_SRC has a Close item, but the board window is meant to be closed by quitting, not by ⌘W"

[ "$FAILURES" -eq 0 ] && pass "⌘W closes the innermost view, never the board"
finish
