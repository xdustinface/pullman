// Older hosted pages only tell the shell about a choice after startup.
// Number the click before the page can merge it with an earlier request.
document.addEventListener("DOMContentLoaded", () => {
  if (typeof repoPageReady === "function" || typeof whenRunning !== "function"
      || typeof returnToBoard !== "function" || typeof shellWindows !== "function"
      || typeof openRepo !== "function" || typeof popOut !== "function") return;
  const shell = shellWindows();
  if (!shell) return;

  const back = returnToBoard, pop = popOut;
  returnToBoard = () => {
    // A pinned window cancels only its own pick, never one made in another window.
    if (!PINNED) shell.invoke("select_repo").catch(() => {});
    else if (OPENING_REPO) {
      const { name, ticket } = OPENING_REPO;
      ticket.then(selection => shell.invoke("select_repo", { cancel: name, selection })).catch(() => {});
    }
    if (!STATE || !shownHash()) navigate("", []);
    back();
  };
  const starting = new Set();
  popOut = (name, hash = "") => {
    // The old page calls again once the repo runs. A pick still pending then is newer, so it is kept.
    if (starting.has(name) && !POPPING.has(name)) {
      shell.invoke("pop_out", { name, hash, keepPick: true }).then(readShellPopped, () => {}).then(drawSysbar);
      return;
    }
    // Stop a matching switch in any window before the old page starts the repo.
    shell.invoke("select_repo", { cancel: name }).catch(() => {});
    const started = pop(name, hash);
    if (!started) return;
    starting.add(name);
    return started.finally(() => starting.delete(name));
  };
  openRepo = async (name, hash = "") => {
    if (OPENING_REPO?.name === name) hash = hash || OPENING_REPO.hash;
    cancelRepoSwitch();
    if (!PINNED && POPPING.has(name)) {
      shell.invoke("select_repo").catch(() => {});
      popOut(name, hash);
      return;
    }
    const choice = { name, hash };
    OPENING_REPO = choice;
    try {
      choice.ticket = shell.invoke("select_repo", { name });
      const board = HOST_BOARDS.find(b => b.name === name);
      if (board && !board.running && !PINNED && !poppedRepos().has(name)) {
        const box = el("switching");
        drawLaunch(box, repoSlug(board) || name);
        box.hidden = false;
      }
      const selection = await choice.ticket;
      if (OPENING_REPO !== choice) return;
      if (board && !board.running && !await whenRunning(name, () => {})) return;
      if (OPENING_REPO !== choice) return;
      const command = !PINNED && poppedRepos().has(name) ? "pop_out" : "show_repo";
      await shell.invoke(command, { name, hash: choice.hash, selection });
    } catch (err) {
      if (OPENING_REPO === choice) toast(`${name} could not be opened: ${err}`, null, true);
    } finally {
      if (OPENING_REPO === choice) cancelRepoSwitch();
    }
  };

  // Old boot calls restoreView after the first poll, even if that poll failed.
  // Wait for the first successful render as well, respecting later navigation.
  const restore = restoreView, draw = render;
  let restoreAt = BOARD_OPEN, waiting = false, restored = false;
  window.requestRepoView = hash => {
    if (restored) openViewForHash(hash);
    else {
      navigate(hash);
      restoreAt = BOARD_OPEN;
    }
  };
  restoreView = () => {
    if (!STATE) { waiting = true; return; }
    waiting = false;
    restored = true;
    if (BOARD_OPEN === restoreAt) restore();
  };
  render = (...args) => {
    const drawn = draw(...args);
    if (drawn && waiting) restoreView();
    return drawn;
  };
});
