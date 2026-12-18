// @ts-check
/**
 * @file Entry point for every page: marks JS as available (the CSS keeps a
 * no-JS layout otherwise) and starts each feature the page has.
 */

import { initNav } from "./nav.js";
import { initRcon } from "./rcon.js";

document.documentElement.classList.remove("no-js");
initNav(document);
initRcon(document);
