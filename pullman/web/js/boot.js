"use strict";

// ---------------------------------------------------------------------------
// Boot
// ---------------------------------------------------------------------------
drawDeckTabs();
// The view restore waits for the first snapshot, which the views render from, and for the
// first workflow answer, which says which sessions open in the agent view.
// The fixture honours the hash too, so `?fixture=1#pr=<n>` opens that pull request.
if (FIXTURE) {
  const fixture = document.createElement("script");
  fixture.src = "js/fixture.js";
  fixture.addEventListener("load", () => {
    FIXTURE_STATE = makeFixture(SCENARIO === "calm");
    startSysbar();
    // Ages are frozen so two screenshots of the fixture are comparable.
    FETCHED_AT = Date.now() / 1000;
    poll().then(() => FIRST_WORKFLOW).then(bootViews);
  });
  fixture.addEventListener("error", () => showBootError("the fixture script did not load"));
  document.head.append(fixture);
} else {
  startSysbar();
  // A repo opened from another repo's page draws what that page had read, and the poll checks it.
  const handed = takeHandoff();
  const first = poll();
  if (handed) bootViews(); else first.then(() => FIRST_WORKFLOW).then(bootViews);
  setInterval(poll, 2000);
}
setInterval(tickAges, 1000);
setInterval(paintRefs, 1000);
setInterval(refreshIssues, 1000);
function bootViews() {
  if (FIXTURE && feature("appruns")) DEVICES = FIXTURE_STATE.devices;
  restoreView();
  if (!FIXTURE && feature("appruns")) fetchDevices();
}
// Re-read while the runner is open, so a device that drops off is caught before a run.
const DEVICE_REFRESH_MS = 10000;
setInterval(() => { if (!FIXTURE && feature("appruns") && !el("runner").hidden) fetchDevices(true); }, DEVICE_REFRESH_MS);
// Mounted once, because the prompt box is in the page's markup rather than rendered.
mountPathTarget(el("todo-prompt"), text => insertAtCaret(el("todo-prompt"), text));
// The other prompts Claude reads are rendered, so one mount on the document covers each draw.
mountPathTarget(document, (text, box) => { if (box.isConnected) insertAtCaret(box, text); },
  "#bl-new, [data-bl-box], #cv-msg, [data-coown], #issue-form textarea[name=prompt]");
window.addEventListener("focus", focusSession);
for (const type of ["dragover", "drop"]) window.addEventListener(type, refuseStrayFile);
