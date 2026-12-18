// @ts-check
/**
 * @file Small DOM helpers every page script shares.
 */

/**
 * Finds an element the page is built to have, typed as the kind it is.
 * Throws when it is missing, so a template change that drops it fails loudly.
 * @template {Element} T
 * @param {ParentNode} root where to look
 * @param {string} selector
 * @param {new () => T} type the element class it must be
 * @returns {T}
 */
export function must(root, selector, type) {
  const el = root.querySelector(selector);
  if (!(el instanceof type)) throw new Error(`missing ${type.name} ${selector}`);
  return el;
}

/**
 * Clones the first element of a <template>.
 * @param {HTMLTemplateElement} template
 * @returns {HTMLElement}
 */
export function cloneTemplate(template) {
  const el = template.content.firstElementChild?.cloneNode(true);
  if (!(el instanceof HTMLElement)) throw new Error(`template #${template.id} is empty`);
  return el;
}

/**
 * Sets the text of the element matching selector inside root.
 * @param {ParentNode} root
 * @param {string} selector
 * @param {string} text
 */
export function setText(root, selector, text) {
  must(root, selector, HTMLElement).textContent = text;
}

/**
 * Disables or enables every control in a form, fieldsets included.
 * @param {HTMLFormElement} form
 * @param {boolean} busy
 */
export function setBusy(form, busy) {
  for (const el of form.elements) {
    if ("disabled" in el) /** @type {{disabled: boolean}} */ (el).disabled = busy;
  }
  form.setAttribute("aria-busy", String(busy));
}
