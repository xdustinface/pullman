"use strict";

// ---------------------------------------------------------------------------
// Boot
// ---------------------------------------------------------------------------
// The view restore waits for the first snapshot either way: opening a pull
// request or the runner needs the state those views render from.
//
// The fixture honours the hash too, so `?fixture=1#pr=2844` renders that pull
// request's own view. Without it the fixture could only ever show the deck, and
// the views layered above it — the one place a conflict, a verdict or a session
// is read in full — had no way to be looked at without a live board in exactly
// the right state.
//
// The fixture's data is a script of its own, fetched only in fixture mode.
if (FIXTURE) {
  const fixture = document.createElement("script");
  fixture.src = "js/fixture.js";
  fixture.addEventListener("load", () => {
    FIXTURE_STATE = makeFixture(SCENARIO === "calm");
    // Ages are frozen against the fixture's own clock so two screenshots of the
    // same theme are comparable.
    FETCHED_AT = Date.now() / 1000;
    poll().then(bootViews);
  });
  fixture.addEventListener("error", () => showBootError("the fixture script did not load"));
  document.head.append(fixture);
} else {
  poll().then(bootViews);
  setInterval(poll, 2000);
}
setInterval(tickAges, 1000);
// Devices are read only on a board whose config runs apps, which the first
// snapshot says, so a board without `[appruns]` never asks for them. The demo
// has no server to ask, so it brings its own.
function bootViews() {
  if (FIXTURE && feature("appruns")) DEVICES = FIXTURE_STATE.devices;
  restoreView();
  if (!FIXTURE && feature("appruns")) fetchDevices();
}
// While the runner is open its devices are read again every few seconds, so a
// phone that drops off is warned about before a run is sent to it.
const DEVICE_REFRESH_MS = 10000;
setInterval(() => { if (!FIXTURE && feature("appruns") && !el("runner").hidden) fetchDevices(true); }, DEVICE_REFRESH_MS);
// The prompt box takes files too: dropping or pasting one writes the path it
// lives at into the prompt, so a screenshot can be part of the work described
// without saving it somewhere by hand first. Mounted once, because the box is
// in the page's own markup rather than rendered into it.
mountPathTarget(el("todo-prompt"), text => insertAtCaret(el("todo-prompt"), text));
