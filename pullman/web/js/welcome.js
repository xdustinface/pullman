// The guided first setup: one question per screen, each filled in with what is already on
// this machine. Served by `welcome.py` in place of the board, so it loads none of the
// board's scripts.

const el = id => document.getElementById(id);
const esc = text => String(text ?? "").replace(/[&<>"']/g, c => `&#${c.charCodeAt(0)};`);
const glyph = (path, width = 1.8) => `<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="${width}"`
  + ` stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="${path}"/></svg>`;
const TICK = glyph("m3 8.5 3.2 3.2L13 4.8", 2.2);
const DONE = `<span class="tick">${TICK}</span>`;
const BUSY = `<span class="busy"></span>`;
const FIND = glyph("M7 12A5 5 0 1 0 7 2a5 5 0 0 0 0 10zM10.7 10.7 14 14", 1.6);
const LOCK = `<span class="lock" title="Private">${glyph("M4 7.5h8v5.5H4zM5.8 7.5V5.2a2.2 2.2 0 0 1 4.4 0v2.3", 1.4)}</span>`;
const INSTALL = {
  gh: "https://cli.github.com/",
  claude: "https://docs.anthropic.com/en/docs/claude-code",
  codex: "https://github.com/openai/codex",
  antigravity: "https://antigravity.google/docs/cli/",
};
const providerLogo = id => `<span class="plogo ${esc(id)}" aria-hidden="true">${PROVIDER_LOGOS[id]
  ? `<svg viewBox="0 0 24 24" fill="currentColor" fill-rule="evenodd"><path d="${PROVIDER_LOGOS[id]}"/></svg>` : esc(id[0])}</span>`;
const bigLogo = () => `<span class="logo big">${el("w-logo").innerHTML}</span>`;
const short = repo => repo.split("/")[1];
const count = (n, word) => `${n} ${word}${n === 1 ? "" : "s"}`;

const STEPS = ["hello", "github", "repos", "folders", "accounts", "done"];
// How often the page asks for news, and how many past repos it picks by itself.
const POLL_MS = 900;
const PREPICKED = 3;
// How long the board may take to answer once this page handed over to it.
const START_MS = 60000;

let step = "hello";
let data = null;
let picked = new Set();
// Whether the user changed the picks, after which nothing is picked for them.
let chosen = false;
// Where the user put a repo: its folder, and whether it is checked out there anew.
const placed = new Map();
let base = "";
let find = "";
let menu = null;
// The provider the question how to pay is open for.
let paying = null;
// Why the key just sent was refused, shown under its field until another one is typed.
let refused = "";
let opening = false;
let drawn = "";

/* ---- what is picked, and where ---- */
const repos = () => (data ? data.repos.list : []);
const picks = () => repos().filter(r => picked.has(r.repo));
const newHome = repo => `${base || data.base}/${short(repo)}`;
const placeOf = r => placed.get(r.repo) || (r.at.length ? { path: r.at[0], new: false } : { path: newHome(r.repo), new: true });

/* Picks the repo Pullman was started in and those with the most past sessions. A fork and its
   upstream can share a checkout, and only one of them is picked since each folder gets one board. */
function prepick() {
  if (chosen || !data || !data.looked) return;
  const seen = new Set();
  const alone = r => !r.at.length || (!seen.has(r.at[0]) && seen.add(r.at[0]));
  const rows = [...repos()].sort((a, b) => b.here - a.here || b.sessions - a.sessions).filter(alone);
  const used = rows.filter(r => r.sessions).sort((a, b) => b.sessions - a.sessions).slice(0, PREPICKED);
  picked = new Set([...rows.filter(r => r.here), ...used].map(r => r.repo));
}

/* Takes the picks and folders from the setup on the server, after the page was loaded again. */
function resume() {
  const found = new Set(repos().flatMap(r => r.at));
  step = "done";
  chosen = true;
  picked = new Set(data.setups.map(s => s.repo));
  for (const s of data.setups) placed.set(s.repo, { path: s.path, new: s.step !== "ready" && !found.has(s.path) });
}

function ago(when) {
  const days = Math.floor((Date.now() - Date.parse(when)) / 86400000);
  if (!(days >= 0)) return "";
  if (days === 0) return "today";
  if (days === 1) return "yesterday";
  if (days < 14) return `${days} days ago`;
  return days < 60 ? `${Math.floor(days / 7)} weeks ago` : `${Math.floor(days / 30)} months ago`;
}

/* ---- the screens ---- */
const title = (heading, lead) => `<div><h1 tabindex="-1">${heading}</h1><p class="lead">${lead}</p></div>`;

function helloScreen() {
  return `${bigLogo()}<div><h1 tabindex="-1">Welcome to Pullman</h1><p class="lead">One board for your pull requests, your agents`
    + ` and everything they have in flight. Setting it up takes a few minutes.</p></div>`
    + `<button class="btn primary big" data-act="next">Get started</button>`;
}

function githubScreen() {
  const g = data.github;
  const head = title("Connect GitHub", "Your pull requests, issues and checks come from there.");
  if (g.state === "loading") return head + `<div class="waits">${BUSY}Looking for your login</div>`;
  if (g.state === "ok") {
    return head + `<div class="box"><div class="row">${DONE}<div class="two"><b>Connected as ${esc(g.login)}</b>`
      + `<small>The GitHub CLI may have access beyond the repositories you choose here.</small></div></div></div>`;
  }
  if (g.state === "missing") {
    return head + `<div class="mid"><p class="note">Pullman talks to GitHub through GitHub's own command line tool, <code>gh</code>.`
      + ` It is not installed here yet.</p><a class="btn primary big" href="${INSTALL.gh}" target="_blank" rel="noreferrer">Get the GitHub CLI</a>`
      + `<button class="quiet" data-act="github" data-op="refresh">I installed it, look again</button></div>`;
  }
  if (g.state === "waiting") {
    if (!g.code || !g.url) return head + `<div class="waits">${BUSY}Asking GitHub for a code</div>`;
    const code = [...g.code].map(c => (c === "-" ? `<i class="dash">-</i>` : `<i>${esc(c)}</i>`)).join("");
    return head + `<div class="mid"><div class="code" role="img" aria-label="Code ${esc(g.code)}">${code}</div>`
      + `<p class="note">Enter this code on GitHub. “Existing access” lists permissions you already granted the GitHub CLI. Pullman requests no extra permissions.</p>`
      + `<a class="btn primary big" data-act="copy" data-code="${esc(g.code)}" href="${esc(g.url)}" target="_blank" rel="noreferrer">Copy the code and open GitHub</a>`
      + `<div class="waits">${BUSY}Waiting for GitHub</div><button class="quiet" data-act="github" data-op="cancel">Cancel</button></div>`;
  }
  const failed = g.error ? `<p class="note bad">${esc(g.error)}</p>` : "";
  if (g.state === "error") {
    return head + `<div class="mid">${failed}<button class="btn big" data-act="github" data-op="refresh">Try again</button></div>`;
  }
  return head + `<div class="mid"><button class="btn primary big" data-act="github" data-op="login">${GITHUB_ICON}Connect GitHub</button>${failed}`
    + `<p class="note">You’ll sign in to the GitHub CLI. Its standard permissions include reading and writing private repositories, reading organization membership and creating gists. Choosing repositories here won’t limit that access.</p></div>`;
}

function repoRow(r) {
  const on = picked.has(r.repo);
  const said = r.sessions ? `${count(r.sessions, "session")} lately` : r.at.length ? "on this machine" : "";
  return `<button class="row" role="checkbox" aria-checked="${on}" data-act="pick" data-repo="${esc(r.repo)}">`
    + `<span class="check">${TICK}</span><span><span class="own">${esc(r.repo.split("/")[0])} / </span><b>${esc(short(r.repo))}</b></span>`
    + `${r.private ? LOCK : ""}<span class="sp"></span><small>${said}</small><small class="when">${r.pushed_at ? ago(r.pushed_at) : ""}</small></button>`;
}

function reposScreen() {
  const word = find.trim().toLowerCase();
  const all = repos().filter(r => !word || r.repo.toLowerCase().includes(word));
  const group = (name, list) => (list.length ? `<div class="group">${name}</div>${list.map(repoRow).join("")}` : "");
  const busy = data.repos.state === "loading" || !data.looked;
  const near = r => r.here || r.sessions;
  const list = group("You worked here lately", all.filter(near).sort((a, b) => b.here - a.here || b.sessions - a.sessions))
    + group("Everything else", all.filter(r => !near(r)))
    || `<div class="row"><small>${word ? "No repo matches that." : busy ? "" : "GitHub lists no repo for you."}</small></div>`;
  return title("Which repos do you work on?", "Pick as many as you like. Each gets a board of its own, and you can add more later.")
    + `<div><div class="box"><label class="find">${FIND}<input data-field="find" value="${esc(find)}" placeholder="Find a repo" aria-label="Find a repo"></label>`
    + `<div class="list" data-scroll="repos">${list}</div></div>`
    + (busy ? `<div class="under">${BUSY}Reading your repos</div>` : "")
    + (data.repos.error ? `<p class="note bad under">${esc(data.repos.error)}</p>`
      + `<button class="quiet" data-act="github" data-op="refresh">Try again</button>` : "") + `</div>`;
}

function foldersScreen() {
  const rows = picks().map(r => {
    const at = placeOf(r);
    const said = at.new ? "Not here yet, so it gets checked out"
      : r.at.length > 1 && !placed.has(r.repo) ? `Found ${r.at.length} checkouts, this one was used last` : "Already here, and stays as it is";
    return `<div class="row">${at.new ? `<span class="tick" style="visibility:hidden"></span>` : DONE}<div class="two"><b>${esc(short(r.repo))}</b><small>${said}</small></div><span class="sp"></span>`
      + `<button class="pick" data-act="menu" data-kind="place" data-repo="${esc(r.repo)}" title="${esc(at.path)}" aria-label="Folder of ${esc(short(r.repo))}, ${esc(at.path)}"><span>&lrm;${esc(at.path)}</span></button></div>`;
  }).join("");
  return title("Where are they on this machine?", "Pullman looked for checkouts and filled in what it found.")
    + `<div><div class="box">${rows}</div><div class="under"><span>New checkouts go to</span>`
    + `<button class="pick" data-act="menu" data-kind="base" aria-label="Folder for new checkouts"><span>&lrm;${esc(base || data.base)}</span></button>`
    + `<span class="sp"></span><button class="quiet" data-act="menu" data-kind="look">Look in another folder</button></div></div>`;
}

const READY_STATES = ["ok", "expiring"];
const readyAccounts = () => (data.accounts || []).filter(a => READY_STATES.includes(a.state));

function accountRow(p, a) {
  const flow = data.sign_in, ways = payWays(p);
  const mine = flow && flow.provider === p.id && (a ? flow.account === a.id : !flow.account);
  const waits = mine && flow.step === "waiting";
  const asks = !a && !waits && paying === p.id;
  const ready = a && READY_STATES.includes(a.state);
  const byUse = a && p.api_plan && a.plan === p.api_plan;
  const said = !p.installed ? "Not installed on this machine" : !a && p.id === "antigravity" ? "Links this machine’s shared Antigravity login. Choose your personal Google subscription."
    : !a ? "No account added yet" : a.state === "signed_out" ? "Not signed in"
    : a.state === "no_plan" ? `${a.email || "Signed in"}, but with no paid plan` : a.state === "unknown" ? a.error
      : byUse ? (a.email ? `${a.email}, pays by API usage` : "Pays by API usage")
        : [a.email, a.plan && p.id !== "antigravity" && `${a.plan} plan`].filter(Boolean).join(", ") || "Signed in";
  const act = !p.installed ? `<a class="btn" href="${INSTALL[p.id]}" target="_blank" rel="noreferrer">How to install</a>`
    : ready ? DONE : waits ? (keyStep(flow) === "paste" ? "" : BUSY)
      : a ? `<button class="btn" data-act="account" data-op="sign_in" data-provider="${esc(p.id)}" data-account="${esc(a.id)}">${byUse && apiWay(p.id).act || "Sign in"}</button>`
      : ways.length ? `<button class="btn" data-act="ways" data-provider="${esc(p.id)}" aria-expanded="${asks}">${asks ? "Close" : "Add account"}</button>`
      : `<button class="btn" data-act="account" data-op="add" data-provider="${esc(p.id)}" title="Opens ${esc(p.label)}'s own sign-in in your browser">Add account</button>`;
  const row = `<div class="row">${providerLogo(p.id)}<div class="two"><b>${esc(p.label)}</b><small><span>${esc(said)}</span></small></div><span class="sp"></span>${act}</div>`;
  return row + (waits ? signingRow(flow, p) : asks ? waysRow(p, ways)
    : mine && flow.error ? `<div class="signing"><p class="note bad">${esc(sentence(flow.error))}</p></div>` : "");
}

const waysRow = (p, ways) => `<div class="signing ways"><p>How do you pay for ${esc(p.label)}?</p>`
  + wayRows(ways, w => `<button class="btn" data-act="account" data-op="add" data-provider="${esc(p.id)}" data-api="${w.api ? 1 : ""}">${w.act}</button>`) + `</div>`;

function signingRow(flow, p) {
  const way = flow.api ? apiWay(p.id) : {}, step = keyStep(flow);
  const cancel = `<button class="quiet" data-act="account" data-op="cancel">Cancel</button>`;
  if (step === "paste") {
    return `<div class="signing keyed"><b>Paste an ${way.key}</b>`
      + `<form data-form="code"><input class="text" type="password" name="value" data-for="${esc(signInName(flow))}" placeholder="Paste the whole key" aria-label="${way.key}" autocomplete="off" spellcheck="false"`
      + `${refused ? ` aria-invalid="true" aria-describedby="w-refused"` : ""}><button class="btn primary">${flow.account ? way.again : "Add account"}</button></form>`
      + (refused ? `<p class="note bad" id="w-refused" role="alert">${esc(sentence(refused))}</p>` : "")
      + `<p class="note">${keyNote(esc(p.label))}</p><div class="make">`
      + (flow.url ? `<a href="${esc(flow.url)}" target="_blank" rel="noreferrer">${way.make}</a>` : "") + `<span class="sp"></span>${cancel}</div></div>`;
  }
  if (step === "store") return `<div class="signing"><span>${esc(p.label)} is storing the key.</span></div>`;
  return `<div class="signing"><span>Finish signing in to ${way.place || esc(p.label)} in your browser.</span>`
    + (flow.url ? `<a class="quiet" href="${esc(flow.url)}" target="_blank" rel="noreferrer">Open the page again</a>` : "")
    + (flow.takes_code ? `<form data-form="code"><input class="text" name="value" data-for="${esc(signInName(flow))}" placeholder="Paste the code it shows" aria-label="Sign-in code" autocomplete="off"> <button class="btn">Send</button></form>` : "")
    + `${cancel}</div>`;
}

function accountsScreen() {
  const head = title("Who does the work?", "Add an account for the coding agent you use. One is enough to start.");
  if (!data.accounts) return head + `<div class="waits">${BUSY}Looking for your accounts</div>`;
  const rows = data.providers.map(p => {
    const mine = p.installed ? data.accounts.filter(a => a.provider === p.id) : [];
    return (mine.length ? mine : [null]).map(a => accountRow(p, a)).join("");
  }).join("");
  const missing = data.providers.some(p => !p.installed || !data.accounts.some(a => a.provider === p.id));
  return head + `<div><div class="box">${rows}</div><div class="under"><span>You can add more accounts later, in Settings.</span><span class="sp"></span>`
    + (missing ? `<button class="quiet" data-act="account" data-op="refresh">Look again</button>` : "") + `</div></div>`;
}

const firstSetup = () => data.setups.find(s => (repos().find(r => r.repo === s.repo) || {}).here) || data.setups[0];

function doneScreen() {
  const all = data.setups, failed = all.filter(s => s.step === "failed"), busy = all.some(s => s.step === "cloning");
  const first = firstSetup();
  const rows = all.map(s => {
    const said = s.step === "failed" ? s.error : s.step === "cloning" ? "Setting up" : s.path;
    const act = s.step === "failed" ? `<button class="btn" data-act="again">Try again</button>`
      : s.step === "ready" && !busy && !opening && s !== first ? `<button class="btn" data-act="beside" data-repo="${esc(s.repo)}">Open its board</button>` : "";
    return `<div class="row">${s.step === "ready" ? DONE : s.step === "cloning" ? BUSY : `<span class="tick" style="visibility:hidden"></span>`}`
      + `<div class="two"><b>${esc(short(s.repo))}</b>${s.step === "failed" ? `<span class="note bad">${esc(said)}</span>` : `<small><span>${esc(said)}</span></small>`}</div><span class="sp"></span>${act}</div>`;
  }).join("");
  const head = !all.length || busy ? ["Setting up", "A repo that is not here yet is checked out first. That can take a while."]
    : failed.length ? ["Almost there", "One part did not work. You can try it again, or open the rest."]
      : ["You're all set", "Nothing runs until you start it."];
  const go = first && first.step === "ready" && !busy;
  return `${bigLogo()}${title(...head)}<div class="box" style="width:100%">${rows || `<div class="row">${BUSY}</div>`}</div>`
    + `<button class="btn primary big" data-act="open" ${go && !opening ? "" : "disabled"}>${opening ? "Starting your board" : `Open ${first ? `the ${esc(short(first.repo))}` : "your"} board`}</button>`;
}

const SCREENS = { hello: helloScreen, github: githubScreen, repos: reposScreen, folders: foldersScreen, accounts: accountsScreen, done: doneScreen };
const ready = {
  github: () => data.github.state === "ok",
  repos: () => picks().length > 0,
  folders: () => true,
  accounts: () => Boolean(data.accounts),
};

function footer() {
  if (step === "hello" || (step === "done" && (opening || !data.setups.some(s => s.step === "failed")))) return "";
  const label = step === "accounts" ? (data.accounts && !readyAccounts().length ? "Continue without one" : "Set it up") : "Continue";
  return `<button class="btn big" data-act="back">Back</button>`
    + (ready[step] ? `<button class="btn primary big" data-act="next" ${ready[step]() ? "" : "disabled"}>${label}</button>` : "");
}

/* ---- the menu that picks a folder ---- */
function menuHTML() {
  if (!menu) return "";
  const way = (path, label, isNew, mono) => `<button class="way" data-act="place" data-path="${esc(path)}" data-new="${isNew ? 1 : ""}">`
    + `<span class="${mono ? "mono" : ""}">${esc(label)}</span>${isNew ? "" : "<small>found</small>"}</button>`;
  let ways = "";
  if (menu.kind === "place") {
    const r = repos().find(x => x.repo === menu.repo);
    ways = r.at.map(p => way(p, p, false, true)).join("");
    if (!r.at.includes(newHome(r.repo))) ways += way(newHome(r.repo), `Check it out to ${newHome(r.repo)}`, true);
  }
  const says = { place: "Another folder", base: "A folder for new checkouts", look: "A folder to look in" }[menu.kind];
  return `<div class="menu" style="left:${menu.x}px;top:${menu.y}px">${ways}<form data-form="folder"><input class="text" name="value" data-field="folder" value="${esc(menu.text || "")}"`
    + ` placeholder="~/code" aria-label="${says}" autocomplete="off" spellcheck="false"><button class="btn primary">${menu.kind === "look" ? "Look" : "Use"}</button></form>`
    + (menu.error ? `<p class="note bad">${esc(menu.error)}</p>` : `<p class="note">${says}</p>`) + `</div>`;
}

/* ---- drawing ---- */
function draw(entered = false) {
  if (!data && step !== "hello") return;
  const html = { main: SCREENS[step](), foot: footer(), pop: menuHTML() };
  const now = JSON.stringify([step, html]);
  if (!entered && now === drawn) return;
  drawn = now;
  const held = document.activeElement && document.activeElement.dataset ? document.activeElement : null;
  const field = held && held.dataset.field ? [held.dataset.field, held.selectionStart, held.value] : null;
  const code = document.querySelector(`[data-form="code"] input`);
  const typed = code ? [code.value, code === held, code.selectionStart] : null;
  const key = held && held.dataset.act && !entered ? JSON.stringify({ ...held.dataset }) : null;
  const list = document.querySelector("[data-scroll]");
  const top = list ? list.scrollTop : 0;

  el("w-dots").innerHTML = step === "hello" || step === "done" ? ""
    : STEPS.slice(1, -1).map((_, i) => `<i class="${i < STEPS.indexOf(step) ? "on" : ""}"></i>`).join("");
  el("w-main").innerHTML = `<div class="ask${step === "hello" || step === "done" ? " alone" : ""}${entered ? " in" : ""}">${html.main}</div>`;
  el("w-foot").innerHTML = html.foot;
  el("w-pop").innerHTML = html.pop;

  const again = document.querySelector("[data-scroll]");
  if (again && !entered) again.scrollTop = top;
  const next = typed && document.querySelector(`[data-form="code"] input`);
  // Only within one sign-in, or a key could reach another account. Never into another kind of
  // field either, which could show a key that was hidden.
  if (next && next.type === code.type && next.dataset.for === code.dataset.for) {
    next.value = typed[0];
    if (typed[1]) { next.focus(); next.setSelectionRange(typed[2], typed[2]); }
  }
  if (field && !entered) {
    const input = document.querySelector(`[data-field="${field[0]}"]`);
    if (input) { input.value = field[2]; input.focus(); input.setSelectionRange(field[1], field[1]); }
  } else if (key) {
    const same = [...document.querySelectorAll("[data-act]")].find(n => JSON.stringify({ ...n.dataset }) === key);
    if (same) same.focus();
  } else if (entered) {
    const heading = document.querySelector("h1");
    if (heading) heading.focus({ preventScroll: true });
  }
}

function say(text) { el("w-said").textContent = text || ""; }

function go(to) {
  step = to;
  menu = null;
  say("");
  draw(true);
  // A search field is what a list of repos is used through.
  const input = step === "repos" && document.querySelector(`[data-field="find"]`);
  if (input) input.focus();
}

/* ---- talking to the server ---- */
async function post(route, body) {
  const res = await fetch(route, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) });
  const reply = await res.json();
  if (!res.ok || reply.ok === false) throw new Error(reply.error || reply.message || "that did not work");
  return reply;
}

async function ask(route, body, fail = say) {
  say("");
  try {
    const reply = await post(route, body);
    await load();
    return reply;
  } catch (err) {
    fail(err.message);
    return null;
  }
}

const refuse = why => { refused = why; draw(); };

async function load() {
  const res = await fetch(`${API}welcome`);
  if (!res.ok) throw new Error(`the setup answered ${res.status}`);
  data = await res.json();
  if (step === "hello" && data.setups.length) resume();
  prepick();
  draw();
}

async function poll() {
  if (!opening) {
    try {
      await load();
      if (el("w-said").dataset.lost) { delete el("w-said").dataset.lost; say(""); }
    } catch (err) {
      el("w-said").dataset.lost = "1";
      say("Pullman does not answer. Start it again with `pullman`.");
    }
  }
  setTimeout(poll, POLL_MS);
}

function setUp() {
  return ask(`${API}welcome/setup`, { repos: picks().map(r => ({ repo: r.repo, path: placeOf(r).path })) });
}

/* The setup's process becomes the board, so the same address answers as the board a moment later.
   A board that already runs has an address of its own. */
async function openBoard() {
  const first = firstSetup();
  opening = true;
  draw();
  try {
    const { url } = await post(`${API}welcome/open`, { repo: first.repo });
    if (url) { location.replace(url); return; }
  } catch (err) {
    opening = false;
    say(err.message);
    draw();
    return;
  }
  const until = Date.now() + START_MS;
  while (Date.now() < until) {
    await new Promise(next => setTimeout(next, 400));
    try {
      const res = await fetch(`${API}healthz`);
      if (res.ok && (await res.json()).project) { location.replace("/"); return; }
    } catch (err) {
      // Nothing listens between the two, so a refused connection is expected here.
    }
  }
  say("The board did not start. Look at the terminal Pullman runs in.");
}

/* ---- what a press does ---- */
const ACTS = {
  async next() {
    if (ready[step] && !ready[step]()) return;
    if (step === "accounts" && !(await setUp())) return;
    go(STEPS[STEPS.indexOf(step) + 1]);
  },
  back() { go(STEPS[STEPS.indexOf(step) - 1]); },
  github(act) { ask(`${API}welcome/github`, { op: act.dataset.op }); },
  copy(act) { post(`${API}clipboard`, { text: act.dataset.code }).catch(() => say("The code could not be copied, so type it in.")); },
  pick(act) {
    chosen = true;
    const { repo } = act.dataset;
    if (!picked.delete(repo)) picked.add(repo);
    draw();
  },
  menu(act) {
    const at = act.getBoundingClientRect();
    menu = { kind: act.dataset.kind, repo: act.dataset.repo, x: Math.max(8, Math.min(at.left, innerWidth - 330)), y: at.bottom + 5, text: "" };
    draw();
    document.querySelector("#w-pop input").focus();
  },
  place(act) {
    placed.set(menu.repo, { path: act.dataset.path, new: Boolean(act.dataset.new) });
    menu = null;
    draw();
  },
  ways(act) {
    paying = paying === act.dataset.provider ? null : act.dataset.provider;
    draw();
  },
  async account(act) {
    const { op, provider, account, api } = act.dataset;
    paying = null;
    refused = "";
    await ask(`${API}welcome/account`, { op, provider, account, api: api === "1" });
    const key = document.querySelector(`[data-form="code"] input[type="password"]`);
    if (key) key.focus();
  },
  again() { setUp(); },
  async beside(act) {
    act.disabled = true;
    await ask(`${API}welcome/beside`, { repo: act.dataset.repo });
    act.disabled = false;
  },
  open: openBoard,
};

async function useFolder(text) {
  const { kind, repo } = menu;
  menu.text = text;
  try {
    if (kind === "look") await post(`${API}welcome/look`, { path: text });
    else if (kind === "base") base = text.replace(/(.)\/+$/, "$1");
    else {
      const at = await post(`${API}welcome/place`, { repo, path: text });
      placed.set(repo, { path: at.path, new: at.new });
    }
  } catch (err) {
    menu.error = err.message;
    draw();
    return;
  }
  menu = null;
  if (kind === "look") await load();
  draw();
}

document.addEventListener("click", ev => {
  const act = ev.target instanceof Element ? ev.target.closest("[data-act]") : null;
  if (act) ACTS[act.dataset.act](act);
  else if (menu && !ev.target.closest(".menu")) { menu = null; draw(); }
});
document.addEventListener("submit", ev => {
  ev.preventDefault();
  const value = ev.target.elements.value.value.trim();
  if (!value) return;
  if (ev.target.dataset.form === "folder") useFolder(value);
  else ask(`${API}welcome/account`, { op: "code", code: value }, data.sign_in && data.sign_in.takes_key ? refuse : say);
});
document.addEventListener("input", ev => {
  if (ev.target.dataset.field === "find") { find = ev.target.value; draw(); }
  else if (refused && ev.target.type === "password") refuse("");
});
document.addEventListener("keydown", ev => {
  if (ev.key === "Escape" && (menu || paying)) { menu = paying = null; draw(); }
  // Return takes the screen as it is, unless something on it has the focus.
  const on = document.activeElement;
  if (ev.key === "Enter" && !menu && (!on || on === document.body || on.tagName === "H1" || on.dataset.field === "find")) {
    const main = document.querySelector("#w-main .btn.primary:not(:disabled), #w-foot .btn.primary:not(:disabled)");
    if (main) { ev.preventDefault(); main.click(); }
  }
});

el("w-brand").innerHTML = el("w-logo").innerHTML;
draw(true);
poll();
