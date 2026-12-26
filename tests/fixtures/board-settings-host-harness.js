// Drives the Settings screen under a host, loaded by load-page.js with the page at `/b/rocket/`.
//
// `fetch` records each save with its address and answers as that repo's board would.
let fails = 0;
function check(name, ok, got) {
  if (ok) { console.log("ok   " + name); return; }
  fails++;
  console.log("FAIL " + name + " (got " + JSON.stringify(got) + ")");
}

const posted = [];
// What this repo's board saved since its last poll. Another repo's snapshot is never read again.
let stored = {};
let answer = { ok: true, status: 200, json: async () => ({ ok: true, message: "saved" }) };
fetch = async (url, opts) => {
  posted.push([url, JSON.parse(opts.body)]);
  if (answer.ok && url === "/b/rocket/api/settings") Object.assign(stored, JSON.parse(opts.body));
  return answer;
};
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
const toasts = [];
toast = (message, undo, bad) => { toasts.push({ message, undo, bad: !!bad }); };
renderWork = () => {};
const settle = () => new Promise(r => setTimeout(r, 0));
const pane = () => el("settings-pane").innerHTML;
const nav = () => el("settings-nav").innerHTML;
const act = async (settings, data = {}) => { settingsAction({ dataset: { settings, ...data } }); await settle(); };
const pick = (key, value) => act("pick", { key, value });
const saved = () => JSON.stringify(posted.splice(0));
const picked = (key, value) => new RegExp(`data-key="${key}" data-value="${value}"[^>]*aria-checked="true"`).test(pane());

(async () => {
  STATE = makeFixture(false);
  for (const id of ["panel-machine", "issuedlg", "compose", "catdim", "reviewdim", "addrepo", "trashdim", "palette", "runner", "issueview", "prview", "settings"]) el(id).hidden = true;
  HOST_BOARDS = STATE.host_boards;
  for (const [name, read] of Object.entries(STATE.host_repos)) REPO_READS.set(name, { ...read, tags: { state: "tag" } });
  STATE.settings.model = "opus";
  STATE.project.accent = { day: "#2659b8", night: "#79aaf2" };

  openSettings("agents");
  const order = ["Personal", ">Appearance<", ">Models<", ">Sessions<", ">Shortcuts<", "Machine", ">Repos<", ">Accounts<", ">Build lanes<", "Repository", ">General<", ">Coordinator<", "Repo shortcuts", ">shop<", ">cursors<", ">mintkite/rocket<", ">sandbox<", ">lumen-labs/rocket<"].map(w => nav().indexOf(w));
  check("personal settings, machine, repository, then shortcuts to other boards",
    order.every((at, i) => at >= 0 && (!i || at > order[i - 1])) && !nav().includes("old-site"), order);
  check("a machine page names no repo's setting",
    !pane().includes("Permission prompts") && pane().includes("applies next session, in every repo"), null);
  check("a value the host took from one repo says so, with what the others had",
    pane().includes("taken from mintkite/rocket, shop had Haiku 5.5"), pane());
  openSettings("repos");
  const onBar = (name, on) => new RegExp(`data-on-bar="${on}" data-name="${name}" aria-checked="true"`).test(pane());
  check("the Repos page lists every repo, on the bar or off, with its folder and the way to add one",
    onBar("shop", true) && onBar("old-site", false) && pane().includes("/src/old-site") && pane().includes("data-addrepo")
      && pane().includes('data-repo-open="old-site"') && !pane().includes('data-repo-open="rocket"'), pane());
  openSettings("appearance");
  check("themes lead Appearance with one personal scope",
    pane().includes('data-key="mode"') && pane().includes('class="swatch"')
      && pane().includes('data-scope="repo"') && pane().includes('data-scope="all"'), null);
  PERSONAL_SCOPE = "all";
  await pick("mode", "night");
  check("a shared setting is saved by the repo on screen", saved() === '[["/b/rocket/api/settings",{"personal":{"mode":"night"},"scope":"all"}]]', null);
  check("and every other repo's last snapshot takes it, so opening one shows no old mode",
    [...REPO_READS.values()].every(r => r.state.settings.mode === "night" && r.tags.state === null), null);

  // -- a repo's page -----------------------------------------------------------
  openViewForHash("settings=repo/rocket");
  check("this repo's page holds its theme, colour, prompts, Tasks tab and coordinator",
    SETTINGS_SECTION === "repo/rocket" && ["Theme", "Project colour", "Permission prompts", "Task columns", "Task categories",
      "Claude files new cards", "Coordinator merges"].every(w => pane().includes(`>${w}<`)), SETTINGS_SECTION);
  check("and says Appearance overrides the project colour", pane().includes(", override it in Appearance"), pane());
  await pick("palette", "heather");
  check("and saves with its own board", saved() === '[["/b/rocket/api/settings",{"palette":"heather"}]]', null);
  check("without touching another repo's", REPO_READS.get("cursors").state.settings.palette === "nord", null);

  openSettings("repo/cursors");
  check("another repo's page shows that repo's values",
    picked("cursors/palette", "nord") && picked("cursors/prompts", "off") && picked("cursors/coordinator_merge", "off")
      && pane().includes("no task categories yet") && !pane().includes("Claude files new cards"), null);
  check("and says to open that repo to override its project colour",
    pane().includes("open this repo to override it in its Appearance") && !pane().includes(", override it in Appearance"), pane());
  check("the repo on screen keeps its own theme", settingsNow().palette === "heather", settingsNow().palette);
  await pick("cursors/palette", "umber");
  check("a change there goes to that repo's board", saved() === '[["/b/cursors/api/settings",{"palette":"umber"}]]', null);
  check("and shows at once, before that repo is read again",
    picked("cursors/palette", "umber") && settingsNow().palette === "heather", null);
  check("its Undo puts that repo's old theme back", toasts.at(-1).message === "cursors uses the Umber theme", toasts.at(-1));
  toasts.at(-1).undo();
  await settle();
  check("on the same board", saved() === '[["/b/cursors/api/settings",{"palette":"nord"}]]', null);

  // The same repo, following the All repos theme.
  const cursors = () => REPO_READS.get("cursors").state.settings;
  cursors().personal = { all: { palette: "nord" }, repo: {} };
  hideSettings();
  openSettings("repo/cursors");
  const inherits = '[["/b/cursors/api/settings",{"personal":{"palette":null},"scope":"repo"}]]';
  const follows = () => cursors().palette === "nord" && JSON.stringify(cursors().personal) === '{"all":{"palette":"nord"},"repo":{}}';
  const reset = () => (/data-settings="reset" data-key="cursors\/palette"[^>]*>Reset to ([^<]*)</.exec(pane()) || [])[1] ?? null;
  await savePersonal({ palette: "heather" }, "all");
  check("a repo that follows All repos offers no reset when that theme changes",
    picked("cursors/palette", "heather") && reset() === null, reset());
  await savePersonal({ palette: "nord" }, "all");
  await pick("cursors/palette", "umber");
  check("a pick becomes that repo's own theme", cursors().personal.repo.palette === "umber", cursors().personal);
  check("and offers a reset naming the theme it would follow again", reset() === "Nord", reset());
  saved();
  toasts.at(-1).undo();
  check("which is gone as soon as Undo is pressed", reset() === null, reset());
  await settle();
  check("Undo makes the repo follow All repos again", saved() === inherits && follows(), cursors());
  await pick("cursors/palette", "umber");
  await pick("cursors/palette", "heather");
  saved();
  toasts.at(-1).undo();
  await settle();
  check("Undo of a second pick restores the first one",
    saved() === '[["/b/cursors/api/settings",{"personal":{"palette":"umber"},"scope":"repo"}]]', cursors());
  await act("reset", { key: "cursors/palette" });
  check("Reset makes the repo follow All repos again", saved() === inherits && follows(), cursors());
  await pick("cursors/palette", "nord");
  check("picking the inherited theme makes it the repo's own",
    saved() === '[["/b/cursors/api/settings",{"palette":"nord"}]]' && cursors().personal.repo.palette === "nord", cursors());
  await pick("cursors/palette", "nord");
  check("and picking it again saves nothing", !posted.length, posted);
  toasts.at(-1).undo();
  await settle();
  check("its Undo makes the repo follow All repos again", saved() === inherits && follows(), cursors());

  const layers = { page: STATE.settings.personal, cursors: cursors().personal };
  const accents = colour => ({ accent_day: colour, accent_night: colour });
  const paintedAccent = personal => { cursors().personal = personal; return repoScheme("cursors").tokens.accent; };
  STATE.settings.personal = { all: {}, repo: accents("#111111") };
  check("another repo is painted in its own custom accent",
    paintedAccent({ all: accents("#222222"), repo: accents("#333333") }) === "#333333", repoScheme("cursors"));
  check("or in the All repos accent it inherits",
    paintedAccent({ all: accents("#222222"), repo: {} }) === "#222222", repoScheme("cursors"));
  check("and in its project colour when its snapshot has no personal settings",
    paintedAccent(undefined) === projectTokens(REPO_READS.get("cursors").state.project).accent, repoScheme("cursors"));
  STATE.settings.personal = layers.page;
  cursors().personal = layers.cursors;

  await pick("cursors/coordinator_merge", "on");
  await pick("cursors/coordinator_merge", "off");
  check("the coordinator's merging is sent as yes or no", saved() === '[["/b/cursors/api/settings",{"coordinator_merge":true}],'
    + '["/b/cursors/api/settings",{"coordinator_merge":false}]]', null);
  openSettings("repo/shop");
  REPO_READS.get("shop").state.settings.work_view = { by: "category", show: { said: false } };
  await pick("shop/work_view", "time");
  check("the Task columns change without losing what the cards show",
    saved() === '[["/b/shop/api/settings",{"work_view":{"by":"time","show":{"said":false}}}]]', null);
  check("a repo without a coordinator says so, with the lines that turn it on",
    pane().includes("This repo has no coordinator.") && pane().includes("[coordinator]"), null);
  await pick("shop/prompts", "off");
  check("turning prompts off in another repo asks first, on its page",
    SETTINGS_SECTION === "repo/shop" && pane().includes("Turn prompts off?") && !posted.length, posted);
  await act("prompts-off");
  check("and only that repo's sessions stop asking", saved() === '[["/b/shop/api/settings",{"prompts":"off"}]]'
    && toasts.at(-1).message === "shop: saved", toasts.at(-1));
  openSettings("repo/rocket");
  check("with the question gone from the others", !pane().includes("Turn prompts off?"), null);
  STATE.settings.prompts = "on";
  for (const section of ["repo/rocket", "general"]) {
    openSettings(section);
    await pick("prompts", "off");
    check(`turning this repo's prompts off asks on ${section}, where it was picked`,
      SETTINGS_SECTION === section && pane().includes("Turn prompts off?") && !posted.length, SETTINGS_SECTION);
    await act("cancel");
  }

  openSettings("repo/sandbox");
  check("a stopped repo's page says how to start it",
    pane().includes("board is not running. Open the repo from its tab") && nav().includes(">stopped<"), null);
  openSettings("repo/not-listed-yet");
  check("a repo the host has not listed yet keeps its page for when it does", SETTINGS_SECTION === "repo/not-listed-yet", SETTINGS_SECTION);
  STATE.settings.personal = personalChange(STATE.settings.personal, "repo", { labels: "flat" });
  PERSONAL_SCOPE = "all";
  await pick("mode", "system");
  await pick("labels", "themed");
  check("Appearance stands in for it and saves its picks for the chosen scope",
    JSON.stringify(posted) === '[["/b/rocket/api/settings",{"personal":{"mode":"system"},"scope":"all"}],'
      + '["/b/rocket/api/settings",{"personal":{"labels":"themed"},"scope":"all"}]]'
      && SETTINGS_SECTION === "repo/not-listed-yet", posted.splice(0));
  check("and previews that scope", document.documentElement.getAttribute("data-labels") === "themed",
    document.documentElement.getAttribute("data-labels"));

  // -- a damaged shared file -----------------------------------------------------
  answer = { ok: false, status: 409, json: async () => ({ error: "the board cannot read /state/.host/settings.json (it is not valid JSON)." }) };
  openSettings("appearance");
  await pick("mode", "day");
  check("a save that meets a damaged file names it on the page and puts the old value back",
    toasts.at(-1).bad && toasts.at(-1).message.includes("/state/.host/settings.json") && settingsNow().mode !== "day", toasts.at(-1));

  console.log(fails ? `\n${fails} failed` : "\nall hosted settings checks passed");
  process.exit(fails ? 1 : 0);
})();
