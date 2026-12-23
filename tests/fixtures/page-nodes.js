// Real nodes for a page harness. The stand-in DOM of `load-page.js` keeps `innerHTML` as text, so
// a harness that follows a node through a redraw loads this file first.
"use strict";

class Node {
  constructor(name, attrs = {}) {
    this.nodeType = name === "#text" ? 3 : 1;
    Object.assign(this, { nodeName: name, nodeValue: null, attrs, childNodes: [], parent: null });
  }
  get attributes() { return Object.entries(this.attrs).map(([name, value]) => ({ name, value })); }
  get children() { return this.childNodes.filter(n => n.nodeType === 1); }
  get firstChild() { return this.childNodes[0] || null; }
  get lastChild() { return this.childNodes[this.childNodes.length - 1] || null; }
  get content() { return this; }
  get dataset() {
    return Object.fromEntries(Object.entries(this.attrs).filter(([k]) => k.startsWith("data-")).map(([k, v]) => [k.slice(5), v]));
  }
  hasAttribute(k) { return k in this.attrs; }
  getAttribute(k) { return k in this.attrs ? this.attrs[k] : null; }
  setAttribute(k, v) { this.attrs[k] = String(v); }
  removeAttribute(k) { delete this.attrs[k]; }
  isEqualNode(o) {
    return o.nodeName === this.nodeName && o.nodeValue === this.nodeValue
      && JSON.stringify(o.attrs) === JSON.stringify(this.attrs)
      && o.childNodes.length === this.childNodes.length && o.childNodes.every((c, i) => c.isEqualNode(this.childNodes[i]));
  }
  appendChild(c) { if (c.parent) c.parent.removeChild(c); this.childNodes.push(c); c.parent = this; return c; }
  removeChild(c) { this.childNodes.splice(this.childNodes.indexOf(c), 1); c.parent = null; return c; }
  replaceChild(n, o) { n.parent.removeChild(n); this.childNodes[this.childNodes.indexOf(o)] = n; n.parent = this; o.parent = null; return o; }
  contains(o) { return o === this || this.childNodes.some(c => c.contains(o)); }
  focus() { document.activeElement = this; }
  set innerHTML(html) {
    if (this.contains(document.activeElement)) document.activeElement = null;
    [...this.childNodes].forEach(c => this.removeChild(c));
    let at = this;
    for (const [, shut, name, attrs, text] of html.matchAll(/<(\/?)(\w+)([^>]*)>|([^<]+)/g)) {
      if (text) at.appendChild(Object.assign(new Node("#text"), { nodeValue: text }));
      else if (shut) at = at.parent;
      else {
        const node = at.appendChild(new Node(name.toUpperCase(),
          Object.fromEntries([...attrs.matchAll(/([\w-]+)(?:="([^"]*)")?/g)].map(m => [m[1], m[2] || ""]))));
        if (!attrs.endsWith("/")) at = node;
      }
    }
  }
  all() { return this.children.flatMap(c => [c, ...c.all()]); }
  querySelectorAll(name) { return this.all().filter(n => n.nodeName === name.toUpperCase()); }
}
document.createElement = tag => new Node(tag.toUpperCase());
