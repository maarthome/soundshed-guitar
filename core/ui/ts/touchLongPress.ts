/**
 * A long press on a touch screen opens whatever a right-click would.
 *
 * iOS never fires `contextmenu`, so on an iPhone the menus that hang off it (MIDI
 * Learn in midiLearnMenu.ts, the folder tree's Create Pack… in
 * presets/folderContextMenu.ts) had no way in. A touch held still for
 * {@link LONG_PRESS_MS} dispatches a `contextmenu` at the pressed element, so
 * every existing handler serves the long press as well, with no code of its own.
 *
 * Android and Windows raise a `contextmenu` of their own for a long press. Whichever
 * comes first wins: one from the platform cancels the pending press, and once ours
 * has opened a menu, the platform's is stopped before any handler sees it.
 */

import { POINTER_DRAG_THRESHOLD_PX, cancelPointerDrag, swallowNextClick } from "./pointerDrag.js";
import { logUiDiagnostic } from "./touchTap.js";

/** How long a touch has to stay put to count as a long press (my_gui: 1.5 s). */
export const LONG_PRESS_MS = 1500;

/** Movement past this gives the long press up: the finger is scrolling or dragging. */
export const LONG_PRESS_MOVE_TOLERANCE_PX = POINTER_DRAG_THRESHOLD_PX;

interface LongPress {
  pointerId: number;
  target: Element;
  startX: number;
  startY: number;
  timer: number | null;
  /** Our `contextmenu` has gone out for this press. */
  fired: boolean;
  /** And a handler took it, which means a menu is open. */
  opened: boolean;
}

let press: LongPress | null = null;
let bound = false;
/** The contextmenu events this module raised, told apart from the platform's own. */
const raisedHere = new WeakSet<Event>();

function clearPress(): void {
  if (press?.timer != null) {
    window.clearTimeout(press.timer);
  }
  press = null;
}

function fireLongPress(): void {
  const current = press;
  if (!current) return;
  current.timer = null;
  current.fired = true;

  // A re-render during the hold can replace the element; ask what is there now.
  const target = current.target.isConnected
    ? current.target
    : document.elementFromPoint(current.startX, current.startY);
  if (!target) return;

  const menuEvent = new MouseEvent("contextmenu", {
    bubbles: true,
    cancelable: true,
    composed: true,
    clientX: current.startX,
    clientY: current.startY,
    button: 2,
  });
  raisedHere.add(menuEvent);
  current.opened = !target.dispatchEvent(menuEvent);
  const cls = typeof (target as HTMLElement).className === "string" ? (target as HTMLElement).className.split(" ")[0] : "";
  logUiDiagnostic(`long press: on ${target.tagName.toLowerCase()}${cls ? "." + cls : ""}, menu ${current.opened ? "opened" : "not handled here"}`);
  if (current.opened) {
    // The menu has the gesture now: the item under the finger must not start a drag,
    // nor take the click that lifting it may still produce.
    cancelPointerDrag();
    swallowNextClick();
  }
}

function onPointerDown(event: PointerEvent): void {
  lastPointerDownAt = Date.now();
  clearPress();
  if (event.pointerType !== "touch" || !event.isPrimary || !(event.target instanceof Element)) {
    return;
  }
  press = {
    pointerId: event.pointerId,
    target: event.target,
    startX: event.clientX,
    startY: event.clientY,
    timer: window.setTimeout(fireLongPress, LONG_PRESS_MS),
    fired: false,
    opened: false,
  };
}

/** When the last pointerdown came: a mousedown just after it is its twin, already handled. */
let lastPointerDownAt = 0;
const MOUSE_PRESS_ID = -1;
/** A finger held on the Pi's screen still drifts a few pixels, reported as mouse moves; more
 *  room than a drag's threshold, so a held finger does count as a long press. */
const MOUSE_LONG_PRESS_TOLERANCE_PX = 16;

/** my_gui: the Pi's WebKitGTK sends a touch as mouse events only, with no pointer events, so a
 *  left-button press held still counts as a long press too. */
function onMouseDown(event: MouseEvent): void {
  if (Date.now() - lastPointerDownAt < 400 || event.button !== 0 || !(event.target instanceof Element)) {
    return;
  }
  clearPress();
  press = {
    pointerId: MOUSE_PRESS_ID,
    target: event.target,
    startX: event.clientX,
    startY: event.clientY,
    timer: window.setTimeout(fireLongPress, LONG_PRESS_MS),
    fired: false,
    opened: false,
  };
}

function onMouseMove(event: MouseEvent): void {
  if (!press || press.fired || press.pointerId !== MOUSE_PRESS_ID) return;
  const moved = Math.hypot(event.clientX - press.startX, event.clientY - press.startY);
  if (moved > MOUSE_LONG_PRESS_TOLERANCE_PX) {
    logUiDiagnostic(`long press: given up, moved ${Math.round(moved)}px`);
    clearPress();
  }
}

function onMouseUp(): void {
  if (press?.pointerId === MOUSE_PRESS_ID) {
    clearPress();
  }
}

function onPointerMove(event: PointerEvent): void {
  if (!press || press.fired || press.pointerId !== event.pointerId) return;
  if (Math.hypot(event.clientX - press.startX, event.clientY - press.startY) > LONG_PRESS_MOVE_TOLERANCE_PX) {
    clearPress();
  }
}

function onPointerEnd(event: PointerEvent): void {
  if (press?.pointerId === event.pointerId) {
    clearPress();
  }
}

function onNativeContextMenu(event: MouseEvent): void {
  if (raisedHere.has(event) || !press) return;
  if (press.opened) {
    event.preventDefault();
    event.stopImmediatePropagation();
  } else if (!press.fired) {
    clearPress();
  }
}

/** Starts listening; later calls do nothing. */
export function initializeTouchLongPress(): void {
  if (bound) return;
  bound = true;
  // Capture phase, so a control that stops its own pointer events still gets a long press.
  document.addEventListener("pointerdown", onPointerDown, true);
  document.addEventListener("pointermove", onPointerMove, true);
  document.addEventListener("pointerup", onPointerEnd, true);
  document.addEventListener("pointercancel", onPointerEnd, true);
  document.addEventListener("contextmenu", onNativeContextMenu, true);
  document.addEventListener("mousedown", onMouseDown, true);
  document.addEventListener("mousemove", onMouseMove, true);
  document.addEventListener("mouseup", onMouseUp, true);
}

/** Test hook: forget the pending press and the listeners. */
export function resetTouchLongPressForTests(): void {
  clearPress();
  document.removeEventListener("pointerdown", onPointerDown, true);
  document.removeEventListener("pointermove", onPointerMove, true);
  document.removeEventListener("pointerup", onPointerEnd, true);
  document.removeEventListener("pointercancel", onPointerEnd, true);
  document.removeEventListener("contextmenu", onNativeContextMenu, true);
  document.removeEventListener("mousedown", onMouseDown, true);
  document.removeEventListener("mousemove", onMouseMove, true);
  document.removeEventListener("mouseup", onMouseUp, true);
  bound = false;
}
