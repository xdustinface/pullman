"use strict";

const $ = selector => document.querySelector(selector);

// Theme
const themeButton = $("#theme");
const isNight = () => document.documentElement.dataset.theme === "night";
const labelTheme = () => themeButton.setAttribute("aria-label", isNight() ? "Use the light theme" : "Use the dark theme");
addEventListener("themechange", labelTheme);
labelTheme();
themeButton.addEventListener("click", () => {
  setTheme(isNight() ? "day" : "night");
  try {
    localStorage.setItem("pullman.site.theme", document.documentElement.dataset.theme);
  } catch { /* The choice then lasts as long as the page. */ }
});

// The film, over the page so nobody loses their place in the dive
const cinema = $("#cinema");
const film = cinema.querySelector("video");
$("#watch").addEventListener("click", event => {
  event.preventDefault();
  cinema.showModal();
  $("#film video").pause();
  film.play().catch(() => {}); // The player has its own button.
});
cinema.addEventListener("click", event => { if (event.target === cinema) cinema.close(); });
cinema.addEventListener("close", () => film.pause());

// GitHub's tabs
const tabs = [...document.querySelectorAll("#hub [role=tab]")];
function openTab(tab) {
  tabs.forEach(other => {
    const chosen = other === tab;
    other.setAttribute("aria-selected", chosen);
    other.tabIndex = chosen ? 0 : -1;
    document.getElementById(other.getAttribute("aria-controls")).hidden = !chosen;
  });
  tab.scrollIntoView({ block: "nearest", inline: "center" });
}
tabs.forEach((tab, i) => {
  tab.addEventListener("click", () => openTab(tab));
  tab.addEventListener("keydown", event => {
    const next = { ArrowDown: i + 1, ArrowRight: i + 1, ArrowUp: i - 1, ArrowLeft: i - 1, Home: 0, End: -1 }[event.key];
    if (next === undefined) return;
    event.preventDefault();
    const target = tabs.at(next % tabs.length);
    openTab(target);
    target.focus();
  });
});

// The window that closes, and the sessions that keep running
const RUNNING = [
  { agent: "claude", task: "Fix slow search on large accounts", seconds: 760,
    steps: ["Running the tests", "Tests passed", "Pushing to #417", "Watching the checks", "Checks passed"] },
  { agent: "codex", task: "Say why an instance is not ready", seconds: 312,
    steps: ["Reading src/api/health.rs", "Editing src/api/health.rs", "Running cargo test", "Tests passed", "Opening a pull request"] },
  { agent: "claude", task: "Invoice export: write the CSV rows", seconds: 1490,
    steps: ["Writing the rows", "Checking the totals", "Fixing a rounding error", "Running the tests", "Pushed to #415"] },
  { agent: "antigravity", task: "Tidy up the invoice PDF", seconds: 128,
    steps: ["Rendering a sample", "Aligning the totals", "Rendering a sample", "Comparing the pages", "Ready for you"] },
];
const desk = $("#desk");
const rows = RUNNING.map(({ agent, task }) => {
  const row = document.createElement("li");
  row.innerHTML = `<img src="media/${agent}.svg" width="18" height="18" alt=""${agent === "codex" ? ' class="mono"' : ""}><b>${task}</b><span></span><time></time>`;
  $(".running ol").append(row);
  return row;
});
let clock = 0;
function runOn(passed) {
  RUNNING.forEach(({ steps, seconds }, i) => {
    const total = seconds + passed;
    rows[i].querySelector("span").textContent = steps[Math.min(steps.length - 1, Math.floor((passed + i) / (5 + i)))];
    rows[i].querySelector("time").textContent = `${Math.floor(total / 60)}:${String(total % 60).padStart(2, "0")}`;
  });
}
$("#close").addEventListener("click", () => {
  let passed = 0;
  runOn(passed);
  clearInterval(clock);
  clock = setInterval(() => runOn(++passed), 1000);
  desk.classList.add("closed");
  $("#open").focus({ preventScroll: true });
});
$("#open").addEventListener("click", () => {
  clearInterval(clock);
  $("#shot").setAttribute("name", "answer");
  $("#shot").setAttribute("aria-label", "The same session, now with its answer");
  desk.classList.remove("closed");
  $("#close").focus({ preventScroll: true });
});

// The commands
$("#copy").addEventListener("click", async ({ currentTarget: button }) => {
  const commands = $("#commands");
  try {
    await navigator.clipboard.writeText(commands.textContent);
    button.textContent = "Copied";
  } catch {
    getSelection().selectAllChildren(commands);
    button.textContent = navigator.platform.startsWith("Mac") ? "Press ⌘C" : "Press Ctrl+C";
  }
  setTimeout(() => { button.textContent = "Copy"; }, 2000);
});

// The app's download buttons show once a release has both builds.
const BUILDS = ["Pullman-macOS-arm64.dmg", "Pullman-linux-x86_64.AppImage"];
async function offerBuilds() {
  const response = await fetch("https://api.github.com/repos/xdustinface/pullman/releases?per_page=30", { credentials: "omit" });
  if (!response.ok) return;
  const releases = (await response.json()).filter(({ assets }) => BUILDS.every(build => assets.some(({ name }) => name === build)));
  $("#stable").hidden = !releases.some(release => !release.prerelease);
  $("#nightly").hidden = !releases.some(release => release.tag_name === "nightly");
  $("#soon").hidden = releases.length > 0;
}
new IntersectionObserver((entries, observer) => {
  if (!entries.some(entry => entry.isIntersecting)) return;
  observer.disconnect();
  offerBuilds().catch(() => {}); // The link to the releases stays.
}, { rootMargin: "100% 0px" }).observe($("#get"));
