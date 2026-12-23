"use strict";

// Returns the app's page as HTML that needs no scripts. Hidden parts are left out, and scroll
// positions and form values are written into the markup.
function freezePage() {
  const body = document.body.cloneNode(true);
  const copies = [...body.querySelectorAll("*")];
  document.body.querySelectorAll("*").forEach((node, i) => {
    const copy = copies[i];
    if (node.tagName === "SCRIPT" || (getComputedStyle(node).display === "none" && !node.closest("svg"))) {
      copy.remove();
      return;
    }
    if (node.scrollTop) copy.dataset.top = Math.round(node.scrollTop);
    if (node.scrollLeft) copy.dataset.left = Math.round(node.scrollLeft);
    if (node.tagName === "TEXTAREA") copy.textContent = node.value;
    if (node.tagName === "SELECT") [...copy.options].forEach((option, n) => option.toggleAttribute("selected", n === node.selectedIndex));
    if (node.tagName === "INPUT") {
      if (["checkbox", "radio"].includes(node.type)) copy.toggleAttribute("checked", node.checked);
      else copy.setAttribute("value", node.value);
    }
    copy.removeAttribute("title");
    copy.removeAttribute("data-keep");
  });
  // An open pull request or session covers the board.
  if (!el("prview").hidden) body.querySelectorAll("#deckmain, .band").forEach(node => node.remove());
  const comments = document.createNodeIterator(body, NodeFilter.SHOW_COMMENT);
  while (comments.nextNode()) comments.referenceNode.remove();
  // The app's own sample data has another owner for the repository.
  const html = body.innerHTML.replace(/>\s*\n\s*</g, "><").replaceAll("acme/", "mintkite/");
  return `<app-body class="${document.body.className}">${html}</app-body>`;
}
