"use strict";

// Shared by the host and the board, before the board loads its other scripts.
// GitHub's open pull request Octicon, MIT licensed, see vendor/LICENSE-octicons.txt.
const OPEN_PR_PATH = "M1.5 3.25a2.25 2.25 0 1 1 3 2.122v5.256a2.251 2.251 0 1 1-1.5 0V5.372A2.25 2.25 0 0 1 1.5 3.25Zm5.677-.177L9.573.677A.25.25 0 0 1 10 .854V2.5h1A2.5 2.5 0 0 1 13.5 5v5.628a2.251 2.251 0 1 1-1.5 0V5a1 1 0 0 0-1-1h-1v1.646a.25.25 0 0 1-.427.177L7.177 3.427a.25.25 0 0 1 0-.354ZM3.75 2.5a.75.75 0 1 0 0 1.5.75.75 0 0 0 0-1.5Zm0 9.5a.75.75 0 1 0 0 1.5.75.75 0 0 0 0-1.5Zm8.25.75a.75.75 0 1 0 1.5 0 .75.75 0 0 0-1.5 0Z";

/* The app icon's fan of pull request cards, its front card moving to the back over and over.
   `--at` starts it where the clock says, so a redraw does not jump back to the first card. */
const FAN_MS = 3000;
function fan(sync = true) {
  const card = `<i><svg viewBox="0 0 16 16"><path d="${OPEN_PR_PATH}"/></svg></i>`;
  const phase = sync ? ` style="--at:-${Date.now() % FAN_MS}ms"` : "";
  return `<span class="fan"${phase} aria-hidden="true">${card.repeat(3)}</span>`;
}

/* Keep the fan on the same beat across the host-to-board navigation. Setting its
   phase through the DOM also works on the host, whose policy forbids inline styles. */
function drawLaunch(box, repo) {
  box.classList.toggle("opening", !!repo);
  box.style.setProperty("--at", `-${Date.now() % FAN_MS}ms`);
  box.innerHTML = fan(false);
  const label = document.createElement(repo ? "p" : "strong");
  label.textContent = repo ? `Opening ${repo}` : "Pullman";
  box.append(label);
}

/* A board request that gives up after `ms`. A suspended web view can leave a
   fetch pending forever, which would stall the workflow poll. */
const POLL_TIMEOUT_MS = 20000;
async function fetchWithin(url, init, ms) {
  const ctl = new AbortController();
  const timer = setTimeout(() => ctl.abort(), ms);
  try {
    return await fetch(url, Object.assign({}, init, { signal: ctl.signal }));
  } finally {
    clearTimeout(timer);
  }
}

/* A stopped board cannot serve its page yet. Keep this document until it can,
   then reload the same address once, which keeps the view its hash names. */
const START_WAIT_MS = 90000;
const startTimedOut = name => `${name} did not start within ${START_WAIT_MS / 1000} seconds. Its output is in .host/${name}.log under the state root.`;
async function waitForBoard(box, name) {
  const until = Date.now() + START_WAIT_MS;
  while (Date.now() < until) {
    try {
      const res = await fetchWithin("/host/api/boards", { cache: "no-store" }, 5000);
      if (res.status === 401 || res.status === 403) return location.reload();
      if (res.ok) {
        const board = (await res.json()).boards.find(b => b.name === name);
        if (!board || board.running) {
          await SPLASH_HELD;
          return location.reload();
        }
      }
    } catch { /* The host may still be coming up. */ }
    await new Promise(resolve => setTimeout(resolve, 400));
  }
  box.textContent = `${startTimedOut(name)} Reload to try again.`;
}

/* How long the full splash stays up at least, one whole loop of the fan. The first snapshot,
   and the reload once a stopped board runs, wait for `SPLASH_HELD`. */
const SPLASH_MIN_MS = FAN_MS;
let SPLASH_HELD = Promise.resolve();

function showLaunch() {
  const box = document.getElementById("boot");
  const url = new URL(location.href);
  const repo = url.pathname.match(/\/b\/([^/]+)\/$/);
  const home = url.searchParams.get("launch") === "1";
  const name = repo ? repo[1] : "";
  drawLaunch(box, home ? "" : name);
  if (home) {
    // After a reload, the host's page has already shown the splash while the board started.
    const [visit] = performance.getEntriesByType("navigation");
    if (!visit || visit.type !== "reload") SPLASH_HELD = new Promise(resolve => setTimeout(resolve, SPLASH_MIN_MS));
  }
  if (box.hasAttribute("data-starting")) {
    waitForBoard(box, name);
  } else if (home) {
    url.searchParams.delete("launch");
    history.replaceState(history.state, "", url);
  }
}
showLaunch();
