"use strict";

// ---------------------------------------------------------------------------
// Moving a task card to another repo's board
// ---------------------------------------------------------------------------
/* The card is made anew there and removed here. A session, its conversation and its branch belong
   to the board that started it, so the new card's session is told where to read them. */

/* Set while the compose sheet moves the card it edits. `cmd` is a command the card has of its own,
   "" for one that runs as written, or null for one that follows each repo's work prefix. `text` is
   the prompt the sheet opened with. `model` and `effort` are the card's own picks. `state` is the
   picked repo's snapshot, used while that repo restarts and is not read. */
let TODO_MOVING = null;

/* Whether a move is being sent. The Start shortcut ignores disabled buttons, so a second press is
   refused here. */
let MOVE_RUNNING = false;

/* The tabs of the other running repos, which a card can move to. */
const moveTargets = () => (HOSTED ? repoTabs() : [])
  .filter(({ board }) => board.name !== HOSTED.name && REPO_READS.has(board.name));

/* Whether a card can move. One with a pull request stays, since that belongs to its repo. */
const canMoveCard = t => moveTargets().length > 0 && !((WORK_CARDS[t.id] || {}).prs || []).length;

/* The repo a removed card was moved to. */
const movedTo = t => (HOSTED ? repoLabel(t.moved_to) : t.moved_to);

/* `text` with the card's `issues` named in full, since a bare number means another issue in the repo
   the card moves to. `<number>` is what the prompt for several issues writes in its commands. */
function qualifyIssues(text, issues) {
  const { repo } = STATE.project;
  if (!repo || !(issues || []).length) return text;
  const number = `(${[...issues, "<number>"].join("|")})(?!\\d)`;
  return text.replace(new RegExp(`gh issue ([a-z]+) ${number}(?! (?:--repo|-R))`, "g"), `gh issue $1 $2 --repo ${repo}`)
    .replace(new RegExp(`(^|[^\\w/])#${number}`, "g"), `$1${repo}#$2`);
}

/* A `gh` command that names its repo, so its numbers need no note. Case matters, since `-r` adds a
   reviewer. */
const NAMED_REPO_RE = /\bgh (?:issue|pr) (?:(?!gh )[^\n`;&|,])*?(?:--repo[ =]|-R[ =]?(?=[\w.-]+\/))\S+(?: \d+)*/g;

/* A word that can be joined to an issue or pull request number, as in `PR15` or `Closes#15`. */
const NUMBER_WORD = "(?:gh|prs?|pulls?|issues?|close[sd]?|fix(?:es|ed)?|resolve[sd]?)";

/* The numbers that are clearly no bare issue number: they name their repo, or are part of a version,
   date, time, percentage or word. Every other number counts, however it is written. A plain count
   then only adds a harmless note, while a missed number would point at the wrong repo. Names are
   bounded, since a long run of letters would take seconds otherwise. */
const REPO_NAME = "[\\w.-]{1,100}";
const NOT_BARE_RE = new RegExp([
  "https?://[^\\s|)\\]>\"'`,]+",
  `(?<![\\w.-])${REPO_NAME}/${REPO_NAME}/(?:pull|issues)/\\d+`,
  `(?:(?<![\\w.-])${REPO_NAME}/${REPO_NAME}|\\b(?!${NUMBER_WORD}#)(?=[a-z])${REPO_NAME})#\\d+(?:[/–—-]#?\\d+)*`,
  "\\b\\d{4}-\\d{2}-\\d{2}\\b", "\\b\\d{1,2}:\\d{2}\\b", "(?<!\\d)\\d+%",
  "\\b\\w*\\d(?:\\.\\d+)+",
  `\\b(?!${NUMBER_WORD}_?\\d)(?=\\w*[a-z])\\w*\\d\\w*`,
].join("|"), "gi");

/* How a note on bare numbers starts, which also finds the ones from earlier moves. */
const BARE_NUMBER_NOTE = "Issue and pull request numbers from";

/* A note naming the bare numbers in `text` that belong to this repo, or "" when there are none. A
   number that is not in `before` was typed in the sheet, so it can mean the repo the card moves to.
   One that an earlier note names belongs to the repo named there. */
function bareNumberNote(text, before = text) {
  const { repo } = STATE.project;
  const numbers = from => from.replace(NAMED_REPO_RE, " ").replace(NOT_BARE_RE, " ").match(/\d+/g) || [];
  const isNote = line => line.startsWith(BARE_NUMBER_NOTE), lines = text.split("\n");
  const old = numbers(before);
  // Only the list at a note's end, since the name of its repo can have a number too.
  const noted = numbers(lines.filter(isNote).map(line => line.slice(line.lastIndexOf(":"))).join("\n"));
  const own = [...new Set(numbers(lines.filter(line => !isNote(line)).join("\n")))].filter(n => old.includes(n) && !noted.includes(n));
  if (!repo || !own.length) return "";
  return `${BARE_NUMBER_NOTE} \`${repo}\` in this message, unless I say otherwise: ${own.map(n => `#${n}`).join(", ")}.`;
}

function openMoveSheet(id) {
  const item = ((STATE && STATE.todos) || []).find(t => t.id === id), [target] = moveTargets();
  if (!item) { toast("that card is not on the board any more", null, true); return; }
  if (!target) { toast("no other repo is running", null, true); return; }
  composeReset();
  // Set before the split, which looks for the command among those of the sheet's model.
  renderModels(item.model || "");
  setComposePicks(item.model, item.effort);
  // Without a work prefix every card runs as written, so its text can start with a command of its own.
  const [cmd, own] = composeSplit(workPrefixCommand() ? item : { ...item, plain: true });
  const text = qualifyIssues(own, item.issues);
  TODO_EDITING = id;
  // The other repo's prefix must not go before a command the board never listed, which stays in the
  // text, or before a card saved to run as written.
  const follows = cmd === workPrefixCommand() && (cmd || (!item.plain && !COMMAND_WORD_RE.test(text)));
  TODO_MOVING = { cmd: follows ? null : cmd, text, model: item.model, effort: item.effort };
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
   never loses the task and two sessions never work on it. When the old card can't be removed, the
   new one is taken back. The sheet stays open over the repo tabs until the end, since opening
   another repo stops this script. */
async function moveCard(card, start) {
  if (MOVE_RUNNING) return;
  const id = TODO_EDITING, repo = COMPOSE_REPO, there = repoLabel(repo);
  const item = ((STATE && STATE.todos) || []).find(t => t.id === id);
  if (!item) { toast("that card is not on the board any more", null, true); return; }
  const buttons = [el("todo-save"), el("todo-start")], pressed = buttons[start ? 1 : 0], label = pressed.innerHTML;
  // Read now, since closing the sheet clears `TODO_MOVING`.
  const opened = TODO_MOVING.text;
  // An automatic title belongs to the text it was made for. Without one, the other board makes a new one.
  const title = el("todo-prompt").value.trim() === opened.trim() ? item.auto_title : null;
  const joined = (...parts) => parts.filter(Boolean).join("\n\n");
  const reason = ({ res, body }) => body.error || `that did not work (${res.status})`;
  const failed = (what, reply) => toast(`${what}: ${reason(reply)}`, null, true);
  // Takes the new card back and says why. Returns whether it is gone.
  const undo = async (added, why) => {
    const undone = await postTodo({ action: "remove", id: added.body.added }, repo).catch(() => null);
    const gone = !!undone && undone.res.ok;
    toast(`Not moved: ${why}${gone ? "" : `. A copy of the card is still in ${there}`}`, null, true);
    return gone;
  };
  let unanswered = "Not moved: this board did not answer", made = false;
  MOVE_RUNNING = true;
  buttons.forEach(b => { b.disabled = true; });
  pressed.textContent = "Moving…";
  try {
    const res = await fetch(`${API}todo/handover?id=${encodeURIComponent(id)}`, { cache: "no-store" });
    const along = await res.json().catch(() => ({}));
    if (!res.ok) { failed("Not moved", { res, body: along }); return; }
    unanswered = `${there} did not answer, so the task stays here. Look there before you move it again`;
    const queue = (along.queue || []).map(p => qualifyIssues(p, item.issues)).map(p => joined(p, bareNumberNote(p)));
    const queued = queue.length, prompt = joined(card.prompt, along.note, bareNumberNote(card.prompt, opened));
    const added = await postTodo({ ...card, action: "add", prompt, title, name: item.title, queue, held: along.held }, repo);
    if (!added.res.ok) { failed(`Not moved, ${there}`, added); return; }
    // A board still on older code takes the card but drops its queue and its typed name without an
    // error. It never answers with `queued`, not even for a card without a queue.
    if (added.body.queued !== queued) {
      await undo(added, `${there} has to be restarted before it can take the card`);
      return;
    }
    made = true;
    unanswered = `The task is in ${there} now, but this board did not answer, so its card may still be here too`;
    const removed = await postTodo({ action: "remove", id, end: true, moved_to: repo });
    if (!removed.res.ok) { made = !await undo(added, reason(removed)); return; }
    unanswered = `Moved to ${there}, which did not answer when it was started`;
    const begun = start ? await postTodo({ action: "start", id: added.body.added }, repo) : null;
    if (begun && !begun.res.ok) failed(`Moved to ${there}, but not started`, begun);
    else if (begun) toast(`Moved to ${there} and started`, () => openRepo(repo, `work=${begun.body.session}`), false, "Open it");
    else toast(`Moved to ${there}`);
  } catch {
    toast(unanswered, null, true);
  } finally {
    MOVE_RUNNING = false;
    buttons.forEach(b => { b.disabled = false; });
    pressed.innerHTML = label;
    // Also when a later step failed but the new card is still there, since a second press would
    // make another one.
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
