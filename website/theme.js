"use strict";

// Loaded without `defer` so a saved theme applies before the first paint.
try {
  const saved = localStorage.getItem("pullman.site.theme");
  if (saved) document.documentElement.dataset.theme = saved;
} catch { /* Local files can have storage disabled. */ }
