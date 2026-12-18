// @ts-check
/**
 * @file The RCON screen: runs a command through the form and logs each
 * command with its answer, like a terminal.
 *
 * The markup is the "rcon-console" partial in templates/partials/minecraft.html.
 */

import { cloneTemplate, must, setBusy, setText } from "./dom.js";

/**
 * @typedef {object} RconResult
 * @property {boolean} ok whether the server ran it
 * @property {string} text what it answered
 */

/**
 * Posts the form and returns the server's plain-text answer.
 * @param {HTMLFormElement} form
 * @returns {Promise<RconResult>}
 */
async function send(form) {
  const body = new URLSearchParams();
  for (const [name, value] of new FormData(form)) {
    if (typeof value === "string") body.append(name, value);
  }
  try {
    const res = await fetch(form.action, { method: "POST", body });
    return { ok: res.ok, text: (await res.text()).trimEnd() };
  } catch (err) {
    return { ok: false, text: `Request failed: ${err}` };
  }
}

/**
 * Wires the console, if this page has one.
 * @param {Document} doc
 */
export function initRcon(doc) {
  const form = doc.querySelector("#rcon-form");
  if (!(form instanceof HTMLFormElement)) return;

  const log = must(doc, "#rcon-log", HTMLElement);
  const entryTemplate = must(doc, "#rcon-entry", HTMLTemplateElement);
  const world = must(form, "#rcon-world", HTMLSelectElement);
  const command = must(form, "#rcon-command", HTMLInputElement);

  /**
   * Adds a log entry for a command that is starting.
   * @returns {HTMLElement}
   */
  const startEntry = () => {
    log.querySelector(".console-empty")?.remove();
    const entry = cloneTemplate(entryTemplate);
    setText(entry, ".console-world", world.value);
    setText(entry, ".console-command", "/" + command.value.trim().replace(/^\//, ""));
    const time = must(entry, ".console-time", HTMLTimeElement);
    const now = new Date();
    time.dateTime = now.toISOString();
    time.textContent = now.toLocaleTimeString();
    setText(entry, ".console-output", "Running…");
    entry.classList.add("is-running");
    log.append(entry);
    log.scrollTop = log.scrollHeight;
    return entry;
  };

  form.addEventListener("submit", async (event) => {
    event.preventDefault();
    const entry = startEntry();
    const pending = send(form); // reads the form before its controls are disabled
    setBusy(form, true);
    // A sleeping world is started first, which the server cannot report as it
    // goes (the answer is one plain-text reply), so say it here instead.
    const slow = setTimeout(() => {
      setText(entry, ".console-output",
        `Still running. If ${world.value} was asleep, it is starting up: that takes from 30 seconds to 3 minutes. It then stays up for 10 minutes after your last command.`);
    }, 3000);
    const result = await pending;
    clearTimeout(slow);
    setBusy(form, false);

    entry.classList.remove("is-running");
    entry.classList.toggle("is-error", !result.ok);
    setText(entry, ".console-output", result.text || "(no output)");
    log.scrollTop = log.scrollHeight;
    // Like a shell: a command that ran clears the line; a failed one stays to fix.
    if (result.ok) command.value = "";
    command.focus();
  });

  // The "what you can run" panel follows the picked world.
  const showCommands = () => {
    for (const panel of doc.querySelectorAll("[data-commands-for]")) {
      if (panel instanceof HTMLElement) panel.hidden = panel.dataset.commandsFor !== world.value;
    }
  };
  world.addEventListener("change", showCommands);
  showCommands(); // the browser may have restored another world on reload

}
