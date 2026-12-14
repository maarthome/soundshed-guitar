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
const TWIN_MS = 250;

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
  let tappedFamily = "";

  // Every pointer type: the Pi's touchscreen reaches the web view as a mouse, and the click
  // that should follow its release does not always come. Its WebKitGTK sends no pointer events
  // at all, so mouse presses count too; whichever arrives first acts, the other is ignored.
  const press = (id: number, button: number, x: number, y: number): void => {
    downId = button === 0 ? id : null;
    downX = x;
    downY = y;
    downAt = Date.now();
  };
  const release = (id: number, x: number, y: number, event: Event): void => {
    if (downId === null || id !== downId) {
      return;
    }
    downId = null;
    if (Math.hypot(x - downX, y - downY) > TAP_PX || Date.now() - downAt > TAP_MS) {
      return;
    }
    // The same release reported twice (a pointer event, then its mouse twin) acts once; two
    // separate taps, however quick (a double tap), both act.
    const family = event.type.startsWith("pointer") ? "pointer" : "mouse";
    if (Date.now() - tappedAt < TWIN_MS && family !== tappedFamily) {
      return;
    }
    tappedAt = Date.now();
    tappedFamily = family;
    action(event);
  };
  const MOUSE_ID = -1;
  element.addEventListener("pointerdown", (e) => press(e.pointerId, e.button, e.clientX, e.clientY));
  element.addEventListener("pointerup", (e) => release(e.pointerId, e.clientX, e.clientY, e));
  element.addEventListener("mousedown", (e) => {
    if (downId === null) press(MOUSE_ID, e.button, e.clientX, e.clientY);
  });
  element.addEventListener("mouseup", (e) => release(MOUSE_ID, e.clientX, e.clientY, e));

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

/**
 * Logs the first few raw presses, releases and clicks anywhere on the page, with what they hit,
 * so the session log shows what a device's screen actually delivers.
 */
export function traceFirstPointerEvents(limit = 24): void {
  let left = limit;
  const describe = (target: EventTarget | null): string => {
    if (!(target instanceof Element)) return String(target);
    const cls = typeof target.className === "string" ? target.className.split(" ").slice(0, 2).join(".") : "";
    return `${target.tagName.toLowerCase()}${cls ? "." + cls : ""}`;
  };
  const types = ["pointerdown", "pointerup", "click", "touchstart", "mousedown", "mouseup"];
  const handler = (event: Event): void => {
    if (left <= 0) {
      types.forEach((type) => document.removeEventListener(type, handler, true));
      return;
    }
    left -= 1;
    const pointer = event instanceof PointerEvent ? ` ${event.pointerType}#${event.pointerId}` : "";
    logUiDiagnostic(`event: ${event.type}${pointer} on ${describe(event.target)}`);
  };
  types.forEach((type) => document.addEventListener(type, handler, { capture: true, passive: true }));
}
