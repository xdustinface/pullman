// Drives the page's `accountRenewal()` / `accountView()` / `codexRow()`, loaded by
// load-page.js.
//
// An account shows its next billing day, says when its plan is no longer paid
// (never for a profile not yet read), and asks for a login once it stops working.
// Codex's usage is drawn as a row that picks nothing.
let fails = 0;
function check(name, got, want) {
  if (got === want) { console.log("  ok  " + name); return; }
  fails++;
  console.log("  FAIL " + name + " — got " + JSON.stringify(got) + ", want " + JSON.stringify(want));
}
const at = (y, m, d, h = 12) => new Date(y, m - 1, d, h).getTime() / 1000;
const day = d => (d ? `${d.getFullYear()}-${d.getMonth() + 1}-${d.getDate()}` : null);
const started = (y, m, d) => new Date(y, m - 1, d, 9).toISOString();

check("later this month when the day is still ahead",
  day(accountRenewal(started(2026, 5, 20), at(2026, 10, 14))), "2026-10-20");
check("next month once this month's day has passed",
  day(accountRenewal(started(2026, 9, 8), at(2026, 10, 14))), "2026-11-8");
check("a start on the 31st bills on the last day of a short month",
  day(accountRenewal(started(2026, 1, 31), at(2026, 2, 3))), "2026-2-28");
check("across the year end",
  day(accountRenewal(started(2025, 11, 7), at(2026, 12, 20))), "2027-1-7");
check("no start date, no renewal", accountRenewal(null, at(2026, 10, 14)), null);

const t = at(2026, 10, 14);
const base = { name: "one", logged_in: true, plan: "Max 20x", limits: null };
check("a paid plan shows its renewal day",
  accountView({ ...base, plan_type: "claude_max", subscribed_at: started(2026, 5, 20) }, t).renews, "20 Oct");
check("a paid plan is not ended",
  accountView({ ...base, plan_type: "claude_max", subscribed_at: started(2026, 5, 20) }, t).lapsed, false);
check("a plan that is no longer a paid one has ended",
  accountView({ ...base, plan: "", plan_type: "claude_free", subscribed_at: null }, t).lapsed, true);
check("an ended plan shows no renewal",
  accountView({ ...base, plan: "", plan_type: "claude_free", subscribed_at: started(2026, 5, 20) }, t).renews, "");
check("a profile never read is not called ended",
  accountView({ ...base, plan: "", plan_type: "" }, t).lapsed, false);
check("an account logged out is not called ended",
  accountView({ ...base, logged_in: false, plan_type: "claude_free" }, t).lapsed, false);

const limits = { updated_at: t, seven_day: { used_percentage: 20 } };
check("a saved login that stopped answering reads as needing a login, not as usable",
  accountView({ ...base, plan_type: "claude_max", limits, probe_failed_at: t - 60 }, t).kind, "dead");
check("and is never offered as the best next account",
  accountView({ ...base, plan_type: "claude_max", limits, probe_failed_at: t - 60 }, t).room, -1);
check("an account whose last check answered is usable",
  accountView({ ...base, plan_type: "claude_max", limits, probe_failed_at: null }, t).kind, "ok");
check("its room is what is left of its week",
  accountView({ ...base, plan_type: "claude_max", limits }, t).room, 80);
check("a used up week holds it",
  accountView({ ...base, plan_type: "claude_max",
    limits: { updated_at: t, seven_day: { used_percentage: 100, resets_at: t + 3600 } } }, t).blocked, true);
check("a five hour window in an old snapshot never holds it",
  accountView({ ...base, plan_type: "claude_max",
    limits: { ...limits, five_hour: { used_percentage: 100, resets_at: t + 3600 } } }, t).blocked, false);

const codex = (limits, extra = {}) => codexRow({ plan_type: "plus", checking: false, check_failed: null, limits, ...extra }, t);
const week = { updated_at: t, seven_day: { used_percentage: 63, resets_at: t + 86400 * 2 } };
check("Codex's weekly use is drawn with the account meter", codex(week).includes("<em>wk</em>") && codex(week).includes(">63%<"), true);
check("and the row picks nothing", /data-to|role="radio"/.test(codex(week)), false);
check("each window Codex reports gets a meter",
  (codex({ ...week, five_hour: { used_percentage: 5, resets_at: t + 600 } }).match(/class="m"/g) || []).length, 2);
check("a used up window says Codex is out until it resets",
  codex({ updated_at: t, seven_day: { used_percentage: 100, resets_at: t + 3600 } }).includes(`<span class="tag out">out</span>`), true);
check("a window whose reset has passed reads empty",
  codex({ updated_at: t - 7200, seven_day: { used_percentage: 100, resets_at: t - 60 } }).includes(">0%<"), true);
check("with nothing read yet the row offers a check",
  codex(null).includes(`No usage read yet`) && codex(null).includes(`data-act="refresh"`), true);
check("a failed live check is named on the row",
  codex(week, { check_failed: "Codex did not answer" }).includes("The last check failed: Codex did not answer"), true);
check("no Codex, no section", codexSection(null, t), "");

process.exit(fails ? 1 : 0);
