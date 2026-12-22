"use strict";

// Screens of the app as its own HTML, so they stay sharp at any size. `scripts/record-website.py`
// freezes them into `screens.pack`: gzipped JSON with the stylesheets and each screen's HTML.

const SCREEN_WIDTH = 1440;
const SCREEN_HEIGHT = 900;
const FRAME_STYLES = `
  :host { display: block; position: relative; overflow: hidden; contain: layout paint style }
  .frame {
    container: screen / size; position: absolute; left: 0; top: 0; transform-origin: 0 0;
    width: ${SCREEN_WIDTH}px; height: ${SCREEN_HEIGHT}px; --vw: ${SCREEN_WIDTH / 100}px; --vh: ${SCREEN_HEIGHT / 100}px;
  }
  app-html, app-body { display: block }
  app-html { position: relative; overflow: hidden; width: 100%; height: 100% }
  app-html * { scrollbar-width: none }
  app-html ::-webkit-scrollbar { display: none }
  @media (prefers-reduced-motion: reduce) {
    .frame *, .frame ::before, .frame ::after { animation: none !important; transition: none !important }
  }
`;

const screenPack = fetch("screens.pack").then(async response => {
  if (!response.ok) throw new Error(`screens.pack: ${response.status}`);
  const plain = response.body.pipeThrough(new DecompressionStream("gzip"));
  const { styles, screens } = await new Response(plain).json();
  const sheets = [...styles, FRAME_STYLES].map(css => {
    const sheet = new CSSStyleSheet();
    sheet.replaceSync(css);
    return sheet;
  });
  return { sheets, screens };
});

// `<app-screen name="queue">`. `crop` shows a part of it, as x, y, width and height in the screen's
// own pixels, and `phone` another part in a narrow window. `theme` keeps it in one theme.
class AppScreen extends HTMLElement {
  static observedAttributes = ["name", "theme"];

  connectedCallback() {
    this.attachShadow({ mode: "open" });
    if (this.hasAttribute("aria-label")) this.setAttribute("role", "img");
    else this.setAttribute("aria-hidden", "true");
    addEventListener("themechange", () => this.paint());
    new ResizeObserver(() => this.fit()).observe(this);
    this.fit();
    // A screen is only built when it comes near, which a hidden one never does.
    new IntersectionObserver((entries, observer) => {
      if (!entries.some(entry => entry.isIntersecting)) return;
      observer.disconnect();
      this.draw();
    }, { rootMargin: "100% 0px" }).observe(this);
  }

  attributeChangedCallback(attribute) {
    if (attribute === "theme") this.paint();
    else if (this.drawn) this.draw(true);
  }

  // Builds the screen, once per name.
  draw(again = false) {
    if (this.drawn && !again) return this.drawn;
    this.drawn = screenPack.then(({ sheets, screens }) => {
      this.shadowRoot.adoptedStyleSheets = sheets;
      this.shadowRoot.innerHTML =
        `<div class="frame" inert><app-html class="app-root" data-palette="pullman">${screens[this.getAttribute("name")]}</app-html></div>`;
      this.paint();
      this.fit();
      this.all("[data-top], [data-left]").forEach(node => node.scrollTo(node.dataset.left || 0, node.dataset.top || 0));
    });
    this.drawn.catch(() => {});
    return this.drawn;
  }

  paint() {
    const app = this.shadowRoot?.querySelector(".app-root");
    if (app) app.dataset.theme = this.getAttribute("theme") || document.documentElement.dataset.theme;
  }

  fit() {
    const crop = (innerWidth < 900 && this.getAttribute("phone")) || this.getAttribute("crop") || `0 0 ${SCREEN_WIDTH} ${SCREEN_HEIGHT}`;
    const [x, y, width, height] = crop.split(" ").map(Number);
    this.style.aspectRatio = `${width} / ${height}`;
    const frame = this.shadowRoot.querySelector(".frame");
    if (frame && this.clientWidth) frame.style.transform = `scale(${this.clientWidth / width}) translate(${-x}px, ${-y}px)`;
  }

  all(selector) {
    return [...this.shadowRoot.querySelectorAll(selector)];
  }

  // Where a part of the screen is, as x, y, width and height in the screen's own pixels. Measured
  // here because each browser breaks lines a little differently.
  part(selector) {
    const node = this.all(selector).find(found => found.getClientRects().length);
    if (!node) return null;
    const frame = this.shadowRoot.querySelector(".frame").getBoundingClientRect();
    const scale = frame.width / SCREEN_WIDTH;
    const box = node.getBoundingClientRect();
    return [(box.x - frame.x) / scale, (box.y - frame.y) / scale, box.width / scale, box.height / scale];
  }
}
customElements.define("app-screen", AppScreen);

// Without the screens or the dive the page is its text alone.
const showText = () => document.documentElement.classList.add("no-screens");
screenPack.catch(showText);
