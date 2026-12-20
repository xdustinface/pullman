// Older hosted boards call whenRunning before telling the shell which tab
// was picked. Reserve that choice now, as updated pages do in openRepo.
document.addEventListener("DOMContentLoaded", () => {
  if (typeof repoPageReady === "function" || typeof whenRunning !== "function"
      || typeof returnToBoard !== "function" || typeof shellWindows !== "function") return;
  const shell = shellWindows();
  if (!shell) return;

  const back = returnToBoard, start = whenRunning;
  returnToBoard = () => {
    shell.invoke("select_repo").catch(() => {});
    back();
  };
  whenRunning = async (name, then) => {
    const choice = typeof OPENING_REPO === "object" && OPENING_REPO;
    // A pop-out has its own callback, independent of the main window.
    if (!choice || choice.name !== name) return start(name, then);
    const ticket = shell.invoke("select_repo", { name }).catch(() => null);
    const ran = await start(name, () => {});
    const selection = await ticket;
    if (ran && selection !== null && OPENING_REPO === choice) {
      const command = !PINNED && poppedRepos().has(name) ? "pop_out" : "show_repo";
      await shell.invoke(command, { name, hash: choice.hash, selection }).catch(() => {});
    }
    return ran;
  };
});
