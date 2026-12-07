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
toast = () => {};
poll = async () => {};
render = () => {};
renderBacklog = () => {};
fetch = async (url, opts) => {
  posted.push(`${url} ${opts.body}`);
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

  // The callers, through the real dialog.
  STATE = { todos: [{ id: "a1", prompt: "the prompt", title: "", running: false }] };
  posted = [];
  let pending = todoAction("rename", "a1");
  check("Rename asks for the name with its exact wording",
    el("ask-text").textContent === "Name this card. Leave it empty to go back to the prompt.");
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
  const target = { closest: sel => (sel === "[data-pv-self-review]" ? target : null) };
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

  process.exit(fails ? 1 : 0);
})();
