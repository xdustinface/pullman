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

  answer = askConfirm("Mark it ready anyway?");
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
    { value: "open", label: "Open session" },
    { value: "keep", label: "Keep session", focus: true },
    { value: "delete", label: "Delete session too", danger: true },
  ];
  answer = askChoice("Pick one", options);
  check("a choice shows one button per choice in place of OK",
    open() && el("ask-ok").hidden && el("ask-choices").children.map(b => b.textContent).join() ===
      "Open session,Keep session,Delete session too");
  check("a choice marked danger is red", choice("Delete session too").classList.contains("stop")
    && !choice("Keep session").classList.contains("stop"));
  check("the choice marked focus takes focus", document.activeElement === choice("Keep session"));
  press("Tab");
  check("Tab moves through the choices", document.activeElement === choice("Delete session too"));
  press("Tab");
  check("and wraps to Cancel", document.activeElement === el("ask-cancel"));
  choice("Open session").click();
  check("clicking a choice answers its value", await settled(answer) === "open" && !open());
  answer = askChoice("Pick one", options);
  press("Enter");
  check("Enter answers the focused choice", await settled(answer) === "keep");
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

  // Removing a merged card that a work card folds into.
  STATE = { todos: [{ id: "w1", prompt: "fix the flag", title: "Flag fix", session: "rocket-work-w1" }] };
  WORK_FOLDED = { w1: ["77"] };
  PRVIEW = null;
  const remove = async label => {
    posted = [];
    const done = confirmDismissPR("77");
    if (label === "Cancel") el("ask-cancel").click(); else choice(label).click();
    await done;
  };
  const forget = () => { for (const [, p] of PENDING_DISMISS) clearTimeout(p.timer); PENDING_DISMISS.clear(); };
  posted = [];
  const asked = confirmDismissPR("77");
  check("removing a card with a work session asks first, naming the session",
    open() && el("ask-text").textContent ===
      "Remove #77? Its work session stays on the board unless you delete it too.\n\n“Flag fix”",
    el("ask-text").textContent);
  el("ask-cancel").click();
  await asked;
  check("Cancel removes nothing", !PENDING_DISMISS.has("77") && posted.length === 0, posted.join());
  await remove("Keep session");
  check("Keep session removes the card and leaves the work card on the board",
    PENDING_DISMISS.has("77") && !ENDING_WORK.has("w1"));
  undoLastDismiss();
  await remove("Open session");
  check("Open session opens the work session and removes nothing",
    !PENDING_DISMISS.has("77") && posted.join() === '/api/todo {"action":"start","id":"w1"}', posted.join());
  await remove("Delete session too");
  check("Delete session too takes the work card off the board with the card",
    PENDING_DISMISS.has("77") && ENDING_WORK.has("w1") && posted.length === 0, posted.join());
  undoLastDismiss();
  check("and an undo brings the work card back too", !ENDING_WORK.has("w1"));
  await remove("Delete session too");
  clearTimeout(PENDING_DISMISS.get("77").timer);
  await reallyDismissPR("77");
  await tick();
  check("once the grace is spent, the work card is removed with its session ended",
    posted.includes('/api/todo {"action":"remove","id":"w1","end":true}')
    && posted.some(p => p.startsWith("/api/pr/dismiss ")), posted.join());
  check("the ended work card stays hidden until a poll issued after the delete answers",
    ENDING_WORK.has("w1") && (settleConfirmed(POLL_SEQ), ENDING_WORK.has("w1")));
  settleConfirmed(POLL_SEQ + 1);
  check("and leaves it to the board after that, so a restore from the trash shows it again",
    !ENDING_WORK.has("w1"));
  forget();

  // A session with another pull request on the board, or pinned in Work, is not lost with the card.
  for (const [what, folded, pinned] of [["shown on another card too", ["77", "78"], false], ["pinned", ["77"], true]]) {
    WORK_FOLDED = { w1: folded };
    FOLD_HOSTS = new Set(["77", "78"]);
    STATE.todos[0].pinned = pinned;
    confirmDismissPR("77");
    check(`a card whose session is ${what} is removed without a question`,
      !open() && PENDING_DISMISS.has("77") && !ENDING_WORK.has("w1"));
    forget();
  }
  STATE.todos[0].pinned = false;
  WORK_FOLDED = { w1: ["77"] };

  // Deleting that work session alone, from its row on the card.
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
  check("deleting a work session asks first, naming it and what stops",
    open() && el("ask-ok").textContent === "Delete" && el("ask-ok").classList.contains("stop")
    && el("ask-text").textContent.startsWith("Delete this work session?\n\n“Flag fix”\n\nIt is still running,"),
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
  check("a card with no work session is removed without a question", !open() && PENDING_DISMISS.has("78"));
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

  BACKLOG_DATA = { items: [{ id: "q1", prompt: "queued work" }] };
  posted = [];
  pending = backlogAction("remove", "q1");
  check("removing a queued prompt asks first, quoting it",
    el("ask-text").textContent === "Remove this queued prompt?\n\n“queued work”"
    && el("ask-ok").classList.contains("stop"), el("ask-text").textContent);
  el("ask-cancel").click();
  await pending;
  check("and a cancel sends nothing", posted.length === 0, posted.join());

  STATE = { project: { self_review_comment: "/self-reviewed" } };
  PRVIEW = 412;
  posted = [];
  // Every click listener sees the press. `Element` only for their `instanceof` checks.
  globalThis.Element = class {};
  let pressed = "[data-pv-self-review]";
  const target = { closest: sel => (sel === pressed ? target : null) };
  const click = () => (document.listeners.click || []).forEach(fn => fn({ target, stopPropagation() {} }));
  click();
  check("Self-reviewed asks first, naming the comment and the pull request",
    open() && el("ask-text").textContent === "Post /self-reviewed on #412? It goes out under your GitHub name.");
  el("ask-cancel").click();
  await tick();
  check("a cancel posts nothing", posted.length === 0, posted.join());
  click();
  el("ask-ok").click();
  await tick();
  check("a confirm posts the self-review", posted.join() === '/api/pr/self-review {"pr":412}', posted.join());

  pressed = "[data-pv-merge]";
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

  process.exit(fails ? 1 : 0);
})();
