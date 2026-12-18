// @ts-check
/**
 * @file The hamburger: on a wide screen it collapses the sidebar (and the
 * choice is remembered); on a narrow one it opens the sidebar as a drawer,
 * which the scrim, Escape or a link closes.
 */

import { must } from "./dom.js";

const COLLAPSED_STORAGE = "admin.nav.collapsed";
const narrow = window.matchMedia("(max-width: 52rem)");

/**
 * Wires the hamburger in the top bar to the sidebar.
 * @param {Document} doc
 */
export function initNav(doc) {
  const body = doc.body;
  const toggle = must(doc, "[data-nav-toggle]", HTMLButtonElement);
  const scrim = must(doc, "[data-nav-close]", HTMLElement);
  const sidebar = must(doc, "#sidebar", HTMLElement);

  /** @returns {boolean} whether the sidebar is showing now */
  const isShown = () =>
    narrow.matches ? body.classList.contains("nav-open") : !body.classList.contains("nav-collapsed");

  const sync = () => {
    toggle.setAttribute("aria-expanded", String(isShown()));
    scrim.hidden = !(narrow.matches && isShown());
  };

  /** @param {boolean} open */
  const setDrawer = (open) => {
    body.classList.toggle("nav-open", open);
    sync();
    if (open) sidebar.querySelector("a")?.focus();
  };

  body.classList.toggle("nav-collapsed", localStorage.getItem(COLLAPSED_STORAGE) === "1");
  sync();

  toggle.addEventListener("click", () => {
    if (narrow.matches) {
      setDrawer(!body.classList.contains("nav-open"));
      return;
    }
    const collapsed = body.classList.toggle("nav-collapsed");
    localStorage.setItem(COLLAPSED_STORAGE, collapsed ? "1" : "0");
    sync();
  });

  scrim.addEventListener("click", () => setDrawer(false));
  sidebar.addEventListener("click", (event) => {
    if (narrow.matches && event.target instanceof Element && event.target.closest("a")) setDrawer(false);
  });
  doc.addEventListener("keydown", ({ code }) => {
    if (code === "Escape" && narrow.matches && body.classList.contains("nav-open")) {
      setDrawer(false);
      toggle.focus();
    }
  });
  narrow.addEventListener("change", () => {
    body.classList.remove("nav-open");
    sync();
  });
}
