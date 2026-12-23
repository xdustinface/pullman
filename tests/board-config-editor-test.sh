#!/usr/bin/env bash
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "$0")/lib.sh"

if PYTHONPATH="$BOARD" python3 - <<'PY'
import os
from pathlib import Path
import tempfile
import tomllib

from pullman import config, config_editor as editor

root = Path(tempfile.mkdtemp()) / "rocket"
root.mkdir()
os.chdir(root)
project = root / ".pullman.toml"
project.write_bytes(b'''name = "orbit"
# Keep this
[github]
repo = "org/rocket"
trunk = "main"  # keep this too
required_checks = ["test, linux"]
[work]
prefix = "check #1 "
[coordinator]
every_minutes = 30
[appruns.lanes.ios]
platform = "ios"
[[providers]]
name = "hidden"
enabled = false
command = ["private"]
'''.replace(b'\n',b'\r\n'))
board = config.load(str(project))
def read():
    return editor.edit(board, {"action":"read"})
def request(scope, changes):
    return {"action":"review","scope":scope,"changes":changes,"revision":read()["revision"]}
def apply(body):
    preview = editor.edit(board, body)
    assert preview["diff"] and preview["confirmation"]
    return editor.edit(board, dict(body, action="save", confirmation=preview["confirmation"]))
def refused(body):
    try:
        editor.edit(board, body)
    except (config.ConfigError, ValueError):
        return
    raise AssertionError(body)

original = project.read_bytes()
assert "command" not in str(read())
assert read()["fields"]["appruns.lanes.ios.preferred"]["private"]
assert "appruns.lanes.android.preferred" not in read()["fields"]
assert not {"gate.run", "gate.labels"} & read()["fields"].keys()
body = request("project", {"github.trunk":"next", "work.prefix":'a # "q" '})
review = editor.edit(board, body)
assert project.read_bytes()==original
refused(dict(body,action="save"))
refused(dict(body,action="save",changes={"github.trunk":"other"},confirmation=review["confirmation"]))
apply(body)
assert b'trunk = "next"  # keep this too\r\n' in project.read_bytes()
assert b'command = ["private"]\r\n' in project.read_bytes()
assert config.load(str(project)).work.prefix=='a # "q" '
refused(body)
print("checked preview, changed drafts, concurrent edits, CRLF and preservation")
original = project.read_bytes()
apply(request("personal", {"github.trunk":"mine","coordinator.every_minutes":10,
                           "appruns.lanes.ios.preferred":"Tablet"}))
assert config.load(str(project)).appruns.lanes[0].preferred == "Tablet"
personal = config.machine_path().parent / "orbit.toml"
assert project.read_bytes()==original and personal.is_file()
assert config.load(str(project)).trunk=="mine"
assert personal.stat().st_mode & 0o077 == 0
apply(request("personal", {"github.trunk":None}))
assert config.load(str(project)).trunk=="next"
assert config.load(str(project)).coordinator.every_minutes==10
for key, value in (("github.verdict","artifacts"),("github.limit",False),
                   ("github.repo","invalid"),("coordinator.merge",True),("claude.model","opus"),
                   ("coordinator.every_minutes",20),("theme.accent_day","#ffffff"),("name","nope")):
    refused(request("project",{key:value}))
refused(request("personal",{"coordinator.every_minutes":200}))
assert project.read_bytes()==original
print("checked local overrides, resets, scopes and merged validation")
body = request("project",{"github.trunk":"new"})
personal.write_text(personal.read_text()+"# external\n")
refused(body)
valid = personal.read_text()
personal.write_text("[github\n")
try:
    read()
except config.ConfigError as exc:
    assert str(exc).startswith(f"{personal}: "), exc
else:
    raise AssertionError("invalid TOML was read")
personal.write_text(valid)
project.unlink()
standalone = personal.with_name("rocket.toml")
standalone.write_text('[github]\nrepo="org/rocket"\n')
board = config.load(cwd=root)
assert not read()["paths"].get("project")
refused(request("project",{"github.trunk":"no"}))
apply(request("personal",{"github.trunk":"local"}))
assert not project.exists() and config.load(cwd=root).trunk=="local"
pool = '[[pools]]\nkind = "slots"\nname = "build"\ndir = "s"\ntotal = 2\n'
standalone.write_text(standalone.read_text() + pool + "enabled = false\n" + pool)
apply(request("personal",{"github.trunk":"kept"}))
assert [p.name for p in config.load(cwd=root).pools] == ["build"]
print("checked personal-only checkout")
project.write_text('name = "split"\n[github]\nrepo = "org/rocket"\n[appruns]\nttl = 9\n')
personal.with_name("split.toml").write_text('[appruns.lanes.web]\n[gate]\nlabels = ["lint"]\n')
board = config.load(str(project))
apply(request("project",{"github.trunk":"next"}))
assert config.load(str(project)).trunk=="next"
project.write_text('name = "split"\n[github]\nrepo = "org/rocket"\n')
board = config.load(str(project))
verdict = {"github.verdict":"artifacts"}
assert editor.edit(board, request("personal",verdict))["diff"]
refused(request("project",verdict))
print("checked a project file completed by the personal one")
project.write_text('''name = "split"
[github]
repo = "org/rocket"
[[github.steps]]
name = "Lint"
check = "lint"
buttons = ["ship"]
[[actions.buttons]]
id = "ship"
label = "Ship"
run = "ship {pr}"
''')
own = '[[actions.buttons]]\nid = "mine"\nlabel = "Mine"\ncommand = "/mine"\n'
personal.with_name("split.toml").write_text(own)
board = config.load(str(project))
apply(request("personal",{"github.trunk":"next"}))
assert personal.with_name("split.toml").read_text().startswith(own)
assert [b.id for b in config.load(str(project)).actions.buttons] == ["ship", "mine"]
print("checked lists of tables both files add to")
linked = personal.with_name("split.toml")
target = root / "dotfiles.toml"
target.write_text('[github]\ntrunk = "mine"\n')
linked.unlink()
linked.symlink_to(target)
original = target.read_bytes()
assert read()["personal"] == {"github.trunk":"mine"}
apply(request("project",{"github.stale_days":7}))
assert b"stale_days = 7" in project.read_bytes()
refused(request("personal",{"github.trunk":"other"}))
assert linked.is_symlink() and target.read_bytes()==original
linked.unlink()
linked.symlink_to(project)
try:
    read()
except ValueError as exc:
    assert "same file" in str(exc), exc
else:
    raise AssertionError("one file was read as both layers")
print("checked a symlinked personal file")
multi = b'[github]\nrepo = "org/repo"\nrequired_checks = [\n"lint", # keep\n]\n'
try:
    editor.patch(multi, {"github.required_checks":["new"]})
except ValueError:
    pass
else:
    raise AssertionError("multi-line comment would be lost")
plain = multi.replace(b"# keep",b"")
assert b'required_checks = ["new"]' in editor.patch(plain, {"github.required_checks":["new"]})
assert tomllib.loads(editor.patch(multi,{"github.limit":5}).decode())["github"]["limit"]==5
PY
then pass "configuration changes stay in the selected layer and require an exact preview"
else fail "configuration editor"; fi

if page_js - <<'JS'
(async () => {
  STATE = makeFixture(false);
  STATE.settings.configuration = Object.keys(FIXTURE_FIELDS);
  const view = { ...FIXTURE_CONFIG, revision: "original",
    project: { ...FIXTURE_CONFIG.project, "actions.preset": "pullman" } };
  let current = view;
  const requests = [];
  fetch = async (url, opts) => {
    const body = JSON.parse(opts.body);
    requests.push(body);
    if (!url.endsWith("/api/configuration")) throw Error(url);
    const answer = body.action === "review" ? {ok:true, diff:["+trunk = \"<mine>\""], confirmation:"reviewed"}
      : body.action === "save" ? {...view, personal:body.changes, revision:"new"} : current;
    return {ok:true,json:async () => answer};
  };
  function check(value, message) { if (!value) throw Error(message); }
  // The page's click listener checks its target with `instanceof Element`.
  globalThis.Element = document.createElement("button").constructor;
  const fileClick = document.listeners.click.find(fn => String(fn).includes("[data-file-action]"));
  function press(fileAction, field = "") {
    const target = Object.assign(document.createElement("button"), { dataset: { fileAction, field } });
    target.closest = selector => selector === "[data-file-action]" ? target : null;
    fileClick({ target });
  }
  function type(fileKey, scope, value) {
    const target = Object.assign(document.createElement("input"), { dataset: { fileKey, scope }, value });
    for (const listener of document.listeners.input) listener({ target });
  }
  const pane = () => el("settings-pane").innerHTML;
  el("settings").hidden = true;
  openSettings("general");
  await new Promise(resolve => setTimeout(resolve, 0));
  check(FILE_EDIT.view, FILE_EDIT.error || "read");
  // A list box holds its saved value, and a plain `textarea` selector would find it.
  const find = document.querySelectorAll;
  document.querySelectorAll = wanted => (!wanted.split(", ").includes("textarea") ? [] : [{ value: "test", querySelector: () => null,
    getClientRects: () => [1], matches: () => false, closest: () => null }]);
  check(!isWriting(), "an untouched list on screen holds no reload");
  document.querySelectorAll = find;
  type("github.trunk", "project", "next");
  LAST_TYPED = -Infinity;
  check(el("file-footer").innerHTML.includes("1 pending"), "pending edit");
  el("settings").hidden = true;
  check(isWriting(), "a pending edit holds the reload with Settings closed");
  el("settings").hidden = false;
  el("settings-pane").innerHTML = "";
  press("discard", "project");
  check(pane().includes('value="main"') && !pane().includes("1 pending"), "discard redraws the saved value");
  check(!isWriting(), "discarded edits hold no reload");
  type("actions.preset", "project", "");
  const preset = fileRow("actions.preset");
  check(fileFooter().includes("1 pending") && preset.includes("No preset")
    && !preset.includes(" selected") && !preset.includes(" disabled"), "no preset stays chosen and editable");
  type("actions.preset", "project", "pullman");
  check(!fileFooter().includes("pending"), "the old preset can be picked again");
  type("github.required_checks", "project", " build \n\n lint ");
  type("github.trunk", "project", " next ");
  type("work.prefix", "project", "/pr ");
  await fileRequest("review", "project");
  check(JSON.stringify(requests.at(-1).changes) === JSON.stringify({
    "github.required_checks": ["build", "lint"], "github.trunk": "next", "work.prefix": "/pr " }), "trimmed names");
  press("cancel");
  press("discard", "project");
  el("settings-search").value = "github.trunk";
  renderSettings();
  check(el("settings-nav").innerHTML.includes('data-section="general"'), "search by TOML key");
  check(fileRow("github.trunk").includes("Override for me only"), "visible override");
  check(!fileRow("coordinator.every_minutes").includes("Edit project"), "personal timing");
  press("personal", "github.trunk");
  type("github.trunk", "personal", "main");
  await fileRequest("review", "personal");
  check(requests.at(-1).changes["github.trunk"] === "main", "an override can keep the project value");
  press("cancel");
  press("project", "github.trunk");
  check(!fileFooter().includes("pending"), "switching back leaves nothing pending");
  press("personal", "appruns.runner");
  check(!fileFooter().includes("pending"), "an empty value the server refuses is not drafted");
  for (const [key, empty] of [["github.trunk_patterns", []], ["work.prefix", ""]]) {
    press("personal", key);
    check(fileFooter().includes("1 pending"), `an override starts from an empty ${key}`);
    type(key, "personal", "");
    check(fileFooter().includes("1 pending"), `an override can keep an empty ${key}`);
    await fileRequest("review", "personal");
    check(JSON.stringify(requests.at(-1).changes) === JSON.stringify({ [key]: empty }), `an empty ${key} is sent`);
    press("cancel");
    press("project", key);
    check(!fileFooter().includes("pending"), `switching ${key} back leaves nothing pending`);
  }
  press("personal", "github.trunk");
  press("discard", "personal");
  check(fileRow("github.trunk").includes("Override for me only"), "discard returns to the project value");
  press("personal", "github.trunk");
  type("github.trunk", "personal", "<mine>");
  await fileRequest("review","personal");
  check(fileFooter().includes("&lt;mine&gt;") && !fileFooter().includes("<mine>"), "escaped preview");
  await fileRequest("save");
  const saved = requests.at(-1);
  check(saved.scope === "personal" && saved.confirmation === "reviewed" && saved.revision === "original", "reviewed save");
  check(saved.changes["github.trunk"] === "<mine>" && !Object.keys(FILE_EDIT.drafts.personal).length, "draft saved");
  check(fileRow("github.trunk").includes("Remove my override"), "restore project value");
  press("remove", "github.trunk");
  check(pane().includes("Undo reset") && pane().includes('value="main"'), "a removal shows the project value");
  press("undo", "github.trunk");
  check(pane().includes("Remove my override") && pane().includes('value="&lt;mine&gt;"'), "undo restores the override");
  current = { ...view, project: {}, personal: { "github.trunk": "mine" }, paths: { personal: "/home/me/rocket.toml" } };
  press("reload");
  await new Promise(resolve => setTimeout(resolve, 0));
  check(pane().includes('value="mine"') && pane().includes("Use default")
    && !pane().includes("Edit project") && !pane().includes("Override for me only"), "personal-only board");
  el("settings-search").value = "";
  renderSettings();
  check(el("settings-nav").innerHTML.includes('data-section="resources"'), "process alerts without a host");
  HOST_MACHINE = { panels: {}, lanes: {} };
  renderSettings();
  check(!el("settings-nav").innerHTML.includes('data-section="resources"'), "process alerts left to the host");
  console.log("checked configuration view, search, typed draft, preview and save");
})()
JS
then pass "configuration form shows the right destinations and sends a reviewed change"
else fail "configuration form"; fi
finish
