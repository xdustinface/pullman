// The strip that shows ⌘Q being held, low on the window. The app drives it:
// `start` when ⌘Q goes down, `warn` when it was only tapped, `end` when it is
// let go or the app quits. A fresh `start` replaces whatever is winding down.
window.__pullmanQuitHold = (() => {
  let panel = null, label = null, bar = null, timer = 0;

  function build() {
    panel = document.createElement("div");
    Object.assign(panel.style, {
      position: "fixed", left: "50%", bottom: "90px", transform: "translateX(-50%)",
      zIndex: "2147483647", width: "260px", boxSizing: "border-box", padding: "16px 30px 20px",
      borderRadius: "12px", pointerEvents: "none", opacity: "0", textAlign: "center",
      background: "color-mix(in srgb, var(--surf, #fff) 80%, transparent)",
      webkitBackdropFilter: "blur(20px)", backdropFilter: "blur(20px)",
      boxShadow: "var(--shadow-lg, 0 24px 60px -28px rgba(0, 0, 0, .65))",
      color: "var(--ink, #1a1e24)", font: "500 13px -apple-system, system-ui, sans-serif",
    });
    label = document.createElement("div");
    const track = document.createElement("div");
    Object.assign(track.style, {
      marginTop: "12px", height: "4px", borderRadius: "2px", overflow: "hidden",
      background: "color-mix(in srgb, currentColor 15%, transparent)",
    });
    bar = document.createElement("div");
    Object.assign(bar.style, { height: "100%", width: "0", borderRadius: "2px", background: "var(--accent, #2659b8)" });
    track.append(bar);
    panel.append(label, track);
  }

  function show(text) {
    if (!panel) build();
    clearTimeout(timer);
    label.textContent = text;
    if (!panel.isConnected) (document.body || document.documentElement).append(panel);
    panel.style.transition = "opacity 120ms";
    panel.style.opacity = "1";
  }

  function fill(ms) {
    bar.style.transition = "none";
    bar.style.width = "0";
    if (!ms) return;
    void bar.offsetWidth;
    bar.style.transition = `width ${ms}ms linear`;
    bar.style.width = "100%";
  }

  function hide(after) {
    clearTimeout(timer);
    timer = setTimeout(() => {
      panel.style.transition = "opacity 140ms";
      panel.style.opacity = "0";
    }, after);
  }

  return {
    start(ms) { show("Hold ⌘Q to quit"); fill(ms); },
    warn() { show("Keep ⌘Q held to quit"); fill(0); hide(1600); },
    end() { if (panel) hide(0); },
  };
})();
