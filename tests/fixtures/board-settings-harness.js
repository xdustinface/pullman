// Drives the Settings screen, the keymap and the theme, loaded by load-page.js.
//
// Every change goes to `/api/settings`, so `fetch` records what was posted and
// answers as the board would.
let fails = 0;
function check(name, ok, got) {
  if (ok) { console.log("ok   " + name); return; }
  fails++;
  console.log("FAIL " + name + " (got " + JSON.stringify(got) + ")");
}

const posted = [];
let stored = {};
fetch = async (url, opts) => {
  if (opts && opts.method === "POST") {
    posted.push(JSON.parse(opts.body));
    Object.assign(stored, JSON.parse(opts.body));
  }
  return { ok: true, status: 200, json: async () => ({ ok: true, message: "saved" }) };
};
const realPoll = poll;
// Answers as a poll issued after the save would.
poll = () => {
  if (stored.personal) {
    stored.personal = personalChange(STATE.settings.personal, stored.scope, stored.personal);
    stored.mode = personalValues("repo", stored.personal).mode || "system";
  }
  Object.assign(STATE.settings, stored);
  stored = {};
  settleConfirmed(++POLL_SEQ);
};
const press = (key, mods = {}) => ({
  key, code: /^[a-z]$/.test(key) ? `Key${key.toUpperCase()}` : "", ...mods,
});
const pane = () => el("settings-pane").innerHTML;
const nav = () => el("settings-nav").innerHTML;
const act = (settings, data = {}) => settingsAction({ dataset: { settings, ...data } });

(async () => {
  STATE = makeFixture(false);
  // The stand-in DOM starts every element shown, so the views Settings sits among are shut.
  for (const id of ["panel-machine", "issuedlg", "compose", "catdim", "reviewdim", "addrepo", "trashdim", "palette", "runner", "issueview", "prview", "settings"]) el(id).hidden = true;

  // -- the keymap ------------------------------------------------------------
  check("a shortcut is shown in the platform's own marks",
    shortcutLabel("ask") === "⌘K" && shortcutLabel("save") === "⇧⌘↩" && shortcutLabel("settings") === "⌘,",
    [shortcutLabel("ask"), shortcutLabel("save"), shortcutLabel("settings")]);
  check("⌘K and Ctrl-K both ask, but not with Shift held",
    shortcutIs("ask", press("k", { metaKey: true })) && shortcutIs("ask", press("k", { ctrlKey: true }))
      && !shortcutIs("ask", press("k", { metaKey: true, shiftKey: true })), null);
  check("close is ⌘W alone, never Ctrl-W, which deletes a word in the terminal",
    shortcutIs("close", press("w", { metaKey: true })) && !shortcutIs("close", press("w", { ctrlKey: true })), null);
  check("undo claims ⇧⌘Z too when asked to", shortcutIs("undo", press("z", { metaKey: true, shiftKey: true }), true)
    && !shortcutIs("undo", press("z", { metaKey: true, shiftKey: true })), null);
  check("settings open on ⌘,", shortcutIs("settings", { key: ",", metaKey: true }), null);
  check("a press reads its letter by position, so Alt and Shift never change it",
    bindingFromEvent({ key: "˚", code: "KeyK", altKey: true, metaKey: true }) === "alt+meta+k"
      && bindingFromEvent({ key: "Meta", metaKey: true }) === null,
    bindingFromEvent({ key: "˚", code: "KeyK", altKey: true, metaKey: true }));

  STATE.settings.keys = { ask: "meta+j" };
  check("the board's override moves a shortcut",
    shortcutIs("ask", press("j", { metaKey: true })) && !shortcutIs("ask", press("k", { metaKey: true }))
      && shortcutIs("runpr", press("k", { metaKey: true })) && shortcutLabel("ask") === "⌘J", shortcutLabel("ask"));

  let undone = 0;
  undoLastDismiss = () => { undone++; };
  PENDING_DISMISS.set("1", { at: 0 });
  const keydown = ev => (document.listeners.keydown || []).forEach(fn => fn({ target: document.body, preventDefault() {}, ...ev }));
  STATE.settings.keys = { undo: "meta+shift+u" };
  keydown(press("u", { metaKey: true }));
  const plainUndone = undone;
  keydown(press("u", { metaKey: true, shiftKey: true }));
  check("an undo bound with Shift undoes on its own keys, not on them without Shift",
    plainUndone === 0 && undone === 1, { plainUndone, undone });
  PENDING_DISMISS.clear();
  STATE.settings.keys = {};

  const conflict = (id, keys) => (keyConflict(id, keys) || { kind: null }).kind;
  check("a Ctrl letter is left to the terminal", conflict("ask", "ctrl+r") === "terminal", conflict("ask", "ctrl+r"));
  check("a bare key is refused, since it would be typed", conflict("ask", "k") === "fixed", conflict("ask", "k"));
  check("a key the system holds is refused", conflict("ask", "meta+v") === "fixed"
    && keyConflict("ask", "meta+v").text === "⌘V is Paste.", keyConflict("ask", "meta+v"));
  check("a held key with two modifiers is refused in any order", conflict("ask", "shift+meta+z") === "fixed"
    && conflict("new", "meta+shift+z") === "fixed" && conflict("settings", "shift+alt+meta+v") === "fixed",
    keyConflict("ask", "shift+meta+z"));
  check("plain-text paste holds ⌘⌥⇧V, leaving ⌘⌥V free", conflict("ask", "meta+alt+shift+v") === "fixed"
    && keyConflict("ask", "meta+alt+v") === null, keyConflict("ask", "meta+alt+v"));
  STATE.settings.keys = { undo: "meta+u" };
  const undoFree = conflict("new", "meta+z");
  STATE.settings.keys = {};
  check("⌘Z is refused to every command but undo, wherever undo sits",
    conflict("ask", "meta+z") === "fixed" && keyConflict("ask", "meta+z").text === "⌘Z is Undo."
      && undoFree === "fixed" && conflict("undo", "mod+z") === null, { ask: conflict("ask", "meta+z"), undoFree });
  check("a fixed key is refused", conflict("ask", "meta+c") === "fixed", conflict("ask", "meta+c"));
  check("a key the board cannot keep is refused", conflict("ask", "meta+home") === "fixed", conflict("ask", "meta+home"));
  check("another command's key in the same place is taken",
    conflict("settings", "meta+n") === "taken" && keyConflict("settings", "meta+n").other.id === "new", null);
  check("the side question shares its view with the queue key and the board tabs",
    conflict("aside", "mod+enter") === "taken" && conflict("aside", "alt+1") === "taken"
      && conflict("queue", "mod+;") === "taken" && conflict("board1", "mod+;") === "taken",
    [conflict("aside", "mod+enter"), conflict("aside", "alt+1"), conflict("queue", "mod+;"), conflict("board1", "mod+;")]);
  check("Chat and Run a PR share ⌘K, since the runner covers the board", conflict("ask", "mod+k") === null, null);
  check("the same keys in places that never meet are free", conflict("queue", "mod+n") === "taken"
    && conflict("start", "meta+j") === null && conflict("queue", "meta+enter") === null, conflict("queue", "meta+enter"));

  // Board positions follow the rendered row. The optional tabs can change between polls.
  const query = document.querySelectorAll;
  const clicked = [];
  const tabs = ["queue", "review", "pulls", "issues", "work", "runner", "coord", "ask"].map(name => {
    const tab = document.createElement("button");
    tab.dataset.boardTab = name;
    tab.addEventListener("click", () => clicked.push(name));
    return tab;
  });
  document.querySelectorAll = s => s === "[data-board-tab]" ? tabs : query(s);
  el("pairdim").hidden = true;
  const option = (n, more = {}) => keydown(press("¡", { code: "Digit" + n, altKey: true, ...more }));
  tabs[1].hidden = true;
  keydown(press("Alt", { altKey: true }));
  check("Option shows the positions of visible tabs", tabs[4].dataset.boardKey === "4"
    && tabs[7].dataset.boardKey === "7" && !tabs[1].dataset.boardKey, tabs.map(t => t.dataset.boardKey));
  option(4); option(7); option(8);
  tabs[1].hidden = false;
  render(true);
  check("a redraw renumbers the hints while Option is held",
    tabs.every((tab, i) => tab.dataset.boardKey === String(i + 1)), tabs.map(t => t.dataset.boardKey));
  option(4); option(8);
  check("Option and a digit click the tab now in that place, including full Chat",
    clicked.join() === "work,ask,issues,ask", clicked);
  for (const fn of document.listeners.keyup || []) fn({ key: "Alt" });
  check("releasing Option restores the icons", tabs.every(t => !t.dataset.boardKey), null);
  keydown(press("Alt", { altKey: true }));
  const hintsShown = tabs[0].dataset.boardKey === "1";
  for (const fn of windowListeners.blur || []) fn({ type: "blur" });
  check("leaving the window restores the icons without a keyup", hintsShown && tabs.every(t => !t.dataset.boardKey), null);
  clicked.length = 0;
  option(1, { target: document.createElement("input") });
  option(1, { target: { isContentEditable: true } });
  option(1, { isComposing: true });
  option(1, { shiftKey: true });
  el("compose").hidden = false; option(1); el("compose").hidden = true;
  keydown(press("1", { metaKey: true }));
  check("editing, sheets and repo shortcuts leave the row alone", !clicked.length, clicked);
  for (const view of ["prview", "issueview"]) { el(view).hidden = false; option(1); el(view).hidden = true; }
  check("over an opened pull request or issue the row stays in sight and answers its keys", clicked.join() === "queue,queue", clicked);
  clicked.length = 0;
  STATE.settings.keys = { repo1: "alt+1" };
  option(1);
  check("an existing repo shortcut keeps its keys", !clicked.length, clicked);
  const boardRow = () => shortcutsPane().split("</tr>").find(row => row.includes('data-id="board1"'));
  const blockedRow = boardRow();
  check("Settings explains which command holds the board shortcut",
    blockedRow.includes("⌥1 already runs “Show the repo in tab 1”.") && blockedRow.includes('class="kbd bad"'), blockedRow);
  STATE.settings.keys.board1 = "alt+9";
  const reboundRow = boardRow();
  check("choosing free keys clears the warning even with the repo override",
    !reboundRow.includes("already runs") && !reboundRow.includes('class="kbd bad"'), reboundRow);
  STATE.settings.keys = { board1: "alt+9" };
  option(1); option(9);
  check("board positions can be rebound and reserve their new keys",
    clicked.join() === "queue" && conflict("new", "alt+9") === "taken"
      && conflict("board1", "mod+1") === "taken" && conflict("runpr", "alt+9") === "taken", clicked);
  STATE.settings.keys = {};
  document.querySelectorAll = query;

  // -- the screen ------------------------------------------------------------
  openViewForHash("settings=shortcuts");
  check("the view hash opens Settings on its section",
    !el("settings").hidden && SETTINGS_SECTION === "shortcuts" && pane().includes(">Fixed<"), SETTINGS_SECTION);
  check("every rebindable command is listed with its keys",
    KEYMAP.every(s => pane().includes(`data-id="${s.id}"`)) && pane().includes("Shares ⌘K with Quick chat"), null);
  check("the app window's own keys show only inside it", !pane().includes("Full screen"), null);

  // Reads the list back as a browser does, which closes an empty tag in full.
  let navHTML = nav(), navWrites = 0;
  Object.defineProperty(el("settings-nav"), "innerHTML", {
    get: () => navHTML.replace(/(<path [^>]*)\/>/g, "$1></path>"), set: v => { navHTML = v; navWrites++; },
  });
  act("record", { id: "settings" });
  check("a key cap waits for the new keys", pane().includes("Press the new keys"), null);
  check("a change to the pane alone leaves the section list as it is", navWrites === 0, navWrites);
  rebind("settings", "meta+n");
  check("a taken key unfolds the conflict instead of saving",
    SETTINGS_FOLD && SETTINGS_FOLD.kind === "key" && SETTINGS_FOLD.conflict.kind === "taken", SETTINGS_FOLD);
  check("and offers the swap", pane().includes("Swap with “New task”") && posted.length === 0, posted);
  act("swap");
  await new Promise(r => setTimeout(r, 0));
  check("the swap stores both, and nothing on its default",
    JSON.stringify(posted.pop()) === JSON.stringify({ keys: { new: "mod+,", settings: "meta+n" } }), posted);
  STATE.settings.keys = {};
  rebind("ask", "meta+k");
  check("a press the current keys already answer changes nothing", posted.length === 0 && !SETTINGS_FOLD, posted);
  rebind("ask", "ctrl+r");
  check("a terminal key unfolds why", SETTINGS_FOLD && SETTINGS_FOLD.conflict.kind === "terminal"
    && pane().includes("goes to the terminal"), SETTINGS_FOLD);
  check("Escape leaves the fold to a sheet open over Settings", ["compose", "catdim", "addrepo", "issuedlg"].every(id => {
    el(id).hidden = false;
    const left = !settingsEscape() && SETTINGS_FOLD;
    el(id).hidden = true;
    return left;
  }), null);
  check("Escape folds it away before it closes Settings", settingsEscape() && !SETTINGS_FOLD && !el("settings").hidden, null);
  closeInnermostView(true);
  check("Escape then closes Settings", el("settings").hidden, null);
  const termInput = el("pv-term-input");
  termInput.blur = () => { document.activeElement = document.body; };
  document.activeElement = termInput;
  openSettings();
  check("opening Settings takes focus out of the terminal under it", document.activeElement !== termInput,
    document.activeElement && document.activeElement.id);
  closeSettings();

  STATE.settings.prompts = "on";
  openSettings("agents");
  check("Agents shows the model and where its fallback comes from",
    pane().includes('data-setting="model"') && pane().includes("Sonnet 5.5, from <code class=\"cfg\">[claude] model</code>"), null);
  check("an exact saved model stays selected with its own version",
    modelRow(STATE.settings, { model: "claude-opus-4-8" }).includes('value="claude-opus-4-8" selected>Opus 4.8</option>'), null);
  const efforts = () => (/data-setting="effort">(.*?)<\/select>/.exec(pane()) || ["", ""])[1].replace(/<[^>]*>/g, " ").replace(/\s+/g, " ").trim();
  const { efforts: levels, effort: storedEffort } = STATE.settings;
  STATE.settings.effort = "";
  STATE.settings.efforts = { opus: ["low", "xhigh"] };
  STATE.settings.effort_defaults = {};
  renderSettings();
  check("the default effort offers the levels of the default model", efforts() === "Default Low Extra high", efforts());
  STATE.settings.effort_defaults = { opus: "xhigh" };
  renderSettings();
  check("and names the level that model runs at by itself", efforts() === "Default · Extra high Low Extra high", efforts());
  STATE.settings.effort_defaults = {};
  STATE.settings.efforts = {};
  renderSettings();
  check("and says why when that model lists none", !efforts() && pane().includes("The default model lists no effort levels."), efforts());
  STATE.settings.effort = "high";
  STATE.settings.efforts = { opus: ["low", "xhigh"] };
  renderSettings();
  check("a stored level the default model lacks stays picked, with Default offered to clear it",
    efforts() === "Default Low Extra high High" && pane().includes('<option value="high" selected>')
      && pane().includes("the default model does not take this level"), efforts());
  STATE.settings.efforts = { opus: [] };
  renderSettings();
  check("also when that model lists no levels", efforts() === "Default High"
    && !pane().includes("The default model lists no effort levels."), efforts());
  const settle = () => new Promise(r => setTimeout(r, 0));
  const last = () => JSON.stringify(posted.pop());
  STATE.settings.efforts = { opus: ["low", "high"], haiku: ["low"], sonnet: ["high"] };
  act("pick", { key: "model", value: "haiku" });
  await settle();
  const clearing = last();
  // The board cleared the level with the model.
  STATE.settings.effort = null;
  undoFn();
  await settle();
  const restored = last();
  check("undoing a model that lacks the default effort restores both",
    clearing === '{"model":"haiku"}' && restored === '{"model":"opus","effort":"high"}', [clearing, restored]);
  undoFn();
  await settle();
  const redone = last();
  STATE.settings.effort = null;
  undoFn();
  await settle();
  const again = last();
  check("also after that undo is undone", redone === clearing && again === restored, [redone, again]);
  act("pick", { key: "model", value: "sonnet" });
  await settle();
  posted.pop();
  undoFn();
  await settle();
  const kept = last();
  check("undoing a model that takes it leaves the effort alone", kept === '{"model":"opus"}', kept);
  STATE.settings.efforts = levels;
  STATE.settings.effort = storedEffort;
  renderSettings();
  openSettings("sessions");
  const keeps = () => (/data-setting="keep_drops">.*?value="(\w+)" selected/.exec(pane()) || [])[1];
  check("a dropped file is kept for a week until another time is picked", keeps() === "week", keeps());
  pickSetting("keep_drops", "year");
  await settle();
  const keeping = last();
  check("picking a time saves it for every repo", keeping === '{"personal":{"keep_drops":"year"},"scope":"all"}' && keeps() === "year", [keeping, keeps()]);
  undoFn();
  await settle();
  const cleared = last();
  check("and Undo goes back to the default", cleared === '{"personal":{"keep_drops":null},"scope":"all"}' && keeps() === "week", [cleared, keeps()]);
  openSettings("general");
  act("pick", { key: "prompts", value: "off" });
  check("turning prompts off asks first, under its row, and saves nothing yet",
    SETTINGS_FOLD.kind === "prompts" && pane().includes("Turn prompts off?") && posted.length === 0, posted);
  act("prompts-off");
  await new Promise(r => setTimeout(r, 0));
  check("confirming saves it", JSON.stringify(posted.pop()) === JSON.stringify({ prompts: "off" }), posted);
  check("and offers a reset to the value Settings opened with", pane().includes("Reset to On"), null);

  openSettings("lanes");
  check("Build lanes shows the count and what agents get",
    pane().includes("4 of 6 lanes, 3 for agents") && laneAgents(2, lanePool("lanes")) === 1, null);
  askFewerLanes(lanePool("lanes"), 2, [{ n: 3, occupied: true, label: "cargo-release", worktree: "/w/tenant", since: 1 }]);
  check("lowering past a running build asks which to stop, under the row",
    pane().includes("Fewer build lanes") && pane().includes("Apply, stopping nothing"), null);
  SETTINGS_FOLD.picks.add(3);
  act("lanes-apply");
  await new Promise(r => setTimeout(r, 0));
  check("and applies with the ticked builds", JSON.stringify(posted.pop()) === JSON.stringify({ lanes: 2, stop: [3] }), posted);

  delete STATE.settings.lanes_max;
  renderSettings();
  check("a board without lanes says so, with the lines that turn them on",
    pane().includes("no build lane pool") && pane().includes("[[pools]]") && pane().includes("data-copy=")
      && nav().includes("not set up"), null);

  // -- mode and palette ------------------------------------------------------
  check("System follows the machine", resolveTheme("system") === "day" && resolveTheme("night") === "night", null);
  STATE.settings.mode = "night";
  renderSettings();
  check("the board's mode is painted and cached",
    document.documentElement.getAttribute("data-theme") === "night" && localStorage.getItem("board.theme") === "night",
    document.documentElement.getAttribute("data-theme"));
  check("and so is its palette",
    document.documentElement.getAttribute("data-palette") === "pullman" && localStorage.getItem("board.palette") === "pullman",
    document.documentElement.getAttribute("data-palette"));
  openSettings("appearance");
  check("Theme offers a card per palette, drawn in its own colours, apart from Mode",
    PALETTES.every(p => pane().includes(`class="swatch" role="radio" data-palette="${p.id}"`))
      && pane().includes('data-key="mode" data-value="system"'), null);
  check("the live preview sets no palette of its own, so the page's colours reach it",
    pane().includes('<aside class="samples">'), null);
  act("pick", { key: "mode", value: "system" });
  check("picking System paints at once, before the board answers",
    THEME_MODE === "system" && document.documentElement.getAttribute("data-theme") === "day", THEME_MODE);
  await new Promise(r => setTimeout(r, 0));
  check("and stores it with the board", JSON.stringify(posted.pop()) === JSON.stringify({ personal: { mode: "system" }, scope: "repo" }), posted);
  await savePersonal({ mode: "day" });
  THEME_PINNED = "night";
  setTheme();
  act("pick", { key: "mode", value: "day" });
  await new Promise(r => setTimeout(r, 0));
  check("picking the mode the board already has ends the `?pin=` look",
    document.documentElement.getAttribute("data-theme") === "day", document.documentElement.getAttribute("data-theme"));
  await savePersonal({ mode: "system" });
  posted.length = 0;
  STATE.project = { accent: { day: null, night: null } };
  applyThemeTokens(STATE.project);
  check("with no accent configured the palette's own shows",
    !("--accent" in document.documentElement.style), { ...document.documentElement.style });
  check("and Appearance names no project colour", openSettings("appearance") === undefined
    && !pane().includes("Project colour"), null);
  STATE.project = { accent: { day: "#123456", night: null } };
  applyThemeTokens(STATE.project);
  check("a configured accent is set over the palette's", document.documentElement.style["--accent"] === "#123456",
    { ...document.documentElement.style });

  const create = document.createElement;
  const canvas = { getContext: () => ({
    colour: "#000000",
    get fillStyle() { return this.colour; },
    set fillStyle(v) { this.colour = { "#abc": "#aabbcc", "rgb(1 2 3 / 50%)": "rgba(1, 2, 3, 0.5)" }[v] || (v[0] === "#" ? v : this.colour); },
  }) };
  for (const [colour, drawn, want] of [["#506b3d", false, "#506b3d"], ["#abc", false, "#356a3a"], ["#abc", true, "#aabbcc"],
    ["rgb(1 2 3 / 50%)", true, "#356a3a"], ["var(--x)", true, "#356a3a"]]) {
    document.createElement = tag => (drawn && tag === "canvas" ? canvas : create(tag));
    STATE.project = { accent: { day: colour, night: null } };
    openSettings("appearance");
    const shown = /data-appearance="accent_day" value="([^"]*)"/.exec(pane())?.[1];
    check(`the accent picker gets ${colour} as ${want}${drawn ? "" : " without a canvas"}, and its help names it`,
      shown === want && pane().includes(colour), shown);
  }
  document.createElement = create;
  STATE.project = { accent: { day: "#123456", night: null } };

  const root = document.documentElement;
  const sized = () => Object.keys(TEXT_SIZES).map(k => "--" + k.replace("_", "-"))
    .filter(name => name in root.style || name + "-scale" in root.style);
  check("no text size is set until one is chosen", !sized().length, sized());
  check("labels keep GitHub's own colours until a look is picked", root.getAttribute("data-labels") === "github"
    && pane().includes('data-key="labels" data-value="github" aria-checked="true"'), root.getAttribute("data-labels"));
  const slider = Object.assign(document.createElement("input"), { type: "range", value: "18",
    dataset: { appearance: "code_size" }, nextElementSibling: { querySelector: () => ({}) } });
  for (const fn of document.listeners.input) fn({ target: slider });
  check("dragging a size previews it before it is saved",
    root.style["--code-size"] === "18px" && root.style["--code-size-scale"] > 1, { ...root.style });
  await savePersonal({ code_size: 18 });
  await savePersonal({ code_size: null });
  check("resetting a size goes back to the native ones", !sized().length, sized());
  // The page's click listener checks its target with `instanceof Element`.
  globalThis.Element = document.createElement("button").constructor;
  const paneClick = document.listeners.click.find(fn => String(fn).includes("#settings-pane button"));
  for (const key of Object.keys(TEXT_SIZES)) {
    const minus = Object.assign(document.createElement("button"), { dataset: { bump: key, by: "-0.5" } });
    minus.closest = () => minus;
    paneClick({ target: minus });
    await new Promise(r => setTimeout(r, 0));
    const scale = root.style[`--${key.replace("_", "-")}-scale`];
    check(`one step down from the default ${key} makes every surface smaller`, scale > 0 && scale < 1, scale);
    await savePersonal({ [key]: null });
  }
  const paneBox = el("settings-pane"), { contains, querySelector } = paneBox, outside = document.activeElement;
  const refocused = [];
  // Finds a control in the pane's markup, as the browser would after a redraw.
  paneBox.querySelector = selector => {
    const wanted = [...selector.matchAll(/\[([^\]]*)\]/g)].map(m => " " + m[1]);
    const markup = pane().match(/<\w+[^>]*>/g).find(tag =>
      tag.slice(1).toUpperCase().startsWith(selector.split("[")[0].toUpperCase() + " ") && wanted.every(w => tag.includes(w)));
    if (!markup) return null;
    const attributes = [...markup.matchAll(/([\w-]+)="([^"]*)"/g)].map(([, name, value]) => ({ name, value }));
    return Object.assign(document.createElement(/\w+/.exec(markup)[0]), {
      attributes, id: attributes.find(a => a.name === "id")?.value || "", disabled: / disabled>$/.test(markup),
      dataset: Object.fromEntries(attributes.filter(a => a.name.startsWith("data-")).map(a => [a.name.slice(5), a.value])),
      focus() { document.activeElement = this; refocused.push(selector); },
    });
  };
  paneBox.contains = node => !!node && node !== document.body;
  globalThis.CSS = { escape: text => text };
  const codeSlider = el("size-code_size");
  Object.assign(codeSlider, { tagName: "INPUT", attributes: [{ name: "id", value: codeSlider.id }],
    focus() { document.activeElement = this; } });
  const drawQueue = renderMergeQueue;
  renderMergeQueue = () => {};
  const useControl = async (selector, type, target) => {
    const node = document.activeElement = paneBox.querySelector(selector);
    refocused.length = 0;
    Object.assign(node, target);
    if (type === "click") {
      node.closest = () => node;
      paneClick({ target: node });
    } else for (const fn of document.listeners.change) fn({ target: node });
    await new Promise(r => setTimeout(r, 0));
    return document.activeElement !== node && document.activeElement;
  };
  const step = 'button[data-bump="code_size"][data-by="0.5"]';
  let back = await useControl(step, "click");
  check("a size step keeps the focus on its button", back.dataset?.bump === "code_size" && back.dataset.by === "0.5", refocused);
  await savePersonal({ code_size: TEXT_SIZES.code_size[2] - 0.5 });
  back = await useControl(step, "click");
  check("a step that reaches the maximum moves the focus to the slider", back.id === codeSlider.id, refocused);
  back = await useControl('button[data-inherit="code_size"]', "click");
  check("resetting a size moves the focus to the slider too", back.id === codeSlider.id, refocused);
  back = await useControl('select[data-appearance="font"]', "change", { type: "select-one", value: "serif" });
  check("a font pick keeps the focus on its list", back.dataset?.appearance === "font", refocused);
  await savePersonal({ font: null });
  openSettings("layout");
  const part = Object.keys(QUEUE_PARTS[Object.keys(QUEUE_PARTS)[0]])[1];
  back = await useControl(`input[data-part="queue_view"][value="${part}"]`, "change",
    { type: "checkbox", value: part, checked: !queueShows(part) });
  check("a card part toggle keeps the focus on its own checkbox",
    back.dataset?.part === "queue_view" && back.attributes.some(a => a.name === "value" && a.value === part), refocused);
  Object.assign(paneBox, { contains, querySelector });
  renderMergeQueue = drawQueue;
  delete globalThis.CSS;
  document.activeElement = outside;
  openSettings("appearance");
  const fonts = { ui: "Project Sans", mono: "Project Mono", disp: "Project Display" };
  applyThemeTokens({ theme: { day: fonts, night: fonts } });
  await savePersonal({ font: "serif" });
  check("a chosen font wins over the project's", root.style["--ui"] === "Georgia, serif", root.style["--ui"]);
  await savePersonal({ font: null });
  check("and resetting it brings the project's back", root.style["--ui"] === "Project Sans", root.style["--ui"]);
  const chosenFont = id => new RegExp(`data-appearance="${id}">.*?<option value="([^"]*)" selected>([^<]*)<`).exec(pane())?.slice(1).join();
  const pickFont = async (id, value) => {
    for (const fn of document.listeners.change) fn({ target: { type: "select-one", value, dataset: { appearance: id } } });
    await new Promise(r => setTimeout(r, 0));
  };
  for (const [id, token, system] of [["font", "ui", "var(--system)"], ["mono", "mono", "var(--system-mono)"],
    ["heading", "disp", "var(--system)"]]) {
    check(`with no ${id} picked its select shows Default`, chosenFont(id) === ",Default", chosenFont(id));
    await pickFont(id, "system");
    check(`picking System as the ${id} wins over the project's`,
      root.style[`--${token}`] === system && chosenFont(id) === "system,System", [root.style[`--${token}`], chosenFont(id)]);
    await pickFont(id, "");
    check(`and picking Default brings the project's ${id} back`,
      root.style[`--${token}`] === fonts[token] && !(id in personalLayers().repo), [root.style[`--${token}`], personalLayers()]);
  }
  await savePersonal({ font: "serif", heading: "system" });
  check("System headings stay the system font beside a Serif interface",
    root.style["--ui"] === "Georgia, serif" && root.style["--disp"] === "var(--system)", { ...root.style });
  await savePersonal({ font: null, heading: null });
  await savePersonal({ font: "serif" }, "all");
  check("a repo that inherits a font shows it and offers no Default",
    chosenFont("font") === "serif,Serif" && !/data-appearance="font"><option value=""/.test(pane()), chosenFont("font"));
  await savePersonal({ font: null }, "all");
  applyThemeTokens(STATE.project);
  posted.length = 0;

  await savePersonal({ palette: "lagoon", reading_size: 16.5, labels: "flat" });
  await savePersonal({ palette: "nord", job_merge: "codex", job_coordinator: "haiku" }, "all");
  check("a repo can keep a theme while my default changes", THEME_PALETTE === "lagoon" &&
    personalValues("all").palette === "nord" && document.documentElement.getAttribute("data-labels") === "flat" &&
    document.documentElement.style["--reading-size"] === "16.5px", personalLayers());
  await savePersonal({ palette: null });
  check("resetting an override follows my default", THEME_PALETTE === "nord", THEME_PALETTE);
  openSettings("coordinator");
  check("Coordinator links to the one picker and shows the effective model",
    pane().includes('data-job="coordinator"') && pane().includes("Haiku") && !pane().includes("data-job-model="), pane());
  openSettings("agents");
  check("job models inherit separately", jobDefault("merge")[0] === "codex" &&
    jobDefault("converge")[0] === "opus" && pane().includes('data-job="chat-question"'), personalLayers());
  const { settings: unconfigured } = STATE;
  STATE.settings = { ...unconfigured, converge_model: "sonnet" };
  renderSettings();
  const convergeRow = pane().split('data-job="converge"')[1].split("</button>")[0];
  check("Converge shows the configured model until one is picked",
    convergeRow.includes("Sonnet") && convergeRow.includes("<small>Configuration</small>"), convergeRow);
  await savePersonal({ job_converge: "haiku" });
  check("and a pick wins over it", jobDefault("converge").join() === "haiku,This repo", jobDefault("converge"));
  await savePersonal({ job_converge: null });
  STATE.settings = { ...unconfigured, models: [...boardModels(),
    { id: "antigravity:neon", label: "Gemini 4 Neon", agent: "antigravity", work_only: true }] };
  const [pickedJob, pickedProvider] = [SETTINGS_JOB, SETTINGS_PROVIDER];
  for (const [job, offered] of [["work", true], ["converge", true], ["merge", false]]) {
    [SETTINGS_JOB, SETTINGS_PROVIDER] = [job, "antigravity"];
    renderSettings();
    check(`${job} ${offered ? "offers" : "does not offer"} Gemini 4 Neon`,
      pane().includes('data-job-model="antigravity:neon"') === offered
        && pane().includes("Google requires Agent view") === offered, pane());
  }
  [SETTINGS_JOB, SETTINGS_PROVIDER] = [pickedJob, pickedProvider];
  STATE.settings = unconfigured;
  const found = query => {
    el("settings-search").value = query;
    renderSettings();
    return [...nav().matchAll(/data-section="([^"]+)"/g)].map(m => m[1]);
  };
  for (const [query, section] of [["Text size", "appearance"], ["card spacing", "appearance"], ["default model", "agents"],
    ["broken trunk repair", "agents"], ["what's left?", "agents"], ["task columns", "tasks"],
    ["coordinator merges", "coordinator"], ["its agent's own terminal", "sessions"]]) {
    const sections = found(query);
    check(`searching "${query}" finds its section`, sections.includes(section), sections);
  }
  check("a search that matches nothing says so", !found("no such words").length && nav().includes("No matching settings"), nav());
  found("");

  const { features } = STATE;
  SETTINGS_MORE = true;
  const jobsWith = flags => {
    STATE.features = { ...features, ...flags };
    openSettings("agents");
    return [...pane().matchAll(/data-job="([^"]+)"/g)].map(m => m[1]).join();
  };
  const noActions = { converge: false, merge: false };
  for (const [board, flags, wanted] of [
    ["without converge or merge commands offers no model but Converge's", noActions,
      "work,chat-question,coordinator,main,converge,trunkred,titles,filing,remaining"],
    ["without a coordinator or trunk repair offers no model for them", { coordinator: false, trunk_red: false },
      "work,chat-question,main,converge,merge,titles,filing,remaining"],
    ["without `[github]` offers no pull request model but Converge's", { github: false },
      "work,chat-question,coordinator,converge,trunkred,titles,filing,remaining"],
  ]) {
    const jobs = jobsWith(flags);
    check(`a board ${board}`, jobs === wanted, jobs);
  }
  STATE.features = features;
  openSettings("layout");
  check("a board with `[github]` has a Board layout section",
    nav().includes('data-section="layout"') && pane().includes("<h1>Board layout</h1>"), nav());
  STATE.features = { ...features, github: false };
  renderSettings();
  check("without it the section goes and Appearance shows in its place",
    !nav().includes('data-section="layout"') && pane().includes("<h1>Appearance</h1>"), nav());
  jobsWith({ coordinator: false, trunk_red: false });
  openSettings("coordinator");
  check("and its Coordinator page keeps only the merge row",
    !pane().includes('data-job="coordinator"') && pane().includes("Coordinator merges"), pane());
  const coordinatorUnset = () => nav().includes('<span>Coordinator</span><span class="aside">not set up</span>');
  check("a board with a coordinator's merge setting is not tagged in the section list", !coordinatorUnset(), nav());
  const { coordinator_merge } = STATE.settings;
  delete STATE.settings.coordinator_merge;
  renderSettings();
  check("a board without a coordinator is tagged not set up", coordinatorUnset(), nav());
  STATE.settings.coordinator_merge = coordinator_merge;
  SETTINGS_MORE = false;
  STATE.features = features;
  openSettings("appearance");

  // -- a pick against the polls around it --------------------------------------
  const tick = () => new Promise(r => setTimeout(r, 0));
  poll = realPoll;
  refreshWorkflow = () => {};
  render = () => true;
  globalThis.performance = { now: () => 0 };
  // Every request waits here until the check answers it, so it picks the order.
  let polls = [], saves = [];
  fetch = (url, opts) => new Promise((resolve, reject) => {
    opts.signal.addEventListener("abort", () => reject(opts.signal.reason));
    (opts.method === "POST" ? saves : polls).push({ resolve, reject });
  });
  const json = (status, body) => ({ ok: status === 200, status, headers: { get: () => null }, json: async () => body });
  const board = mode => json(200, { ...STATE, settings: { ...STATE.settings, mode, personal: { all: {}, repo: { mode } } } });
  const answer = async (request, res) => { request.resolve(res); await tick(); };
  const saved = json(200, { ok: true });
  const refused = json(409, { error: "no" });
  const shown = () => document.documentElement.getAttribute("data-theme");
  const pick = async value => { act("pick", { key: "mode", value }); await tick(); };
  // A board on `mode`, with nothing held and no request waiting.
  const start = async mode => {
    BOARD_SETTING_HELD.clear();
    polls = [];
    saves = [];
    STATE.settings.personal.repo.mode = mode;
    STATE.settings.mode = mode;
    renderSettings();
  };

  await start("day");
  poll();
  await pick("night");
  await answer(saves[0], saved);
  await answer(polls[0], board("day"));
  check("a poll sent before the save does not put the old theme back", shown() === "night", shown());
  await answer(polls[1], json(500, {}));
  check("nor does a poll the board fails", shown() === "night", shown());
  poll();
  await answer(polls[2], board("day"));
  check("the next one shows the board's own value, such as another window's pick", shown() === "day", shown());

  await start("day");
  // Sent past the one-at-a-time guard in `poll`, so two answers can arrive out of order.
  pollOnce();
  await pick("night");
  await answer(saves[0], saved);
  await answer(polls[1], board("night"));
  await answer(polls[0], board("day"));
  check("a slow old poll is dropped once a newer one has answered", shown() === "night", shown());

  for (const [what, first] of [["saved", saved], ["refused", refused]]) {
    await start("night");
    await pick("day");
    await pick("night");
    check(`a second pick waits for the first one's save (${what})`, saves.length === 1, saves.length);
    await answer(saves[0], first);
    await answer(polls[0], board("day"));
    check(`and stays on screen once the first is ${what}`, shown() === "night" && saves.length === 2, shown());
    await answer(saves[1], saved);
    await answer(polls[1], board("night"));
    check(`then its own save settles it (first ${what})`, shown() === "night" && !BOARD_SETTING_HELD.size, shown());
  }

  for (const [what, fail] of [["refused", r => r.resolve(refused)], ["unanswered", r => r.reject(new Error("down"))]]) {
    await start("day");
    await pick("night");
    fail(saves[0]);
    await tick();
    check(`a save left ${what} puts the old theme back at once`, shown() === "day" && !BOARD_SETTING_HELD.size, shown());
  }

  await start("night");
  const realSetTimeout = setTimeout;
  let giveUp = null;
  setTimeout = (fn, ms) => {
    if (ms !== SETTING_TIMEOUT_MS) return realSetTimeout(fn, ms);
    giveUp = fn;
    return 0;
  };
  await pick("day");
  await pick("night");
  giveUp();
  await tick();
  check("a save that never answers gives up and lets the next pick go out",
    shown() === "night" && saves.length === 2, [shown(), saves.length]);
  setTimeout = realSetTimeout;

  await start("system");
  await pick("night");
  await answer(saves[0], saved);
  await pick("day");
  await answer(saves[1], refused);
  check("a refused pick goes back to the one the board confirmed before it", shown() === "night", shown());

  console.log(fails ? `\n${fails} failed` : "\nall settings checks passed");
  process.exit(fails ? 1 : 0);
})();
