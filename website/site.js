"use strict";

const root = document.documentElement;
const theme = document.querySelector("#theme");
const system = matchMedia("(prefers-color-scheme: dark)");
const isDark = () => root.dataset.theme ? root.dataset.theme === "night" : system.matches;
function labelTheme() {
  const dark = isDark();
  theme.setAttribute("aria-label", dark ? "Use light theme" : "Use dark theme");
  theme.querySelector("use").setAttribute("href", dark ? "#sun" : "#moon");
}
labelTheme();
system.addEventListener("change", labelTheme);
theme.addEventListener("click", () => {
  root.dataset.theme = isDark() ? "day" : "night";
  labelTheme();
  try {
    localStorage.setItem("pullman.site.theme", root.dataset.theme);
  } catch { /* Keep the selection for this page. */ }
});

const menu = document.querySelector("#menu");
function expand(open) {
  menu.setAttribute("aria-expanded", String(open));
  document.querySelector("header").classList.toggle("expanded", open);
  if (open) document.querySelector("#links a").focus();
}
menu.addEventListener("click", () => expand(menu.getAttribute("aria-expanded") !== "true"));
document.addEventListener("click", event => {
  if (!menu.contains(event.target) && menu.getAttribute("aria-expanded") === "true") expand(false);
});
document.addEventListener("keydown", event => {
  if (event.key === "Escape" && menu.getAttribute("aria-expanded") === "true") {
    expand(false);
    menu.focus();
  }
});

// Keep links local to the markup. GitHub only tells us whether each pair exists.
async function showDownloads(row) {
  try {
    const endpoint = "https://api.github.com/repos/xdustinface/pullman/releases/";
    const response = await fetch(endpoint + row.dataset.release, { credentials: "omit" });
    if (!response.ok) return;
    const { assets } = await response.json();
    const ready = new Set(assets.filter(asset => asset.state === "uploaded" && asset.size > 0)
      .map(asset => asset.name));
    if (![...row.querySelectorAll("a")].every(link => ready.has(link.pathname.split("/").pop()))) return;
    row.hidden = false;
    document.querySelector(".downloads p").hidden = false;
  } catch { /* Offline or rate limited. The releases page and source setup still work. */ }
}

if ("IntersectionObserver" in window) {
  const releases = new IntersectionObserver(entries => {
    if (!entries.some(entry => entry.isIntersecting)) return;
    releases.disconnect();
    document.querySelectorAll("[data-release]").forEach(showDownloads);
  }, { rootMargin: "300px" });
  releases.observe(document.querySelector("#install"));
}

function connectSwitch(selector, panels) {
  const buttons = document.querySelectorAll(selector + " button");
  const articles = document.querySelectorAll(panels);
  buttons.forEach((button, index) => {
    button.addEventListener("click", () => {
      buttons.forEach((item, i) => item.setAttribute("aria-pressed", String(i === index)));
      articles.forEach((article, i) => { article.hidden = i !== index; });
    });
  });
}
connectSwitch("#examples", ".sample article");
connectSwitch("#modes", ".setup article");

const feedback = document.querySelector("#feedback");
document.querySelector("#modes").addEventListener("click", () => { feedback.textContent = ""; });
document.querySelector(".copy").addEventListener("click", async () => {
  const code = document.querySelector(".setup article:not([hidden]) pre code");
  try {
    await navigator.clipboard.writeText(code.textContent);
    feedback.textContent = "Copied";
  } catch {
    window.getSelection().selectAllChildren(code);
    feedback.textContent = "Selected. Use your browser’s Copy command.";
  }
});

// Keep a single example visible beside the workflow on wide screens.
const steps = document.querySelectorAll(".walk details");
steps.forEach(step => {
  step.querySelector("summary").addEventListener("click", event => {
    if (step.open) event.preventDefault();
  });
  step.addEventListener("toggle", () => {
    if (!step.open) return;
    steps.forEach(other => { if (other !== step) other.open = false; });
    if (step.matches(":focus-within") && step.getBoundingClientRect().top < 72) {
      step.scrollIntoView({ block: "start" });
    }
  });
});

const video = document.querySelector("video");
const chapters = [...document.querySelectorAll(".chapters button")];
// Some static servers send the entire MP4 without supporting byte ranges.
// Chrome then reports a zero-length seekable range even after buffering it.
let bufferedTour;
let playRequest = 0;
async function playFrom(time) {
  const request = ++playRequest;
  const source = video.querySelector("source").src;
  if (time && source.startsWith("http") && !video.src &&
      (!video.seekable.length || video.seekable.end(0) < time)) {
    try {
      bufferedTour ??= fetch(source, { headers: { Range: "bytes=0-0" }, cache: "no-store" }).then(response => {
        if (!response.ok) throw new Error(response.statusText);
        return response.status === 206 ? null : response.blob();
      });
      const file = await bufferedTour;
      if (request !== playRequest) return;
      if (file) video.src = URL.createObjectURL(file);
    } catch {
      bufferedTour = null;
      if (request !== playRequest) return;
    }
  }
  video.currentTime = time;
  video.play().catch(() => { video.focus(); });
}
document.querySelector("#watch").addEventListener("click", () => playFrom(0));
chapters.forEach(button => {
  button.addEventListener("click", () => playFrom(Number(button.dataset.time)));
});
video.addEventListener("timeupdate", () => {
  const current = chapters.filter(item => Number(item.dataset.time) <= video.currentTime).pop();
  chapters.forEach(item => {
    if (item === current) item.setAttribute("aria-current", "true");
    else item.removeAttribute("aria-current");
  });
});
