"use strict";

// ---------------------------------------------------------------------------
// Moving a task card to another repo's board
// ---------------------------------------------------------------------------
/* The card is made anew there and removed here. A session, its conversation and its branch belong
   to the board that started it, so the new card's session is told where to read them. */

/* Set while the compose sheet moves the card it edits. `cmd` is a command the card has of its own,
   "" for one that runs as written, or null for one that follows each repo's work prefix. `text` is
   the prompt the sheet opened with. `model` and `effort` are the card's own picks. */
let TODO_MOVING = null;

/* The tabs of the other running repos, which a card can move to. */
const moveTargets = () => (HOSTED ? repoTabs() : [])
  .filter(({ board }) => board.name !== HOSTED.name && REPO_READS.has(board.name));

/* Whether a card can move. One with a pull request stays, since that belongs to its repo. */
const canMoveCard = t => moveTargets().length > 0 && !((WORK_CARDS[t.id] || {}).prs || []).length;

/* The repo a removed card was moved to. */
const movedTo = t => (HOSTED ? repoLabel(t.moved_to) : t.moved_to);

const NUMBER_NOTE = "issue or pull request number without a repo in this message";

/* A sentence saying that the issue numbers in `text` belong to this repo, or "" when there are none.
   One that is not in `before`, the text ahead of any edits in the sheet, can mean the new repo. */
function numberNote(text, before = text) {
  const { repo } = STATE.project;
  // The digits in a file's path are no issue numbers.
  const numbers = from => findPaths(from).reduceRight((rest, { start, end }) => rest.slice(0, start) + rest.slice(end), from).match(/\d+/g) || [];
  const old = numbers(before);
  // A card moved before keeps the note of its first repo.
  if (!repo || !old.length || before.includes(NUMBER_NOTE)) return "";
  const typed = [...new Set(numbers(text))].filter(n => !old.includes(n)).map(n => `#${n}`).join(", ");
  return `${typed ? `Apart from ${typed}, an` : "An"} ${NUMBER_NOTE} means one of \`${repo}\`, unless I say otherwise.`;
}

function openMoveSheet(id) {
  const item = ((STATE && STATE.todos) || []).find(t => t.id === id), [target] = moveTargets();
  if (!item) { toast("that card is not on the board any more", null, true); return; }
  if (!target) { toast("no other repo is running", null, true); return; }
  composeReset();
  const [cmd, text] = composeSplit(item);
  TODO_EDITING = id;
  // The other repo's prefix must not go before a command of the card's own. Without a work prefix
  // here, that one is still in the text.
  const own = item.plain || (!cmd && COMMAND_WORD_RE.test(text));
  TODO_MOVING = { cmd: own ? cmd : null, text, model: item.model, effort: item.effort };
  el("compose-head").textContent = "Move to repo";
  el("todo-prompt").value = text;
  el("compose").hidden = false;
  navigate("todo");
  pickComposeRepo(target.board.name);
  el("todo-prompt").focus();
}

/* What moving a card takes along and leaves behind, or "" for one that never started and has no
   queued prompts. */
function moveWords(t) {
  const queued = backlogCount(`work-${t.id}`);
  const along = queued ? `${countWord(queued, "queued prompt")} ${queued === 1 ? "moves" : "move"} along.` : "";
  if (!t.session) return along;
  const { branch } = WORK_CARDS[t.id] || {}, facts = workFacts(t), here = repoLabel(HOSTED.name), there = repoLabel(COMPOSE_REPO);
  const own = branch && !isTrunk(branch)
    && (STATE.worktrees || []).some(w => w.branch === branch);
  return [
    t.running ? "This ends the running session." : "",
    facts.agent === "antigravity"
      ? "The new session starts without the earlier conversation, since a Gemini one can't be read."
      : facts.gone ? "The new session starts without the earlier conversation, since its file was not found."
      : "The new session is told to read the earlier conversation and carry on from there.",
    own ? `The code on ${branch} stays in ${here}, so ${there} would need it built again.`
      : "Its branch and files stay where they are.",
    along,
  ].filter(Boolean).join(" ");
}

function renderMoveNote() {
  const item = ((STATE && STATE.todos) || []).find(t => t.id === TODO_EDITING);
  const words = item ? moveWords(item) : "";
  el("compose-note").hidden = !words;
  el("compose-note").textContent = words;
}

/* Moves the sheet's card as `card`, its prompt and picks there, and starts it when `start` is set.
   The new card is made first and the old session ended before the new one starts, so a failure
   never loses the task and two sessions never work on it. The sheet stays open over the repo tabs
   until the end, since opening another repo stops this script. */
async function moveCard(card, start) {
  // The Start shortcut ignores disabled buttons.
  if (el("todo-start").disabled) return;
  const id = TODO_EDITING, repo = COMPOSE_REPO, there = repoLabel(repo);
  const item = ((STATE && STATE.todos) || []).find(t => t.id === id);
  if (!item) { toast("that card is not on the board any more", null, true); return; }
  const buttons = [el("todo-save"), el("todo-start")], pressed = buttons[start ? 1 : 0], label = pressed.innerHTML;
  // Read now, since closing the sheet clears `TODO_MOVING`.
  const opened = TODO_MOVING.text;
  // As on an edit, a changed prompt gets a new automatic title.
  const title = el("todo-prompt").value.trim() === opened.trim() ? item.auto_title : null;
  const joined = (...parts) => parts.filter(Boolean).join("\n\n");
  const failed = (what, { res, body }) => toast(`${what}: ${body.error || `that did not work (${res.status})`}`, null, true);
  let unanswered = "Not moved: this board did not answer", made = false;
  buttons.forEach(b => { b.disabled = true; });
  pressed.textContent = "Moving…";
  try {
    const res = await fetch(`${API}todo/handover?id=${encodeURIComponent(id)}`, { cache: "no-store" });
    const along = await res.json().catch(() => ({}));
    if (!res.ok) { failed("Not moved", { res, body: along }); return; }
    unanswered = `${there} did not answer, so the task stays here. Look there before you move it again`;
    const queue = (along.queue || []).map(p => joined(p, numberNote(p)));
    const prompt = joined(card.prompt, along.note, numberNote(card.prompt, opened));
    const added = await postTodo({ ...card, action: "add", prompt, title, name: item.title, queue, held: along.held }, repo);
    if (!added.res.ok) { failed(`Not moved, ${there}`, added); return; }
    // A board still on older code takes the card but drops its queue and its typed name without an
    // error. It never answers with `queued`, not even for a card without a queue.
    if (added.body.queued !== queue.length) {
      await postTodo({ action: "remove", id: added.body.added }, repo);
      toast(`Not moved: ${there} has to be restarted before it can take the card`, null, true);
      return;
    }
    made = true;
    unanswered = `The task is in ${there} now, but this board did not answer, so its card may still be here too`;
    const removed = await postTodo({ action: "remove", id, end: true, moved_to: repo });
    if (!removed.res.ok) { failed(`The task is in ${there} now, but its card here stayed`, removed); return; }
    unanswered = `Moved to ${there}, which did not answer when it was started`;
    const begun = start ? await postTodo({ action: "start", id: added.body.added }, repo) : null;
    if (begun && !begun.res.ok) failed(`Moved to ${there}, but not started`, begun);
    else if (begun) toast(`Moved to ${there} and started`, () => openRepo(repo, `work=${begun.body.session}`), false, "Open it");
    else toast(`Moved to ${there}`);
  } catch {
    toast(unanswered, null, true);
  } finally {
    buttons.forEach(b => { b.disabled = false; });
    pressed.innerHTML = label;
    // Also when a later step failed, since a second press would make another card.
    if (made && TODO_MOVING && TODO_EDITING === id) {
      el("todo-prompt").value = "";
      await todoAction("close");
    }
    readBoards();
    ETAG = null;
    await poll();
    render(true);
  }
}
