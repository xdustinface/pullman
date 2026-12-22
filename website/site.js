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

// Steps between every repository, one repository and one pull request.
const stage = document.querySelector(".stage");
const levels = [...document.querySelectorAll("[data-level]")];
const caption = document.querySelector(".zoom .caption");
let shownRepo = "rocket";
function zoom(level, repo = shownRepo) {
  shownRepo = repo;
  stage.dataset.at = level;
  levels.forEach((button, i) => button.setAttribute("aria-pressed", String(i === level)));
  caption.textContent = levels[level].dataset.caption;
  document.querySelectorAll("[data-shows]").forEach(frame => { frame.hidden = frame.dataset.shows !== repo; });
  [...stage.children].forEach((layer, i) => { layer.inert = i !== level; });
  // A button that zooms sits in a layer that just turned inert, which would drop focus to the page.
  if (document.activeElement?.closest(".stage [inert]")) levels[level].focus();
}
// The single change on show belongs to acme/rocket, so stepping into it returns there.
levels.forEach((button, i) => button.addEventListener("click", () => zoom(i, i === 2 ? "rocket" : shownRepo)));
document.querySelectorAll(".board").forEach(board => {
  board.addEventListener("click", () => zoom(1, board.dataset.repo));
});
document.querySelector(".open").addEventListener("click", () => zoom(2, "rocket"));
zoom(0);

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
