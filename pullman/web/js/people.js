"use strict";

// ---------------------------------------------------------------------------
// Completing an `@name` in a comment box
// ---------------------------------------------------------------------------
// Typing `@` in a `.pvta` box lists the people GitHub lets a comment mention. The list sits
// outside every part of the page that redraws, and follows the box that has the focus.

// As many as GitHub shows.
const PEOPLE_ROWS = 5;
// How long typing rests before GitHub is asked.
const PEOPLE_WAIT_MS = 200;
// How long GitHub is left alone after it did not answer.
const PEOPLE_RETRY_MS = 30000;
// How long answers are used before they are read again.
const PEOPLE_KEEP_MS = 600000;
// GitHub's answers by the text they were asked with, as `{ people, more }`. `more` says that
// the list was cut, so a longer text can find others.
const PEOPLE_FOUND = new Map();
// When the first of those answers came, when GitHub last failed, and the text being asked.
const PEOPLE_READ = { since: 0, failed: 0, asking: null, timer: 0 };
// The open list: the `@` it completes as { box, start, typed }, its rows, the picked login
// and what is drawn. `dismissed` is the `@` that Escape closed it on.
const PEOPLE_LIST = { at: null, rows: [], pick: "", html: "", dismissed: "" };

const plainName = text => String(text || "").normalize("NFD").replace(/\p{M}/gu, "").toLowerCase();
const peopleBox = box => !!(box && box.matches && box.matches("textarea.pvta"));
const sameAt = at => `${at.box}@${at.start}`;

/* Whether the end of `text` is inside a code fence or a code span, where GitHub links no name. */
function endsInCode(text) {
  if ((text.match(/^ {0,3}(```|~~~)/gm) || []).length % 2) return true;
  return (text.slice(text.lastIndexOf("\n") + 1).match(/`/g) || []).length % 2 === 1;
}

/* The `@name` the caret of `box` is at the end of, or null. */
function typedName(box) {
  const caret = box.selectionStart;
  if (caret == null || caret !== box.selectionEnd) return null;
  const before = box.value.slice(0, caret);
  // The underscore is in the logins of managed accounts.
  const found = /(?:^|[\s([])@([a-z0-9_-]{0,39})$/i.exec(before);
  if (!found || endsInCode(before)) return null;
  return { box: box.dataset.pvrDraft || box.id, start: caret - found[1].length - 1, typed: found[1].toLowerCase() };
}

/* The people who wrote in the open conversation, its author first, then the latest. Commit
   authors and reviewers are left out, since those can be a git name or a team's. */
function conversationPeople() {
  const conv = (PR_CONV.get(String(PRVIEW)) || {}).data;
  if (!conv) return [];
  const wrote = (conv.timeline || []).flatMap(e => (e.kind === "thread" ? e.comments || []
    : e.kind === "comment" || e.kind === "review" ? [e] : []));
  // `ghost` stands for a deleted account. Copilot's bots do not answer to their own logins,
  // and a person holds one of them.
  return [conv, ...wrote.reverse()].filter(e => e.author && e.author !== "ghost" && !(e.bot && /^copilot-/i.test(e.author)))
    .map(e => ({ login: e.author, name: "", bot: !!e.bot }));
}

/* GitHub's answer closest to `typed`: the one for it, else for the longest text it starts with. */
function peopleAnswer(typed) {
  for (let n = typed.length; n >= 0; n--) {
    const answer = PEOPLE_FOUND.get(typed.slice(0, n));
    if (answer) return { ...answer, full: !answer.more || n === typed.length };
  }
  return { people: [], full: false };
}

/* How well a person matches `typed`, 0 the best, or -1 for no match. */
function peopleRank(person, typed) {
  const login = plainName(person.login), name = plainName(person.name);
  if (login.startsWith(typed)) return 0;
  if (name.split(/\s+/).some(word => word.startsWith(typed))) return 1;
  return login.includes(typed) || name.includes(typed) ? 2 : -1;
}

/* The people to offer for `typed`, best match first. Equal matches put the conversation's
   people first and yourself last. */
function peopleMatches(typed) {
  const known = new Map(peopleAnswer(typed).people.map(p => [p.login.toLowerCase(), p]));
  const all = new Map();
  for (const p of [...conversationPeople(), ...known.values()]) {
    const key = p.login.toLowerCase();
    if (!all.has(key)) all.set(key, known.get(key) || p);
  }
  const me = reviewViewer().toLowerCase();
  const order = p => peopleRank(p, typed) * 2 + (p.login.toLowerCase() === me ? 1 : 0);
  return [...all.values()].filter(p => peopleRank(p, typed) >= 0).sort((a, b) => order(a) - order(b)).slice(0, PEOPLE_ROWS);
}

/* Asks GitHub for the people matching what is typed, unless that is known or being asked.
   Everyone is asked for first, which is all a small repository ever needs. */
function askPeople() {
  clearTimeout(PEOPLE_READ.timer);
  const typed = PEOPLE_LIST.at.typed;
  if (PEOPLE_READ.asking != null || peopleAnswer(typed).full || Date.now() - PEOPLE_READ.failed < PEOPLE_RETRY_MS) return;
  if (!PEOPLE_FOUND.has("")) readPeople("");
  else PEOPLE_READ.timer = setTimeout(() => readPeople(typed), PEOPLE_WAIT_MS);
}

async function readPeople(typed) {
  PEOPLE_READ.asking = typed;
  try {
    let answer = { people: FIXTURE_STATE && FIXTURE_STATE.people, more: false };
    if (!FIXTURE) {
      const res = await fetchWithin(`${API}mentionable?${new URLSearchParams({ q: typed })}`, {}, REF_TIMEOUT_MS);
      if (!res.ok) throw new Error(`status ${res.status}`);
      answer = await res.json();
    }
    if (!PEOPLE_FOUND.size) PEOPLE_READ.since = Date.now();
    PEOPLE_FOUND.set(typed, answer);
    for (const p of answer.people) if (p.avatar) PR_AVATARS.set(p.login, p.avatar);
  } catch (err) {
    // The conversation's people are still offered.
    PEOPLE_READ.failed = Date.now();
  }
  PEOPLE_READ.asking = null;
  settlePeople();
}

const peopleRow = (p, on) => `<div class="person" role="option" id="people-${esc(p.login)}" data-login="${esc(p.login)}" aria-selected="${on}">${
  pvAvatar(p.login, p.bot, "xs")}<b>${esc(p.login)}</b>${p.name ? `<bdi>${esc(p.name)}</bdi>` : ""}${pvBot(p.bot)}</div>`;

/* Puts the list under the `@`, or above it when there is no room below. A hidden copy of the
   box, cut after the name, says where the browser draws the `@`. */
function placePeople(box) {
  const ruler = el("people-ruler"), mark = document.createElement("span");
  ruler.style.width = `${box.clientWidth + 2 * box.clientLeft}px`;
  ruler.textContent = box.value.slice(0, PEOPLE_LIST.at.start);
  mark.textContent = box.value.slice(PEOPLE_LIST.at.start, box.selectionStart);
  ruler.appendChild(mark);
  const at = box.getBoundingClientRect(), list = el("people"), size = list.getBoundingClientRect();
  const top = at.top + box.clientTop + mark.offsetTop - box.scrollTop;
  const below = top + mark.offsetHeight + 4;
  const left = at.left + box.clientLeft + mark.offsetLeft;
  list.style.left = `${Math.max(8, Math.min(left, innerWidth - size.width - 8))}px`;
  list.style.top = `${below + size.height > innerHeight - 8 ? top - size.height - 4 : below}px`;
}

/* Draws the open list for what is typed now. It closes once the caret has left the name. A
   redraw of the page replaces the box, so the box is the one that has the focus. */
function settlePeople() {
  const list = PEOPLE_LIST;
  if (!list.at) return;
  const box = document.activeElement;
  const at = peopleBox(box) ? typedName(box) : null;
  if (!at || sameAt(at) !== sameAt(list.at)) {
    hidePeople();
    return;
  }
  list.at = at;
  list.rows = peopleMatches(at.typed);
  // A late answer keeps the picked person, so Enter never takes someone who just moved there.
  if (!list.rows.some(p => p.login === list.pick)) list.pick = list.rows.length ? list.rows[0].login : "";
  const host = el("people");
  const html = list.rows.map(p => peopleRow(p, p.login === list.pick)).join("");
  if (html !== list.html) host.innerHTML = list.html = html;
  host.hidden = !list.rows.length;
  if (host.hidden) box.removeAttribute("aria-activedescendant");
  else {
    box.setAttribute("aria-controls", "people");
    box.setAttribute("aria-activedescendant", `people-${list.pick}`);
    placePeople(box);
  }
  askPeople();
}

function hidePeople() {
  clearTimeout(PEOPLE_READ.timer);
  PEOPLE_LIST.at = null;
  el("people").hidden = true;
  const box = document.activeElement;
  if (peopleBox(box)) box.removeAttribute("aria-activedescendant");
}

/* Opens, updates or closes the list after typing in `box`. */
function typePeople(box) {
  const at = typedName(box);
  if (!at) {
    PEOPLE_LIST.dismissed = "";
    hidePeople();
    return;
  }
  if (PEOPLE_LIST.dismissed === sameAt(at)) return;
  if (!PEOPLE_LIST.at && Date.now() - PEOPLE_READ.since > PEOPLE_KEEP_MS) PEOPLE_FOUND.clear();
  Object.assign(PEOPLE_LIST, { at, pick: "" });
  settlePeople();
}

/* Writes `login` over the name being typed, up to the end of that word. */
function choosePerson(login) {
  const box = document.activeElement, { start } = PEOPLE_LIST.at;
  const rest = /^[\w-]*/.exec(box.value.slice(box.selectionStart))[0];
  box.setSelectionRange(start, box.selectionStart + rest.length);
  hidePeople();
  insertText(box, `@${login} `);
  // The browsers without `insertText` announce no input.
  reviewInput({ target: box });
}

/* The keys of the open list. Any other key goes to the text box. */
function peopleKey(ev) {
  const list = PEOPLE_LIST;
  // Safari gives the Enter that ends an IME composition only by its key code, 229.
  if (!list.at || el("people").hidden || ev.isComposing || ev.keyCode === 229 || ev.ctrlKey || ev.metaKey || ev.altKey || ev.shiftKey) return;
  const step = { ArrowDown: 1, ArrowUp: list.rows.length - 1 }[ev.key];
  if (step) {
    const from = list.rows.findIndex(p => p.login === list.pick);
    list.pick = list.rows[(from + step) % list.rows.length].login;
    settlePeople();
  } else if (ev.key === "Enter" || ev.key === "Tab") choosePerson(list.pick);
  else if (ev.key === "Escape") {
    list.dismissed = sameAt(list.at);
    hidePeople();
  } else return;
  ev.preventDefault();
  ev.stopPropagation();
}

document.addEventListener("input", ev => { if (peopleBox(ev.target)) typePeople(ev.target); });
// Captured, so that Escape closes the list before the view under it.
document.addEventListener("keydown", peopleKey, true);
document.addEventListener("selectionchange", settlePeople);
// Deferred, since a redraw takes the focus away and gives it back.
document.addEventListener("focusout", () => { if (PEOPLE_LIST.at) setTimeout(settlePeople); });
document.addEventListener("scroll", settlePeople, true);
addEventListener("resize", settlePeople);
el("people").addEventListener("mousedown", ev => {
  // The box keeps the focus.
  ev.preventDefault();
  const row = ev.target.closest("[data-login]");
  if (row && PEOPLE_LIST.at && !ev.button) choosePerson(row.dataset.login);
});
