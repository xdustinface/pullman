// Drives the page's `accountRenewal()`, `accountView()` and `accountRow()`, loaded by load-page.js.
//
// An account shows a meter for every limit and its next billing day, and says what to do once
// its sign-in or its plan has ended.
let fails = 0;
function check(name, got, want) {
  if (got === want) { console.log("  ok  " + name); return; }
  fails++;
  console.log("  FAIL " + name + " — got " + JSON.stringify(got) + ", want " + JSON.stringify(want));
}
const at = (y, m, d, h = 12) => new Date(y, m - 1, d, h).getTime() / 1000;
const day = d => (d ? `${d.getFullYear()}-${d.getMonth() + 1}-${d.getDate()}` : null);

check("later this month when the day is still ahead", day(accountRenewal(at(2026, 5, 20, 9), at(2026, 10, 14))), "2026-10-20");
check("next month once this month's day has passed", day(accountRenewal(at(2026, 9, 8, 9), at(2026, 10, 14))), "2026-11-8");
check("a start on the 31st bills on the last day of a short month",
  day(accountRenewal(at(2026, 1, 31, 9), at(2026, 2, 3))), "2026-2-28");
check("across the year end", day(accountRenewal(at(2025, 11, 7, 9), at(2026, 12, 20))), "2027-1-7");
check("no start date, no renewal", accountRenewal(null, at(2026, 10, 14)), null);

const t = at(2026, 10, 14);
const limit = (label, pct, resets = null, model = null) => ({ id: label, label, used_percentage: pct, resets_at: resets, model });
const account = (extra, ...limits) => ({ id: "claude-1", email: "one@example.com", plan: "Max 20x", is_default: false,
  state: "ok", expires_at: null, subscribed_at: at(2026, 5, 20, 9), error: "",
  usage: { updated_at: t, limits, reset_credits: 0 }, ...extra });
const view = (extra, ...limits) => accountView(account(extra, ...limits), "claude", t);
const row = v => accountRow(v, t, false);

const full = view({}, limit("5 hours", 5, t + 600), limit("Weekly", 63, t + 86400 * 2), limit("Weekly, Fable", 91, null, "Fable"));
check("a paid plan shows its renewal day", full.renews, "20 Oct");
check("each limit gets a meter by its short name", full.limits.map(l => `${l.key} ${l.pct}`).join(), "5h 5,wk 63,Fable 91");
check("and all are drawn", (row(full).match(/class="m"/g) || []).length, 3);
check("its room is what is left of its fullest limit on every model", full.room, 37);
check("a model's own used up limit never holds the account",
  view({}, limit("Weekly", 10), limit("Weekly, Fable", 100, null, "Fable")).blocked, false);
const out = view({}, limit("5 hours", 100, t + 3600), limit("Weekly", 100, t + 7200));
check("a used up limit holds it until the last one resets", out.blocked && out.until, t + 7200);
check("but it can still be picked", row(out).includes("use anyway") && row(out).includes('data-to="claude-1"'), true);
const reset = view({}, limit("Weekly", 100, t - 60));
check("a limit whose reset has passed reads empty", reset.blocked || reset.limits[0].pct, 0);
check("old numbers are marked", view({ usage: { updated_at: t - 7200, limits: [limit("Weekly", 1)] } }).stale, true);

const gone = view({ state: "signed_out" }, limit("Weekly", 10));
check("a signed out account shows no old numbers", gone.limits.length, 0);
check("says how to sign in, and cannot be picked",
  row(gone).includes("pullman accounts login claude-1") && !row(gone).includes("data-to"), true);
const ended = view({ state: "no_plan", plan: "" });
check("an ended plan shows no renewal", ended.renews, "");
check("says so, and cannot be picked", row(ended).includes("no paid plan") && !row(ended).includes("data-to"), true);
const ending = view({ state: "expiring", expires_at: t + 86400 }, limit("Weekly", 10));
check("a sign-in that ends soon is named beside its limits, and it can be picked",
  row(ending).includes("Its sign-in ends Thu 12:00") && row(ending).includes("data-to") && row(ending).includes(">10%<"), true);
check("with nothing read the row offers a check",
  row(view({ usage: null, error: "Claude did not answer" })).includes('data-act="refresh"'), true);
check("and names what failed", row(view({ usage: null, error: "Claude did not answer" })).includes("The last check failed: Claude did not answer"), true);
check("an account not checked yet says that", row(view({ usage: null, state: "unchecked" })).includes("Not checked yet."), true);
check("the terminal's own login is named before its first check",
  accountView({ id: "claude", email: "", is_default: true, state: "unchecked" }, "claude", t).name, "Your terminal's login");
check("the account in use is marked and offers no switch to itself",
  /aria-checked="true"/.test(row({ ...full, active: true })) && !row({ ...full, active: true }).includes("data-to"), true);
check("unused limit resets are counted", row(view({ usage: { updated_at: t, limits: [], reset_credits: 2 } })).includes("2 unused limit resets."), true);
check("a name never reaches the page as markup", row(view({ email: "<b>@x.y" })).includes("<b>"), false);

process.exit(fails ? 1 : 0);
