"use strict";

// The master switch is shared. Every running board, even one hidden from the tab bar,
// acknowledges it separately. A stale response from before a press cannot settle that press.
const PAUSES = new Map();
const PAUSE_TIMEOUT_MS = 4000, PAUSE_BUSY_POLL_MS = 500;
let PAUSE_EPOCH = 0, PAUSE_TIMER = 0, PAUSE_WRITING = false, PAUSE_ALL = false;
let PAUSE_GROUP = "", PAUSE_READY = false;
const pauseHere = () => HOSTED ? HOSTED.name : "";
const pauseUrl = name => HOSTED ? repoUrl(name, "api/pause") : API + "pause";
const changingPause = p => p && (p.phase === "pausing" || p.phase === "resuming");
const pauseIcon = play => '<svg aria-hidden="true" viewBox="0 0 16 16" fill="currentColor">'
  + (play ? '<path d="M4 2 Q4 1 5 1.5 L14 7.5 Q15 8 14 8.5 L5 14.5 Q4 15 4 14Z"/>'
    : '<rect x="3" y="2" width="3.6" height="12" rx="1"/><rect x="9.4" y="2" width="3.6" height="12" rx="1"/>') + "</svg>";

function pauseButton(name, master = false) {
  const read = PAUSES.get(name);
  if (!read || (read.missing && !changingPause(read) && !PAUSE_GROUP)) return "";
  if (!master && PAUSE_GROUP) return "";
  const moving = master ? PAUSE_GROUP : changingPause(read) && read.phase;
  const paused = master ? PAUSE_ALL : read.repo;
  const label = master ? "all repos" : HOSTED ? repoLabel(name) : "this repo";
  const verb = paused ? "Resume" : "Pause";
  const detail = master ? [...PAUSES].filter(([, p]) => p.detail)
    .map(([n, p]) => n ? n + " · " + p.detail : p.detail).join("\n") : read.detail;
  if (moving) {
    const text = moving === "pausing" ? "Pausing…" : "Resuming…";
    const pending = master ? [...PAUSES] : [[name, read]];
    const manual = pending.find(([, p]) => !p.missing && p.manual);
    let action = "";
    if (manual) {
      const target = manual[0];
      const repo = HOSTED ? repoLabel(target) : "agents";
      action = `<button class="pause-btn held" data-pause="${esc(target)}" data-scope="manual"`
        + ` title="Leave pending agent turns for manual restart · ${esc(manual[1].detail)}">I’ll restart ${esc(repo)}</button>`;
    } else if (moving === "pausing" && pending.some(([, p]) => p.delayed || p.missing)) {
      action = `<button class="pause-btn held" data-pause="${esc(name)}" data-scope="${master ? "all" : "repo"}">Cancel pause</button>`;
    }
    return `<span class="pause-wait ghwait line" role="status" title="${esc(detail || text)}">${fan(false)}${text}</span>` + action;
  }
  if (!master && PAUSE_ALL) return paused ? '<span class="paused-mark" title="Stays paused on Resume all">Ⅱ</span>' : "";
  const title = verb + " " + label + (paused ? "" : " · Interrupt agents and stop builds");
  return `<button class="pause-btn${paused ? " held" : ""}" data-pause="${esc(name)}" data-scope="${master ? "all" : "repo"}"`
    + ` aria-label="${esc(title)}" title="${esc(title)}"${PAUSE_WRITING ? " disabled" : ""}>`
    + pauseIcon(paused) + (master ? verb + " all" : HOSTED ? "" : verb) + "</button>";
}

function drawPauses() {
  const box = el("pause-controls");
  const controls = [HOSTED ? "" : pauseButton(""), pauseButton(pauseHere(), true)];
  // `patchHTML` pairs nodes by position. Without a slot each, a focused repo button could become `Pause all`.
  patchHTML(box, controls.some(Boolean) ? controls.map(c => `<span class="pause-slot">${c}</span>`).join("") : "");
  if (HOSTED) drawSysbar();
}

function pauseTargets() {
  return [...new Set([pauseHere(), ...HOST_BOARDS.filter(b => b.running).map(b => b.name)])];
}

function schedulePauses() {
  clearTimeout(PAUSE_TIMER);
  const busy = PAUSE_GROUP || [...PAUSES.values()].some(changingPause);
  PAUSE_TIMER = setTimeout(readPauses, busy ? PAUSE_BUSY_POLL_MS : HOST_POLL_MS);
}

async function readPauses() {
  if (PAUSE_WRITING || FIXTURE) return;
  if (document.hidden) { schedulePauses(); return; }
  clearTimeout(PAUSE_TIMER);
  const epoch = ++PAUSE_EPOCH, names = pauseTargets();
  const answers = await Promise.all(names.map(async name => {
    try {
      const res = await fetchWithin(pauseUrl(name), { cache: "no-store" }, PAUSE_TIMEOUT_MS);
      if (res.ok) return await res.json();
    } catch { /* keep the last reading until the board answers */ }
    return null;
  }));
  if (epoch !== PAUSE_EPOCH) return;
  for (const name of PAUSES.keys()) if (!names.includes(name)) PAUSES.delete(name);
  answers.forEach((p, i) => {
    if (p) PAUSES.set(names[i], p);
    else PAUSES.set(names[i], { ...PAUSES.get(names[i]), missing: true, detail: "Board not answering" });
  });
  const current = answers.find(Boolean);
  if (current) PAUSE_ALL = current.all;
  if (PAUSE_ALL) {
    PAUSE_GROUP = answers.every(p => p && p.all && p.phase === "paused") ? "" : "pausing";
  } else {
    // Only boards recovering from the master switch can hold up Resume all.
    // An individual pause needs its own controls, including Cancel pause.
    PAUSE_GROUP = answers.some(p => p && p.resuming_all) ? "resuming" : "";
  }
  drawPauses();
  schedulePauses();
}

async function changePause(button) {
  if (PAUSE_WRITING) return;
  const { pause: name, scope } = button.dataset, master = scope === "all";
  const before = PAUSES.get(name);
  const manual = scope === "manual";
  const paused = !manual && !(master ? PAUSE_ALL : before.repo);
  const phase = paused ? "pausing" : "resuming";
  PAUSE_WRITING = true;
  ++PAUSE_EPOCH;
  if (master) PAUSE_GROUP = phase;
  else PAUSES.set(name, { ...before, phase });
  if (HOSTED) dismissTabCard(name);
  drawPauses();
  try {
    if (FIXTURE) {
      await new Promise(resolve => setTimeout(resolve, 1200));
      if (master) PAUSE_ALL = paused;
      for (const [key,p] of PAUSES) {
        if (!master && key === name) p.repo = paused;
        p.phase = PAUSE_ALL || p.repo ? "paused" : "running";
      }
      PAUSE_GROUP = "";
      return;
    }
    const res = await fetchWithin(pauseUrl(name), {
      method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify(manual ? { manual: true } : { scope, paused }),
    }, POLL_TIMEOUT_MS);
    const body = await res.json();
    if (!res.ok || !body.ok) throw new Error(body.error || "Pause request failed");
    PAUSES.set(name, body);
    PAUSE_ALL = body.all;
    if (manual) toast("Continue these sessions manually · " + before.detail);
  } catch (err) {
    PAUSES.set(name, before);
    if (master) PAUSE_GROUP = "";
    toast(String(err), null, true);
  } finally {
    PAUSE_WRITING = false;
    drawPauses();
    if (!FIXTURE) readPauses();
  }
}

function startPauses() {
  if (HOSTED) el("sysbar").insertBefore(el("pause-controls"), el("settingsbtn"));
  el("pause-controls").addEventListener("click", ev => {
    const btn = ev.target.closest("[data-pause]");
    if (btn) changePause(btn);
  });
  if (FIXTURE) {
    for (const name of pauseTargets()) PAUSES.set(name, { phase: "running", repo: false, all: false });
    drawPauses();
  } else {
    PAUSE_READY = true;
    if (!HOSTED || HOST_BOARDS.length) readPauses();
    else schedulePauses();
    document.addEventListener("visibilitychange", () => { if (!document.hidden) readPauses(); });
  }
}
