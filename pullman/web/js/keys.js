"use strict";

// ---------------------------------------------------------------------------
// Keyboard shortcuts: the one table the page reads for every key it answers to.
// ---------------------------------------------------------------------------
// A binding is its modifiers and key joined by `+`, such as `mod+shift+enter`.
// `mod` is ⌘ or Ctrl, `meta` is ⌘ alone (Super off macOS) and `ctrl` is Ctrl alone.
// The board stores only the bindings moved off these defaults, and `settings.SHORTCUTS`
// lists the same ids. A `field` command answers only inside its own text box.
const KEYMAP = [
  { id: "ask", label: "Quick chat", where: "Anywhere", keys: "mod+k" },
  { id: "aside", label: "Ask the session on the side", where: "Agent view", keys: "mod+;", agent: true },
  { id: "runpr", label: "Run a PR", where: "App runner", keys: "mod+k", shares: "ask" },
  { id: "new", label: "New task", where: "Anywhere", keys: "mod+n" },
  { id: "close", label: "Close the open view", where: "Anywhere", keys: "meta+w",
    note: "Ctrl-W stays with the terminal, where it deletes a word." },
  { id: "undo", label: "Put back the last removed card", where: "Board", keys: "meta+z" },
  { id: "start", label: "Save and start", where: "New task", keys: "mod+enter", field: true },
  { id: "save", label: "Save without starting", where: "New task", keys: "mod+shift+enter", field: true },
  { id: "queue", label: "Add to the session's queue", where: "PR view", keys: "mod+enter", field: true },
  { id: "settings", label: "Open settings", where: "Anywhere", keys: "mod+," },
  // The repo tabs, in their order. A browser keeps these keys for its own tabs, the desktop app does not.
  { id: "repo1", label: "Show the repo in tab 1", where: "Anywhere", keys: "mod+1" },
  { id: "repo2", label: "Show the repo in tab 2", where: "Anywhere", keys: "mod+2" },
  { id: "repo3", label: "Show the repo in tab 3", where: "Anywhere", keys: "mod+3" },
  { id: "repo4", label: "Show the repo in tab 4", where: "Anywhere", keys: "mod+4" },
  { id: "repo5", label: "Show the repo in tab 5", where: "Anywhere", keys: "mod+5" },
  { id: "repo6", label: "Show the repo in tab 6", where: "Anywhere", keys: "mod+6" },
  { id: "repo7", label: "Show the repo in tab 7", where: "Anywhere", keys: "mod+7" },
  { id: "repo8", label: "Show the repo in tab 8", where: "Anywhere", keys: "mod+8" },
  { id: "repo9", label: "Show the repo in tab 9", where: "Anywhere", keys: "mod+9" },
  // Positions in the board's visible row, including its tools.
  { id: "board1", label: "Open board tab 1", where: "Board tabs", keys: "alt+1",
    note: "Hold Alt or Option to see the shortcuts. Only visible tabs count." },
  { id: "board2", label: "Open board tab 2", where: "Board tabs", keys: "alt+2" },
  { id: "board3", label: "Open board tab 3", where: "Board tabs", keys: "alt+3" },
  { id: "board4", label: "Open board tab 4", where: "Board tabs", keys: "alt+4" },
  { id: "board5", label: "Open board tab 5", where: "Board tabs", keys: "alt+5" },
  { id: "board6", label: "Open board tab 6", where: "Board tabs", keys: "alt+6" },
  { id: "board7", label: "Open board tab 7", where: "Board tabs", keys: "alt+7" },
  { id: "board8", label: "Open board tab 8", where: "Board tabs", keys: "alt+8" },
];
// Tab shortcuts, in display order.
const REPO_KEYS = KEYMAP.filter(s => /^repo\d$/.test(s.id)).map(s => s.id);
const BOARD_KEYS = KEYMAP.filter(s => /^board\d$/.test(s.id)).map(s => s.id);

// Listed in Settings, never rebound. `keys` is shown as written, `chords` are refused to a rebind.
const FIXED_KEYS = [
  { keys: "Esc", label: "Close a dialog, the palette, the runner or Settings", where: "Anywhere", chords: ["escape"] },
  { keys: "Esc", label: "Clear the merge queue search", where: "Search box" },
  { keys: "⌥ ← →", label: "Move the repo tab that has the focus. Dragging it does the same", where: "Repo tabs" },
  { keys: "↑ ↓ ↩", label: "Move and pick", where: "Palette, accounts list" },
  { keys: "j  k  ↩", label: "Move and open", where: "Issues" },
  { keys: "x", label: "Select for the actions above the list", where: "Issues" },
  { keys: "/", label: "Search the issues", where: "Issues" },
  { keys: "/", label: "Search the pull requests", where: "Pull requests" },
  { keys: "/", label: "Find a task", where: "Tasks" },
  { keys: "n  p", label: "Next and previous open thread", where: "Conversation tab" },
  { keys: "↑ ↓  j  k", label: "Step through the commits", where: "Commits tab" },
  { keys: "/", label: "Filter the commits", where: "Commits tab" },
  { keys: "1 – 9", label: "Pick an answer to the coordinator's question", where: "Coordinator briefing" },
  { keys: "o", label: "Answer the coordinator's question in your own words", where: "Coordinator briefing" },
  { keys: "← →", label: "Move between the coordinator's questions", where: "Coordinator briefing" },
  { keys: "← →", label: "Move between the pictures of a session", where: "Attached picture" },
  { binding: "mod+a", label: "Select the whole log", where: "App runner log", chords: ["meta+a"] },
  { binding: "meta+c", label: "Copy the selection", where: "Terminal", chords: ["meta+c"] },
  { binding: "shift+enter", label: "New line instead of send", where: "Terminal" },
  { keys: "Ctrl + any key", label: "Goes to the session, so Ctrl-C interrupts", where: "Terminal" },
  { keys: "y  a  n  x", label: "Allow, allow for this session, decline, or decline and stop", where: "Agent view", agent: true },
  { keys: "1 – 9", label: "Pick an answer to the agent's question", where: "Agent view", agent: true },
  { keys: "o", label: "Answer the question in your own words", where: "Agent view", agent: true },
  { keys: "← →", label: "Move between the agent's questions", where: "Agent view", agent: true },
  { keys: "⇥", label: "Move between the requests waiting on you", where: "Agent view", agent: true },
  { keys: "Esc", label: "Stop the agent's turn", where: "Agent view", agent: true },
  { binding: "ctrl+b", label: "Move Claude's running command or subagent to the background", where: "Agent view",
    agent: true, chords: ["ctrl+b"] },
  { keys: "Esc", label: "Stop the agent's turn, or leave the message box when none runs", where: "Agent view message box", agent: true },
  { keys: "/  $", label: "Write a message, starting with a skill", where: "Agent view", agent: true },
  { keys: "↑  ↓", label: "Bring back the messages you sent in this session", where: "Agent view message box", agent: true },
  { binding: "meta+q", label: "Quit, when held", where: "App window", app: true, chords: ["meta+q"] },
  { binding: "meta+r", label: "Reload", where: "App window", app: true, chords: ["meta+r"] },
  { binding: "meta+f", label: "Full screen", where: "App window", app: true, chords: ["meta+f"] },
  { binding: "meta+h", label: "Hide", where: "App window", app: true, chords: ["meta+h"] },
];

// Keys the system, the browser or the app's Edit menu hold, with who holds them.
// Each is stored as the presses `chordsOf` names, so a binding in any modifier order matches.
const RESERVED_KEYS = {};
for (const [binding, holder] of Object.entries({
  "meta+v": "Paste", "meta+x": "Cut", "meta+shift+z": "Redo", "meta+alt+shift+v": "Paste as plain text",
  "meta+t": "the browser's new tab", "meta+l": "the browser's address bar", "meta+p": "Print",
  "meta+0": "the zoom reset",
}).concat(FIXED_KEYS.flatMap(k => (k.chords || []).map(chord => [chord, k.label])))) {
  for (const chord of chordsOf(binding)) RESERVED_KEYS[chord] = holder;
}

const KEY_MAC = /Mac|iPhone|iPad/.test((typeof navigator !== "undefined" && navigator.platform) || "");
// The keys `settings.clean_key` accepts, so the page never offers one the board refuses.
const KEY_NAME = /^(?:[a-z0-9]|f(?:[1-9]|1[0-2])|enter|space|tab|backspace|delete|escape|arrow(?:up|down|left|right)|[,./;'[\]\\`=-])$/;
const KEY_MODS = ["mod", "meta", "ctrl", "alt", "shift"];

function shortcut(id) {
  return KEYMAP.find(s => s.id === id) || null;
}

/* The keys `id` runs on: its entry in `changes`, else the board's override, else the default. */
function bindingOf(id, changes) {
  if (changes && id in changes) return changes[id];
  return (boardSetting("keys") || {})[id] || (shortcut(id) || {}).keys || "";
}

function splitBinding(binding) {
  const parts = String(binding || "").split("+");
  const key = parts.pop();
  return { mods: new Set(parts), key };
}

/* The concrete presses a binding answers, such as `ctrl+k` and `meta+k` for `mod+k`. */
function chordsOf(binding) {
  const { mods, key } = splitBinding(binding);
  const base = ["ctrl", "alt", "shift", "meta"].filter(m => mods.has(m));
  const join = extra => ["ctrl", "alt", "shift", "meta"]
    .filter(m => base.includes(m) || m === extra).concat([key]).join("+");
  return mods.has("mod") ? [join("ctrl"), join("meta")] : [join(null)];
}

/* The key a press names, or null for a lone modifier. A letter or digit is read as
   typed, so it follows the keyboard layout. When Shift or Alt turned it into another
   character, the key's position names it instead. */
function eventKey(ev) {
  const key = String(ev.key || "").toLowerCase();
  if (/^[a-z0-9]$/.test(key)) return key;
  const at = /^(?:Key([A-Z])|Digit(\d))$/.exec(ev.code || "");
  if (at) return (at[1] || at[2]).toLowerCase();
  if (["meta", "control", "shift", "alt", "os", ""].includes(key)) return null;
  return key === " " ? "space" : key;
}

/* A press as a binding, such as `meta+shift+k`, or null for a lone modifier. */
function bindingFromEvent(ev) {
  const key = eventKey(ev);
  if (!key) return null;
  return [ev.ctrlKey && "ctrl", ev.altKey && "alt", ev.shiftKey && "shift", ev.metaKey && "meta"]
    .filter(Boolean).concat([key]).join("+");
}

/* Whether `ev` is the press `id` is bound to. `anyShift` also takes it with Shift held. */
function shortcutIs(id, ev, anyShift) {
  const pressed = bindingFromEvent(ev);
  if (!pressed) return false;
  const chords = chordsOf(bindingOf(id));
  if (!anyShift) return chords.includes(pressed);
  const plain = c => c.replace(/(^|\+)shift(?=\+)/, "").replace(/^\+/, "");
  return chords.map(plain).includes(plain(pressed));
}

const KEY_GLYPHS = {
  enter: "↩", escape: "Esc", space: "Space", tab: "⇥", backspace: "⌫", delete: "⌦",
  arrowup: "↑", arrowdown: "↓", arrowleft: "←", arrowright: "→",
};

/* How a binding is shown: `⇧⌘K` on macOS, `Ctrl+Shift+K` elsewhere. */
function keyLabel(binding) {
  const { mods, key } = splitBinding(binding);
  const name = KEY_GLYPHS[key] || key.toUpperCase();
  if (KEY_MAC) {
    const marks = [["ctrl", "⌃"], ["alt", "⌥"], ["shift", "⇧"], ["meta", "⌘"], ["mod", "⌘"]];
    return marks.filter(([m]) => mods.has(m)).map(([, g]) => g).join("") + name;
  }
  const words = [["mod", "Ctrl"], ["ctrl", "Ctrl"], ["alt", "Alt"], ["shift", "Shift"], ["meta", "Super"]];
  return words.filter(([m]) => mods.has(m)).map(([, w]) => w).concat([name]).join("+");
}

function shortcutLabel(id) {
  return keyLabel(bindingOf(id));
}

// The places whose commands answer beside those of another place.
const KEY_BESIDE = { "Board tabs": ["Board", "App runner", "Agent view"], "Agent view": ["PR view"] };
const KEY_OVERLAP = (a, b) => a === b || a === "Anywhere" || b === "Anywhere"
  || (KEY_BESIDE[a] || []).includes(b) || (KEY_BESIDE[b] || []).includes(a);

/* Why `binding` cannot go to `id`, as `{kind, text, other}`, or null when it is free.
   `kind` is `taken` by another command, `fixed` or `terminal`. Every other command is
   read on its keys in `changes`, when it has an entry there. */
function keyConflict(id, binding, changes) {
  const me = shortcut(id);
  const { mods, key } = splitBinding(binding);
  const label = keyLabel(binding);
  if (!KEY_NAME.test(key) || [...mods].some(m => !KEY_MODS.includes(m))) {
    return { kind: "fixed", text: `The board cannot keep ${label} as a shortcut. Try a letter, a digit or a function key.` };
  }
  if (!["mod", "meta", "ctrl", "alt"].some(m => mods.has(m)) && !/^f\d+$/.test(key)) {
    return { kind: "fixed", text: `${label} alone would be typed into a text box. Hold ${KEY_MAC ? "⌘, ⌥ or ⌃" : "Alt or Super"} with it.` };
  }
  if (mods.has("ctrl") && !["mod", "meta", "alt"].some(m => mods.has(m)) && /^[a-z]$/.test(key)) {
    return { kind: "terminal", text: `${label} goes to the terminal, where the session reads every Ctrl key.` };
  }
  const chords = chordsOf(binding);
  const held = chords.find(c => RESERVED_KEYS[c]);
  if (held) return { kind: "fixed", text: `${label} is ${RESERVED_KEYS[held]}.` };
  // The Edit menu holds ⌘Z too. Only `undo` may share it, since it answers outside text boxes.
  if (id !== "undo" && chords.includes("meta+z")) return { kind: "fixed", text: `${label} is Undo.` };
  const other = KEYMAP.find(s => s.id !== id && s.shares !== id && me.shares !== s.id
    && KEY_OVERLAP(s.where, me.where) && chordsOf(bindingOf(s.id, changes)).some(c => chords.includes(c)));
  if (other) return { kind: "taken", text: `${label} already runs “${other.label}”.`, other };
  return null;
}

/* The overrides with `id` on `binding`, leaving out every binding back on its default. */
function keysWith(changes) {
  const next = {};
  for (const s of KEYMAP) {
    const binding = bindingOf(s.id, changes);
    if (binding !== s.keys) next[s.id] = binding;
  }
  return next;
}

/* Writes the current keys into every hint and title that names one. */
function renderKeyHints() {
  document.querySelectorAll("[data-keycap]").forEach(node => {
    node.textContent = shortcutLabel(node.dataset.keycap);
  });
  document.querySelectorAll("[data-keytitle]").forEach(node => {
    const [id, ...words] = node.dataset.keytitle.split(" ");
    node.title = `${words.join(" ")} (${shortcutLabel(id)})`;
  });
}

// Match clicks and hints to the same visible positions. Leave a key already
// assigned before board shortcuts existed with the command the user chose.
function boardTabShortcuts() {
  let at = 0;
  return [...document.querySelectorAll("[data-board-tab]")].map(tab => {
    const id = tab.hidden ? null : BOARD_KEYS[at++];
    return { tab, id };
  });
}

function boardKeyAvailable(id) {
  return !keyConflict(id, bindingOf(id));
}

// An optional tab can appear or disappear during a poll while Option is held.
let BOARD_KEYS_SHOWN = false;
function showBoardKeys(show) {
  if (!show && !BOARD_KEYS_SHOWN) return;
  BOARD_KEYS_SHOWN = show;
  for (const { tab, id } of boardTabShortcuts()) {
    const key = show && id && /^alt\+([a-z0-9])$/.exec(bindingOf(id));
    if (key && boardKeyAvailable(id)) tab.dataset.boardKey = key[1].toUpperCase();
    else delete tab.dataset.boardKey;
  }
}

// macOS can type a Ctrl key as an invisible character, which shows as an empty box.
document.addEventListener("beforeinput", ev => {
  if (/^[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]+$/.test(ev.data || "")) ev.preventDefault();
}, true);
