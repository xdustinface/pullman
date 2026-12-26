// Drives the page's `askConfirm` and `askText`, loaded by load-page.js.
//
// The page draws its own confirm and prompt, because a desktop shell's web view
// may not draw the native ones. Keys go through the page's keydown listeners in
// the order they were added, which puts the dialog's capture listener first.
let fails = 0;
function check(name, cond, detail) {
  if (cond) { console.log("  ok  " + name); return; }
  fails++;
  console.log("  FAIL " + name + (detail ? " — " + detail : ""));
}

// The stand-in DOM keeps no focus, so focusing an element records it here.
for (const id of ["ask-input", "ask-cancel", "ask-ok"]) {
  el(id).focus = function () { document.activeElement = this; };
}
const makeElement = document.createElement;
document.createElement = tag => {
  const made = makeElement(tag);
  made.focus = function () { document.activeElement = this; };
  return made;
};
const choice = label => [...el("ask-choices").children].find(b => b.textContent === label);

function press(key, extra = {}) {
  let stopped = false, prevented = false;
  const ev = {
    key, target: document.activeElement || document.body, shiftKey: false,
    metaKey: false, ctrlKey: false, altKey: false, isComposing: false, ...extra,
    stopPropagation() { stopped = true; },
    preventDefault() { prevented = true; },
  };
  for (const fn of document.listeners.keydown || []) {
    if (stopped) break;
    fn(ev);
  }
  return { stopped, prevented };
}

const settled = p => Promise.race([p, new Promise(r => setTimeout(() => r("pending"), 20))]);
const tick = () => new Promise(r => setTimeout(r, 20));
const open = () => !el("askdim").hidden;

let posted = [];
let toasts = [];
let refused = null;
toast = (text, undo, bad) => { toasts.push({ text, undo, bad }); };
poll = async () => {};
render = () => {};
renderBacklog = () => {};
fetch = async (url, opts) => {
  posted.push(`${url} ${opts.body}`);
  if (refused) return { ok: false, status: 409, json: async () => ({ error: refused }) };
  return { ok: true, status: 200, json: async () => ({ ok: true, message: "ok" }) };
};

(async () => {
  const text = "Remove this saved prompt?\n\n“the prompt”";
  const back = { focused: 0, focus() { this.focused++; } };
  document.activeElement = back;
  let answer = askConfirm(text, { ok: "Remove", danger: true });
  check("a question shows the dialog with its exact text", open() && el("ask-text").textContent === text,
    JSON.stringify(el("ask-text").textContent));
  check("a confirm has no text box", el("ask-input").hidden);
  check("its button carries the caller's word, red for a removal",
    el("ask-ok").textContent === "Remove" && el("ask-ok").classList.contains("stop"), el("ask-ok").className);
  check("and the confirm button takes focus", document.activeElement === el("ask-ok"));
  el("ask-ok").click();
  check("clicking it answers true and closes the dialog", await settled(answer) === true && !open());
  check("focus goes back to where it was", back.focused === 1);

  answer = askConfirm("Start with these?", { list: [{ name: "Sync <and> accounts", note: "Sign-in & backup" },
    { name: "Docs", note: "" }] });
  check("a list shows each entry with its name and note, escaped", !el("ask-list").hidden
    && el("ask-list").innerHTML === "<div><dt>Sync &lt;and&gt; accounts</dt><dd>Sign-in &amp; backup</dd></div>"
      + "<div><dt>Docs</dt></div>", el("ask-list").innerHTML);
  el("ask-cancel").click();
  await answer;

  answer = askConfirm("Mark it ready anyway?");
  check("a confirm without a list hides it", el("ask-list").hidden && el("ask-list").innerHTML === "");
  check("a plain confirm reads OK on an accent button",
    el("ask-ok").textContent === "OK" && el("ask-ok").classList.contains("go")
    && !el("ask-ok").classList.contains("stop"));
  el("ask-cancel").click();
  check("Cancel answers false", await settled(answer) === false && !open());

  answer = askConfirm("Escape?");
  const esc = press("Escape");
  check("Escape answers false", await settled(answer) === false && !open());
  check("and stops there, so the view behind stays open", esc.stopped && esc.prevented);

  answer = askConfirm("Enter?");
  press("Enter");
  check("Enter answers true", await settled(answer) === true);

  answer = askConfirm("Enter on Cancel?");
  el("ask-cancel").focus();
  press("Enter");
  check("but Enter on a focused Cancel answers false", await settled(answer) === false);

  answer = askConfirm("Keys?");
  const shortcut = press("k", { metaKey: true });
  check("no key reaches the board's shortcuts while a question is open", shortcut.stopped);
  const first = answer;
  answer = askConfirm("A second question");
  check("a second question answers the first with false", await settled(first) === false);
  check("and is shown in its place", open() && el("ask-text").textContent === "A second question");
  el("ask-ok").click();
  await answer;
  check("with the dialog closed, keys reach the board again", !press("k", { metaKey: true }).stopped);

  answer = askText("Name this card.", "old name");
  check("a text question shows the box holding the current value",
    !el("ask-input").hidden && el("ask-input").value === "old name");
  check("and focuses it", document.activeElement === el("ask-input"));
  press("Tab");
  check("Tab moves on to Cancel", document.activeElement === el("ask-cancel"));
  press("Tab");
  check("then to the confirm button", document.activeElement === el("ask-ok"));
  press("Tab");
  check("and wraps back to the box, so focus stays in the dialog", document.activeElement === el("ask-input"));
  press("Tab", { shiftKey: true });
  check("Shift-Tab wraps the other way", document.activeElement === el("ask-ok"));
  el("ask-input").value = "new name";
  document.activeElement = el("ask-input");
  press("Enter");
  check("Enter answers with the text entered", await settled(answer) === "new name");

  answer = askText("Name this card.", "old name");
  el("ask-input").value = "";
  el("ask-ok").click();
  check("an emptied box answers an empty string", await settled(answer) === "");

  answer = askText("Name this card.", "old name");
  press("Escape");
  check("Escape answers null", await settled(answer) === null);

  answer = askConfirm("After a text question");
  check("a confirm after a text question hides the box again", el("ask-input").hidden);
  el("ask-cancel").click();
  await answer;

  const options = [
    { value: "keep", label: "Keep session" },
    { value: "both", label: "Remove both", danger: true, focus: true },
  ];
  answer = askChoice("Pick one", options);
  check("a choice shows one button per choice in place of OK",
    open() && el("ask-ok").hidden && el("ask-choices").children.map(b => b.textContent).join() === "Keep session,Remove both");
  check("a choice marked danger is red", choice("Remove both").classList.contains("stop")
    && !choice("Keep session").classList.contains("stop"));
  check("the choice marked focus takes focus", document.activeElement === choice("Remove both"));
  press("Tab");
  check("Tab wraps from the last choice to Cancel", document.activeElement === el("ask-cancel"));
  press("Tab");
  check("and moves on to the first choice", document.activeElement === choice("Keep session"));
  choice("Remove both").click();
  check("clicking a choice answers its value", await settled(answer) === "both" && !open());
  answer = askChoice("Pick one", options);
  press("Enter");
  check("Enter answers the focused choice", await settled(answer) === "both");
  answer = askChoice("Pick one", options);
  el("ask-cancel").click();
  check("Cancel answers null", await settled(answer) === null);
  answer = askChoice("Pick one", options);
  press("Escape");
  check("Escape answers null", await settled(answer) === null);
  answer = askConfirm("After a choice");
  check("a confirm after a choice shows OK and no choices",
    !el("ask-ok").hidden && el("ask-choices").children.length === 0);
  el("ask-cancel").click();
  await answer;

  // Removing a merged card that a task card folds into.
  STATE = { todos: [{ id: "w1", prompt: "fix the flag", title: "Flag fix", session: "rocket-work-w1", running: true }] };
  WORK_FOLDED = { w1: ["77"] };
  PRVIEW = null;
  const bothGone = () => PENDING_DISMISS.has("77") && ENDING_WORK.has("w1");
  const cardOnly = () => PENDING_DISMISS.has("77") && !ENDING_WORK.has("w1");
  const forget = () => { for (const [, p] of PENDING_DISMISS) clearTimeout(p.timer); PENDING_DISMISS.clear(); };
  const remove = async (number, label) => {
    const done = confirmDismissPR(number);
    if (label === "Cancel") el("ask-cancel").click(); else choice(label).click();
    await done;
  };
  WORK_ATTENTION = { w1: 50 };
  posted = [];
  toasts = [];
  let asked = confirmDismissPR("77");
  check("removing a card with a task session at rest asks whether it goes too, naming it",
    open() && el("ask-text").textContent === "Remove #77 and its task?\n\n“Flag fix”"
      && el("ask-choices").children.map(b => b.textContent).join() === "Keep session,Remove both",
    el("ask-text").textContent);
  check("with Remove both the default, and red", document.activeElement === choice("Remove both")
    && choice("Remove both").classList.contains("stop"));
  el("ask-cancel").click();
  await asked;
  check("Cancel removes nothing", !PENDING_DISMISS.has("77") && !ENDING_WORK.has("w1") && posted.length === 0, posted.join());
  await remove("77", "Remove both");
  check("Remove both takes the card and its session", bothGone() && posted.length === 0, posted.join());
  check("and the toast says both went", toasts[0].text.startsWith("#77 and its session removed — "), toasts[0].text);
  undoLastDismiss();
  check("an undo brings both back", !PENDING_DISMISS.has("77") && !ENDING_WORK.has("w1"));
  toasts = [];
  await remove("77", "Keep session");
  check("Keep session takes only the card", cardOnly() && posted.length === 0, posted.join());
  check("and the toast says the session stays", toasts[0].text.startsWith("#77 removed, its session stays — "), toasts[0].text);
  undoLastDismiss();
  STATE.todos[0].running = false;
  asked = confirmDismissPR("77");
  check("a session that has ended is asked about too", open());
  el("ask-cancel").click();
  await asked;
  STATE.todos[0].running = true;

  // A session that may still be working says so.
  for (const [what, set, reset] of [
    ["working", () => { WORK_ATTENTION = {}; }, () => { WORK_ATTENTION = { w1: 50 }; }],
    ["waiting on a question or an approval", () => { WORK_CHOOSING = { w1: { at: 50 } }; }, () => { WORK_CHOOSING = {}; }],
    ["running something in the background", () => { WORK_BACKGROUND = new Set(["w1"]); }, () => { WORK_BACKGROUND = new Set(); }],
    ["holding a plan for approval", () => { WORK_WAITS = { w1: { plan: true } }; }, () => { WORK_WAITS = {}; }],
  ]) {
    set();
    asked = confirmDismissPR("77");
    check(`a session ${what} is named as maybe still working`,
      open() && el("ask-text").textContent === "Remove #77 and its task? It may still be working, "
        + "and removing it stops what it is doing.\n\n“Flag fix”",
      el("ask-text").textContent);
    el("ask-cancel").click();
    await asked;
    reset();
  }
  WORK_ATTENTION = {};
  WF_BUSY = new Set(["77"]);
  asked = confirmDismissPR("77");
  check("a card whose own sessions still print says removing it stops them",
    open() && el("ask-text").textContent === "Remove #77 and its task? It may still be working, "
      + "and removing it stops what it is doing. The card's own sessions are still printing, "
      + "and removing the card stops them.\n\n“Flag fix”", el("ask-text").textContent);
  el("ask-cancel").click();
  await asked;
  WF_BUSY = new Set();
  posted = [];
  await remove("77", "Remove both");
  check("Remove both on a working session removes both", bothGone() && posted.length === 0, posted.join());
  clearTimeout(PENDING_DISMISS.get("77").timer);
  await reallyDismissPR("77");
  await tick();
  check("once the grace is spent, the task card is removed with its session ended",
    posted.includes('/api/todo {"action":"remove","id":"w1","end":true}')
    && posted.some(p => p.startsWith("/api/pr/dismiss ")), posted.join());
  check("the ended task card stays hidden until a poll issued after the delete answers",
    ENDING_WORK.has("w1") && (settleConfirmed(POLL_SEQ), ENDING_WORK.has("w1")));
  settleConfirmed(POLL_SEQ + 1);
  check("and leaves it to the board after that, so a restore from the trash shows it again",
    !ENDING_WORK.has("w1"));
  forget();

  // A session with another pull request on the board, or pinned in Tasks, stays without a question.
  WORK_ATTENTION = { w1: 50 };
  for (const [what, folded, pinned] of [["on another pull request whose card is not drawn", ["77", "78"], false], ["pinned", ["77"], true]]) {
    WORK_FOLDED = { w1: folded };
    FOLD_HOSTS = new Set(["77"]);
    STATE.todos[0].pinned = pinned;
    toasts = [];
    asked = confirmDismissPR("77");
    check(`a card whose only session is ${what} is removed without a question, keeping the session`,
      !open() && cardOnly());
    await asked;
    check("and the toast says the session stays", toasts[0].text.startsWith("#77 removed, its session stays — "),
      toasts[0].text);
    forget();
  }
  STATE.todos[0].pinned = false;
  WORK_FOLDED = { w1: ["77", "78"] };
  REMOVING.set("78", null);
  asked = confirmDismissPR("77");
  check("a session is offered again once the other card's removal was sent to the board",
    open() && document.activeElement === choice("Remove both"));
  el("ask-cancel").click();
  await asked;
  REMOVING.delete("78");

  // With one session going and others staying, it asks only about the one going and says why the rest stay.
  STATE.todos.push({ id: "w2", prompt: "tidy", title: "Tidy up", session: "rocket-work-w2", running: true },
    { id: "w3", prompt: "pin me", title: "Pinned one", session: "rocket-work-w3", running: true, pinned: true });
  WORK_FOLDED = { w1: ["77", "78", "79"], w2: ["77"], w3: ["77"] };
  WORK_ATTENTION = { w2: 50 };
  asked = confirmDismissPR("77");
  check("a card with sessions that stay asks only about the one going, saying why the others stay",
    open() && el("ask-text").textContent === "Remove #77 and its task?\n\n“Tidy up”"
      + "\n\n“Flag fix” stays, it is also on #78, #79.\n“Pinned one” stays, it is pinned."
      && el("ask-choices").children.map(b => b.textContent).join() === "Keep session,Remove both"
      && document.activeElement === choice("Remove both"), el("ask-text").textContent);
  choice("Remove both").click();
  await asked;
  check("Remove both ends only the session going",
    ENDING_WORK.has("w2") && !ENDING_WORK.has("w1") && !ENDING_WORK.has("w3")
    && JSON.stringify(PENDING_DISMISS.get("77").work) === '["w2"]');
  undismissPR("77");
  forget();
  STATE.todos.splice(1);
  WORK_ATTENTION = {};
  WORK_FOLDED = { w1: ["77"] };

  // Deleting that task session alone, from its row on the card.
  const erase = button => {
    posted = [];
    toasts = [];
    const done = todoAction("delete", "w1");
    el(button).click();
    return done;
  };
  STATE.todos[0].running = true;
  posted = [];
  const deleting = todoAction("delete", "w1");
  check("deleting a task session asks first, naming it and what stops",
    open() && el("ask-ok").textContent === "Delete" && el("ask-ok").classList.contains("stop")
    && el("ask-text").textContent.startsWith("Delete this task?\n\n“Flag fix”\n\nIt is still running,"),
    el("ask-text").textContent);
  el("ask-cancel").click();
  await deleting;
  check("Cancel deletes nothing", posted.length === 0 && !ENDING_WORK.has("w1"), posted.join());
  await erase("ask-ok");
  check("a confirm removes the card with its session and never opens it",
    posted.join() === '/api/todo {"action":"remove","id":"w1","end":true}', posted.join());
  check("and its row is off the card", foldedTodos("77").length === 0);
  posted = [];
  await toasts[0].undo();
  check("Undo restores it", posted.join() === '/api/todo {"action":"restore","id":"w1"}', posted.join());
  ENDING_WORK.clear();
  refused = "that session is restarting";
  await erase("ask-ok");
  refused = null;
  check("a refused delete brings the row back, says why and offers no undo",
    foldedTodos("77").length === 1 && toasts.length === 1 && toasts[0].bad && !toasts[0].undo
    && toasts[0].text === "that session is restarting", JSON.stringify(toasts));
  WORK_FOLDED = {};
  posted = [];
  confirmDismissPR("78");
  check("a card with no task session is removed without a question", !open() && PENDING_DISMISS.has("78"));
  forget();

  // The callers, through the real dialog.
  STATE = { todos: [{ id: "a1", prompt: "the prompt", title: "", running: false }] };
  posted = [];
  let pending = todoAction("rename", "a1");
  check("Rename asks for the name with its exact wording",
    el("ask-text").textContent === "Name this card. Leave it empty to go back to its automatic title.");
  el("ask-input").value = "Short name";
  el("ask-ok").click();
  await pending;
  check("and sends the name entered", posted.join() === '/api/todo {"action":"rename","id":"a1","title":"Short name"}',
    posted.join());
  posted = [];
  pending = todoAction("rename", "a1");
  el("ask-cancel").click();
  await pending;
  check("a cancelled rename sends nothing", posted.length === 0, posted.join());

  const gone = "This card's earlier conversation is no longer on this machine.";
  const answerStart = fetch;
  fetch = async (url, opts) => {
    posted.push(`${url} ${opts.body}`);
    return JSON.parse(opts.body).again
      ? { ok: true, status: 200, json: async () => ({ ok: true, message: "started again" }) }
      : { ok: false, status: 409, json: async () => ({ error: gone, retry: true }) };
  };
  posted = [];
  toasts = [];
  pending = todoAction("start", "a1");
  await tick();
  check("opening a card whose conversation is gone asks before starting over",
    open() && el("ask-text").textContent === gone && el("ask-ok").textContent === "Start again");
  el("ask-cancel").click();
  await pending;
  check("a cancel starts nothing", posted.length === 1 && toasts.length === 0, posted.join());
  posted = [];
  pending = todoAction("start", "a1");
  await tick();
  el("ask-ok").click();
  await pending;
  check("a confirm starts it again", posted[1] === '/api/todo {"action":"start","id":"a1","again":true}',
    posted.join());
  fetch = answerStart;

  STATE = { conversation_cleanup_days: 30 };
  renderCleanup();
  check("the header says conversations are deleted by default",
    !el("cleanupbtn").hidden && el("cleanupbtn").textContent === "Conversations deleted after 30 days");
  answer = explainCleanup();
  check("and its click shows the setting that keeps them",
    open() && el("ask-text").textContent.includes('"cleanupPeriodDays": 3650'));
  el("ask-cancel").click();
  await answer;
  STATE = { conversation_cleanup_days: null };
  renderCleanup();
  check("and it goes away once the setting is there", el("cleanupbtn").hidden);

  const panel = () => !el("update-panel").hidden;
  const answering = fetch, sent = [];
  let reply = () => ({ ok: false, status: 409, json: async () => ({ error: "its code fails to start" }) });
  fetch = async (url, opts) => { sent.push(`${url} ${opts.body}`); return reply(); };
  STATE = { update: null };
  renderUpdate();
  check("a board on current code offers no restart", el("updatebtn").hidden);
  STATE = { update: { home: "/work/tree", cuts: [] } };
  renderBand();
  check("updated code puts a button in the header and opens nothing",
    !el("updatebtn").hidden && el("updatebtn").textContent === "Update ready" && !panel());
  el("updatebtn").click();
  check("its click opens the panel, which names no cut when there is none", panel() && el("update-cuts").hidden);
  STATE.update.cuts = ["a phone <being> paired"];
  let placed = 0;
  const placing = placeMenu;
  placeMenu = () => { placed++; };
  renderUpdate();
  placeMenu = placing;
  check("an open panel follows its button when the header is drawn again", placed === 1);
  check("what a restart would cut off is named while the panel is open", panel() && !el("update-cuts").hidden
    && el("update-cut-list").innerHTML === "<li>a phone &lt;being&gt; paired</li>");
  let focused = 0;
  el("updatebtn").focus = () => { focused++; };
  press("Escape");
  check("Escape closes it and gives the focus back to its button", !panel() && focused === 1, focused);
  press("Escape");
  check("Escape with no panel open moves no focus", focused === 1, focused);
  el("updatebtn").click();
  el("update-later").click();
  check("Later closes it, keeps the button and restarts nothing", !panel() && !el("updatebtn").hidden && !sent.length && focused === 2);
  toasts = [];
  el("updatebtn").click();
  el("update-restart").click();
  check("Restart asks for the code the board is on, once", !panel() && el("updatebtn").disabled
    && sent.length === 1 && /restart {"home":"\/work\/tree"}$/.test(sent[0]), sent.join());
  await tick();
  check("a refusal says why and offers the restart again", !el("updatebtn").disabled
    && toasts.some(t => t.text.includes("its code fails to start")), JSON.stringify(toasts));
  reply = () => ({ ok: true, status: 200, json: async () => ({ ok: true }) });
  el("update-restart").click();
  await tick();
  renderUpdate();
  check("an accepted restart waits for the board", el("updatebtn").disabled && el("updatebtn").textContent === "Restarting…");
  UPDATE_ASKED -= UPDATE_WAIT_MS;
  renderUpdate();
  check("and is offered again when the board stays on the old code", !el("updatebtn").disabled);
  STATE = { update: null };
  renderUpdate();
  check("the button goes once the board runs the new code", el("updatebtn").hidden);
  fetch = answering;

  BACKLOG_DATA = { items: [{ id: "q1", prompt: "queued work" }] };
  posted = [];
  pending = backlogAction("remove", "q1");
  check("removing a queued prompt asks first, quoting it",
    el("ask-text").textContent === "Remove this queued prompt?\n\n“queued work”"
    && el("ask-ok").classList.contains("stop"), el("ask-text").textContent);
  el("ask-cancel").click();
  await pending;
  check("and a cancel sends nothing", posted.length === 0, posted.join());

  STATE = { project: {} };
  PRVIEW = 412;
  // Every click listener sees the press. `Element` only for their `instanceof` checks.
  globalThis.Element = class {};
  const target = { closest: sel => (sel.split(",").includes("[data-pv-merge]") ? target : null) };
  const click = (detail = 1) => (document.listeners.click || []).forEach(fn => fn({ target, detail, stopPropagation() {} }));
  posted = [];
  const merges = () => posted.filter(p => p.startsWith("/api/session ") && p.includes('"action":"merge"')).length;
  click();
  await tick();
  check("Merge merges on the first click and asks nothing", merges() === 1 && !open(), posted.join());
  click();
  await tick();
  check("the second click of a double click does not merge again", merges() === 1, posted.join());
  const now = Date.now;
  Date.now = () => now() + 5000;
  click();
  await tick();
  Date.now = now;
  check("a later click merges again", merges() === 2, posted.join());
  PR_ACTION_ARMED.add("412:merge");
  click(2);
  await tick();
  check("the second click of a double click does not confirm a refused merge", merges() === 2, posted.join());
  click();
  await tick();
  check("while a click of its own does", merges() === 3, posted.join());
  target.dataset = { pvAct: "rebase" };
  target.closest = sel => (sel.split(",").includes("[data-pv-act]") ? target : null);
  const rebases = () => posted.filter(p => p.includes('"action":"rebase"')).length;
  PR_ACTION_ARMED.add("412:rebase");
  click(2);
  await tick();
  check("nor does it confirm a refused Rebase", rebases() === 0, posted.join());
  click();
  await tick();
  check("which a click of its own does too", rebases() === 1, posted.join());
  const pressed = [];
  switchView = () => pressed.push("switch");
  backlogAction = () => pressed.push("backlog");
  prAction = () => pressed.push("past");
  askAgain = async () => { pressed.push("ask"); return false; };
  askInRepo = () => pressed.push("elsewhere");
  for (const [name, dataset, ...matches] of [
    ["switch", { session: "s", view: "agent" }, "[data-pv-switch]"],
    ["backlog", { bl: "run" }, "[data-bl]", "[data-bl=run]"],
    ["past", { past: "main", cid: "c" }, "[data-past]"],
    ["ask", { needPr: "412", reask: "412" }, "[data-need-pr]", "[data-reask]"],
    ["elsewhere", { otherRepo: "x", reask: "412" }, "[data-other-repo][data-reask]", "[data-reask]"],
  ]) {
    target.dataset = dataset;
    target.closest = sel => (sel.split(",").some(part => matches.includes(part)) ? target : null);
    pressed.length = 0;
    click(2);
    const doubled = pressed.join();
    click();
    check(`a double click confirms no refusal of ${name}, a click of its own does`, doubled === "" && pressed.join() === name, [doubled, pressed.join()].join("|"));
  }
  pressed.length = 0;
  target.dataset = { bl: "up", id: "q1" };
  target.closest = sel => (sel === "[data-bl]" ? target : null);
  click(2);
  check("quick clicks still move a queued prompt", pressed.join() === "backlog", pressed.join());

  process.exit(fails ? 1 : 0);
})();
