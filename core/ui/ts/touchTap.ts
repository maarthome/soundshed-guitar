/**
 * A tap on a touch screen as its own event. WebKitGTK on the Pi's kiosk does not reliably turn a
 * tap into a click (and never into a double click), so controls that act on a click also listen
 * here. A press counts as a tap when it lifts within TAP_MS and TAP_PX of where it went down.
 * The click the browser may still send after it is ignored, so the action runs once.
 */

import { postMessage } from "./bridge.js";

const TAP_PX = 12;
const TAP_MS = 700;
const CLICK_AFTER_TAP_MS = 700;

/** Writes a line to the app's session log (logs/session-log.txt), to trace touch on a device. */
export function logUiDiagnostic(message: string): void {
  try {
    postMessage({ type: "uiDiagnostic", message });
  } catch {
    // Logging must never break the control it describes.
  }
}

/**
 * Runs `action` on a click, and on a touch tap when no click follows it. `element` gets
 * one handler for each; returns nothing.
 */
export function onTapOrClick(element: HTMLElement, action: (event: Event) => void): void {
  let downX = 0;
  let downY = 0;
  let downAt = 0;
  let downId: number | null = null;
  let tappedAt = 0;

  element.addEventListener("pointerdown", (event) => {
    if (event.pointerType === "mouse") {
      downId = null;
      return;
    }
    downId = event.pointerId;
    downX = event.clientX;
    downY = event.clientY;
    downAt = Date.now();
  });

  element.addEventListener("pointerup", (event) => {
    if (downId === null || event.pointerId !== downId) {
      return;
    }
    downId = null;
    const moved = Math.hypot(event.clientX - downX, event.clientY - downY);
    if (moved > TAP_PX || Date.now() - downAt > TAP_MS) {
      return;
    }
    tappedAt = Date.now();
    action(event);
  });

  element.addEventListener("pointercancel", () => {
    downId = null;
  });

  element.addEventListener("click", (event) => {
    if (Date.now() - tappedAt < CLICK_AFTER_TAP_MS) {
      return;
    }
    action(event);
  });
}
