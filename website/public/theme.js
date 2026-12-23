"use strict";

// The domain also answers without encryption.
if (location.origin === "http://pullman.dustinface.me") location.protocol = "https:";

// Loaded without `defer`, so the page never paints in the wrong theme first.
const systemNight = matchMedia("(prefers-color-scheme: dark)");

function savedTheme() {
  try {
    return localStorage.getItem("pullman.site.theme");
  } catch {
    return null; // Storage can be blocked.
  }
}

function setTheme(theme) {
  document.documentElement.dataset.theme = theme;
  dispatchEvent(new Event("themechange"));
}

const followSystem = () => setTheme(savedTheme() || (systemNight.matches ? "night" : "day"));
systemNight.addEventListener("change", followSystem);
followSystem();
