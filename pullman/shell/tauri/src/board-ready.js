// Whether the board is drawn, the host's reason when it answered with an error, or null
// before the document arrives.
(() => {
  const boot = document.getElementById("boot");
  if (boot) return typeof repoPageReady === "function" ? repoPageReady() : boot.hidden;
  if (document.readyState !== "complete" || !location.pathname.startsWith("/b/")) return null;
  const text = (document.querySelector(".hostpage p") || document.body).textContent.trim();
  let why = text;
  try { why = String(JSON.parse(text).error || text); } catch { /* not JSON */ }
  return why.slice(0, 300) || "the board page is empty";
})()
