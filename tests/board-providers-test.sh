#!/usr/bin/env bash
# Every `[[providers]]` entry is drawn by one generic renderer from the panel
# shape its command prints (providers/exec_provider.py): a title, a status, a
# summary, rows and a link. Tests the shape the board accepts, how the page draws
# it, that a board without providers draws none, and that the owner's dev lane
# reads as it did through the same path.
#
# Every command is a stub run in a throwaway directory. Nothing starts a server.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WORK=$(mktemp -d)
mkdir -p "$WORK/repo/scripts"
OUT=""
expect() {
	if printf '%s\n' "$OUT" | contains -xF -- "$1"; then pass "$2"; else fail "$2 (wanted '$1' in: $(printf '%s' "$OUT" | tr '\n' '|'))"; fi
}

py() {
	PYTHONPATH="$BOARD" python3 - "$WORK" "$FIXTURES" 2>&1 <<PY
import json, os, pathlib, sys
import config, features, state
from providers import exec_provider
work = pathlib.Path(sys.argv[1])
fixtures = pathlib.Path(sys.argv[2])
state.adopt(work / "state")
def shape(payload):
    try:
        return exec_provider.view(payload)
    except ValueError as exc:
        return "refused: " + str(exc)
$1
PY
}

section "the provider panel shape"

OUT=$(py '
full = {"title": "Nightly", "status": "red", "tone": "bad", "summary": "Running the suite.",
        "rows": [{"label": "unit", "value": "green", "tone": "ok", "detail": "at 1a2b", "at": 1764000000},
                 {"detail": "Nothing else is open."}],
        "link": {"url": "https://ci.example.com/run/42", "label": "Open the run"}}
print("full", json.dumps(shape(full), sort_keys=True))
print("empty", json.dumps(shape({}), sort_keys=True))
print("bare link", shape({"link": {"url": "http://ci.example.com/x"}})["link"])
for name, payload in (
    ("list", []),
    ("rows", {"rows": {}}),
    ("many", {"rows": [{"label": "x"}] * 51}),
    ("tone", {"tone": "red"}),
    ("row tone", {"rows": [{"label": "x", "tone": "green"}]}),
    ("empty row", {"rows": [{"tone": "ok"}]}),
    ("row type", {"rows": ["x"]}),
    ("at", {"rows": [{"label": "x", "at": "yesterday"}]}),
    ("at bool", {"rows": [{"label": "x", "at": True}]}),
    ("status", {"status": 3}),
    ("script", {"link": {"url": "javascript:alert(1)"}}),
    ("link", {"link": "https://ci.example.com"}),
):
    print(name, shape(payload))
')
expect 'full {"link": {"label": "Open the run", "url": "https://ci.example.com/run/42"}, "rows": [{"at": 1764000000, "detail": "at 1a2b", "label": "unit", "tone": "ok", "value": "green"}, {"at": null, "detail": "Nothing else is open.", "label": null, "tone": null, "value": null}], "status": "red", "summary": "Running the suite.", "title": "Nightly", "tone": "bad"}' \
	"a full answer is read key for key"
expect 'empty {"link": null, "rows": [], "status": null, "summary": null, "title": null, "tone": null}' \
	"every key is optional"
expect "bare link {'url': 'http://ci.example.com/x', 'label': 'http://ci.example.com/x'}" "a link with no label is labelled by its address"
expect "list refused: the answer must be a JSON object" "an answer that is not an object is refused"
expect "rows refused: rows must be a list" "rows that are not a list are refused"
expect "many refused: rows holds 51, more than 50" "and so are more rows than a panel holds"
expect "tone refused: the answer tone must be one of ok, warn, bad" "a tone outside ok, warn and bad is refused"
expect "row tone refused: row #1 tone must be one of ok, warn, bad" "on a row too"
expect "empty row refused: row #1 needs a label, value or detail" "a row with nothing to show is refused"
expect "row type refused: row #1 must be an object" "a row that is not an object is refused"
expect "at refused: row #1 at must be a number of seconds" "an age that is not a number is refused"
expect "at bool refused: row #1 at must be a number of seconds" "and true is not a number of seconds"
expect "status refused: the answer status must be a string" "a status that is not a string is refused"
expect "script refused: link url must be an http or https address" "a link that is not http or https is refused"
expect "link refused: link must be an object with a url" "a link that is not an object is refused"

cat >"$WORK/repo/scripts/good.sh" <<'EOF'
#!/usr/bin/env bash
echo '{"status": "ok", "rows": [{"label": "disk", "value": "41 GB"}]}'
EOF
cat >"$WORK/repo/scripts/odd.sh" <<'EOF'
#!/usr/bin/env bash
echo '{"rows": "none"}'
EOF
cat >"$WORK/repo/scripts/text.sh" <<'EOF'
#!/usr/bin/env bash
echo 'all good'
EOF
OUT=$(py '
from config import ExecProviderConfig
for name in ("good", "odd", "text"):
    provider = exec_provider.ExecProvider(ExecProviderConfig(name=name, command=("bash", str(work / "repo" / "scripts" / f"{name}.sh"))))
    try:
        print(name, provider.read()["view"]["rows"])
    except RuntimeError as exc:
        print(name, "error:", str(exc).split(":")[0])
')
expect "good [{'label': 'disk', 'value': '41 GB', 'detail': None, 'tone': None, 'at': None}]" "a command printing the shape becomes a panel"
expect "odd error: the command's JSON is not a provider panel" "one printing other JSON is a panel naming the fault"
expect "text error: the command did not print JSON" "and one printing no JSON says so"

section "the page draws every provider the same way"

if have node "the page's JS cannot be driven"; then
	OUT=$(page_js - 2>&1 <<'JS'
FETCHED_AT = Date.now() / 1000;
STATE = { now: 1764003600, panels: {
  "exec:nightly": { name: "exec:nightly", title: "Nightly", present: true, ts: 1764003590, ttl: 60, data: { view: {
    title: null, status: "red", tone: "bad", summary: "Running the browser suite.",
    rows: [{ label: "unit", value: "green", tone: "ok", detail: "at 1a2b", at: 1764000000 },
           { label: null, value: null, tone: null, detail: "<b>not markup</b>", at: null }],
    link: { url: "https://ci.example.com/run/42", label: "Open the run" } } } },
  "exec:disk": { name: "exec:disk", title: "Disk", present: true, ts: 1764003590, ttl: 60,
    data: { view: { title: "Disk headroom", status: null, tone: null, summary: null, rows: [], link: null } } },
  "exec:broken": { name: "exec:broken", title: "Broken", present: true, ts: null, ttl: 60,
    error: "the command did not print JSON", data: null },
} };
const html = providerPanels();
const has = (text, what) => console.log((html.includes(text) ? "yes " : "no  ") + what);
has("Nightly <span class=\"chip bad\">red</span>", "the title carries the status chip in its tone");
has("Running the browser suite.", "the summary is a line under it");
has("<b>unit</b> <span class=\"chip ok\">green</span> at 1a2b · 1h 00m ago", "a row reads label, value chip, detail and age");
has("&lt;b&gt;not markup&lt;/b&gt;", "a row's text is escaped");
has("href=\"https://ci.example.com/run/42\"", "the link points where the answer said");
has("Disk headroom", "a second provider is drawn too, under the title its answer gave");
has("Broken", "a provider whose command failed is still drawn");
has("the command did not print JSON", "with the reason");
console.log("order", html.indexOf("Nightly") < html.indexOf("Disk headroom") && html.indexOf("Disk headroom") < html.indexOf("Broken"));
STATE = { now: 1764003600, panels: {} };
console.log("none", JSON.stringify(providerPanels()));
JS
)
	for line in "the title carries the status chip in its tone" "the summary is a line under it" \
		"a row reads label, value chip, detail and age" "a row's text is escaped" \
		"the link points where the answer said" "a second provider is drawn too, under the title its answer gave" \
		"a provider whose command failed is still drawn" "with the reason"; do
		expect "yes $line" "$line"
	done
	expect "order true" "providers are drawn in the order the board sent them"
	expect 'none ""' "a board with no providers draws nothing for them"
fi
grep -qF 'panel("exec:dev-lane")' "$PAGE_SRC" &&
	fail "the page still draws one provider by its name" ||
	pass "no provider is drawn by its name"

section "the owner's dev lane reads as it did, through the generic path"

cat >"$WORK/repo/scripts/dev-lane.sh" <<'EOF'
#!/usr/bin/env bash
cat "$DEV_LANE_STATUS"
EOF
cat >"$WORK/running.json" <<'EOF'
{"running": {"pid": 1, "since": 1764000000, "half": "ios", "sha": "1234567890abcdef", "doing": "running the ios checks"},
 "halves": {"ios": {"last": {"verdict": "green", "sha": "abcdef0123456789", "ts": 1763990000, "detail": ""}},
            "android": {"last": {"verdict": "red", "sha": "abcdef0123456789", "ts": 1763990000, "detail": "unit tests failed"}},
            "desktop": {"last": null}},
 "claims": [{"id": "android-unit", "status": "confirmed", "half": "android", "note": "a flaky clock"},
            {"id": "ios-ui", "status": "fixed", "half": "ios"}]}
EOF
cat >"$WORK/idle.json" <<'EOF'
{"running": null, "halves": {"ios": {"last": null}}, "claims": []}
EOF
for state in running idle; do
	OUT=$(cd "$WORK/repo" && DEV_LANE_STATUS="$WORK/$state.json" py '
from providers.exec_provider import ExecProvider
owner = config.load(str(fixtures / "owner-board.toml"), cwd=work / "repo")
(provider,) = owner.providers
print("name", provider.name, provider.title)
print(json.dumps(ExecProvider(provider).read()["view"], sort_keys=True))
')
	printf '%s\n' "$OUT" | grep -v '^name' >"$WORK/$state.view"
	if [ "$state" = running ]; then
		expect "name dev-lane Dev lane" "the owner's provider keeps its name and title"
	fi
done
OUT=$(py '
running = json.load(open(work / "running.view"))
print("summary", running["summary"].split(" for ")[0])
for row in running["rows"]:
    print("row", row["label"], row["value"], row["tone"], row["detail"], row["at"])
idle = json.load(open(work / "idle.view"))
print("idle", idle["summary"], [(r["label"], r["value"], r["detail"]) for r in idle["rows"]])
')
expect "summary Running running the ios checks at 1234567890" "a running lane says what it is doing and at which commit"
expect "row ios green ok at abcdef0123 1763990000" "a green half reads green, at its commit, with its age"
expect "row android red bad at abcdef0123 · unit tests failed 1763990000" "a red half reads red with its detail"
expect "row desktop never run None None None" "a half that never ran says so"
expect "row None dev-red confirmed bad android-unit (android) · a flaky clock None" \
	"an open dev-red claim is listed with its half and note, and a fixed one is not"
expect "idle Idle until the next 05:00 pass. [('ios', 'never run', None), (None, None, 'No dev-red claim is open.')]" \
	"an idle lane with no claims says both"

rm -rf "$WORK"
finish
