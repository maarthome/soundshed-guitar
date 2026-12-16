/**
 * my_gui: no hover texts on a touch screen.
 *
 * The browser shows an element's `title` as a little text box when the pointer rests on it.
 * On the Pi's touch screen every tap leaves the pointer resting where the finger was, so
 * those texts pop up over chain boxes and buttons. Where the on-screen keyboard is on (a
 * touch screen, or the compact layout), the `title` is taken off an element as the pointer
 * reaches it, before the browser's delay runs out. Screen readers keep the text: it moves to
 * `aria-label` when the element has none.
 */

import { isOnScreenKeyboardEnabled } from "./onScreenKeyboard.js";

function stripTitles(start: EventTarget | null): void {
  if (!isOnScreenKeyboardEnabled()) {
    return;
  }
  for (let element = start instanceof Element ? start : null; element; element = element.parentElement) {
    const title = element.getAttribute("title");
    if (title === null) {
      continue;
    }
    if (title && !element.hasAttribute("aria-label") && !element.hasAttribute("aria-labelledby")) {
      element.setAttribute("aria-label", title);
    }
    element.setAttribute("data-touch-title", title);
    element.removeAttribute("title");
  }
}

export function initializeTouchTooltips(): void {
  const onEvent = (event: Event) => stripTitles(event.target);
  document.addEventListener("mouseover", onEvent, true);
  document.addEventListener("pointerover", onEvent, true);
  document.addEventListener("mousedown", onEvent, true);
  document.addEventListener("touchstart", onEvent, { capture: true, passive: true });
}
