// Sets which repos Needs you lists. A page whose scripts have not run yet
// reads the scope from its address when they do.
(scope => {
  if (typeof setNeedsScope === "function") { setNeedsScope(scope); return; }
  const url = new URL(location.href);
  if (scope === "all") url.searchParams.set("needs", scope); else url.searchParams.delete("needs");
  history.replaceState(history.state, "", url);
})
