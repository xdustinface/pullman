"use strict";

// ---------------------------------------------------------------------------
// Boot
// ---------------------------------------------------------------------------
// A desktop request can arrive before either startup read, or between retries.
// Store it in the address immediately so later navigation supersedes it.
let viewsRestored = false, restoreAt = BOARD_OPEN;
function requestRepoView(hash) {
  if (viewsRestored) openViewForHash(hash);
  else {
    navigate(hash);
    restoreAt = BOARD_OPEN;
  }
}

// The view restore waits for the first snapshot, which the views render from, and for the
// first workflow answer, which says which sessions open in the agent view.
// The fixture honours the hash too, so `?fixture=1#pr=<n>` opens that pull request.
if (FIXTURE) {
  const fixture = document.createElement("script");
  fixture.src = "js/fixture.js";
  fixture.addEventListener("load", () => {
    FIXTURE_STATE = makeFixture(SCENARIO === "calm");
    startStatusbar();
    startSysbar();
    startPauses();
    // Ages are frozen so two screenshots of the fixture are comparable.
    FETCHED_AT = Date.now() / 1000;
    poll().then(() => FIRST_WORKFLOW).then(bootViews);
  });
  fixture.addEventListener("error", () => showBootError("the fixture script did not load"));
  document.head.append(fixture);
} else {
  startStatusbar();
  startSysbar();
  startPauses();
  // A repo opened from another repo's page draws what that page had read, and the poll checks it.
  const handed = takeHandoff();
  const first = poll();
  if (handed) bootViews(); else first.then(() => FIRST_WORKFLOW).then(bootViews);
  setInterval(poll, 2000);
}
setInterval(tickAges, 1000);
setInterval(paintRefs, 1000);
setInterval(refreshIssues, 1000);
setInterval(refreshOpenConversation, 1000);
function bootViews() {
  if (!STATE) { FIRST_RENDER.then(bootViews); return; }
  viewsRestored = true;
  if (FIXTURE && feature("appruns")) DEVICES = FIXTURE_STATE.devices;
  if (BOARD_OPEN === restoreAt) restoreView();
  else takeKeptView(true);
  if (!FIXTURE && feature("appruns")) fetchDevices();
}
const DEVICE_REFRESH_MS = 10000;
setInterval(refreshDevices, DEVICE_REFRESH_MS);
// These prompts Claude reads are rendered, so one mount on the document covers each draw. A
// `<prompt-field>` takes files by itself.
mountPathTarget(document, (text, box) => { if (box.isConnected) insertAtCaret(box, text); },
  "#bl-new, [data-bl-box], #cv-msg, [data-coown], #issue-form textarea[name=prompt]");
window.addEventListener("focus", focusSession);
for (const type of ["dragover", "drop"]) window.addEventListener(type, refuseStrayFile);
