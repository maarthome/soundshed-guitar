/**
 * An on-screen keyboard for typing a value or a name on a touch screen with no keyboard of its
 * own (the Pi's kiosk). The web view there has no system keyboard, so the page draws one: a
 * number pad for number fields, a QWERTY layout for the rest. It opens when such a field takes
 * focus and closes when focus leaves it or on Done.
 *
 * Settings > User Interface > On-screen keyboard: Auto (the compact layout or a coarse pointer),
 * On, or Off. App setting `ui.onScreenKeyboard`.
 */

import { getAppSetting, updateAppSetting } from "./appSettingsStore.js";
import { isCompact } from "./compactMode.js";
import { logUiDiagnostic, traceFirstPointerEvents } from "./touchTap.js";

export const ON_SCREEN_KEYBOARD_SETTING = "ui.onScreenKeyboard";

type KeyboardMode = "auto" | "on" | "off";
type Layout = "lower" | "upper" | "symbols" | "numeric";
type Field = HTMLInputElement | HTMLTextAreaElement;

const TEXT_TYPES = new Set(["", "text", "search", "number", "tel", "email", "url", "password"]);
const NUMERIC_INPUT_MODES = new Set(["numeric", "decimal", "tel"]);

const LAYOUTS: Record<Layout, string[][]> = {
  lower: [
    [..."qwertyuiop"],
    [..."asdfghjkl"],
    ["shift", ..."zxcvbnm", "back"],
    ["home", "symbols", ",", "space", ".", "done"],
  ],
  upper: [
    [..."QWERTYUIOP"],
    [..."ASDFGHJKL"],
    ["shift", ..."ZXCVBNM", "back"],
    ["home", "symbols", ",", "space", ".", "done"],
  ],
  symbols: [
    [..."1234567890"],
    ["-", "/", ":", ";", "(", ")", "&", "@", "\""],
    ["#", "+", "=", "?", "!", "'", "_", "back"],
    ["home", "letters", ",", "space", ".", "done"],
  ],
  numeric: [
    ["1", "2", "3", "back"],
    ["4", "5", "6", "-"],
    ["7", "8", "9", "."],
    ["home", "0", "done"],
  ],
};

const LABELS: Record<string, string> = {
  back: "⌫",
  shift: "⇧",
  space: "space",
  symbols: "123",
  letters: "ABC",
  done: "Done",
  home: "⌂",
};

/** What the ⌂ key does after closing the keyboard: back to the main screen (main.ts sets it). */
let homeHandler: (() => void) | null = null;

export function setOnScreenKeyboardHomeHandler(handler: () => void): void {
  homeHandler = handler;
}

/** ⌂: leave the field as it was, close the keyboard, any open chooser or dialog, and go to the
 *  main screen. */
function goHome(): void {
  const field = target;
  if (field) {
    field.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", code: "Escape", bubbles: true, cancelable: true }));
    field.blur();
  }
  closeAndRestore();
  homeHandler?.();
}

let keyboard: HTMLElement | null = null;
let target: Field | null = null;
let layout: Layout = "lower";
/** The first key typed into a number field replaces what it held, as typing over a selection does. */
let replaceOnNextKey = false;
/** A number field is switched to text while it is edited: "1." and "-" are not numbers yet. */
let switchedFromNumber = false;
let repeatTimer: number | null = null;

function mode(): KeyboardMode {
  const value = getAppSetting(ON_SCREEN_KEYBOARD_SETTING);
  return value === "on" || value === "off" ? value : "auto";
}

/** True when taps on a value should open its editor, since a double tap may never arrive on touch. */
export function isOnScreenKeyboardEnabled(): boolean {
  return isEnabled();
}

function isEnabled(): boolean {
  const current = mode();
  if (current === "off") {
    return false;
  }
  return current === "on" || isCompact() || Boolean(window.matchMedia?.("(pointer: coarse)").matches);
}

function asField(element: EventTarget | Element | null): Field | null {
  if (element instanceof HTMLTextAreaElement) {
    return element.readOnly || element.disabled ? null : element;
  }
  if (element instanceof HTMLInputElement && TEXT_TYPES.has(element.type) && !element.readOnly && !element.disabled) {
    return element.dataset.noKeyboard === undefined ? element : null;
  }
  return null;
}

function wantsNumberPad(field: Field): boolean {
  return (
    field instanceof HTMLInputElement &&
    (field.type === "number" || field.type === "tel" || NUMERIC_INPUT_MODES.has(field.inputMode))
  );
}

function notifyInput(field: Field): void {
  field.dispatchEvent(new Event("input", { bubbles: true }));
}

/** Types `text` at the caret, or over the selection. */
function insert(text: string): void {
  const field = target;
  if (!field) {
    return;
  }
  if (replaceOnNextKey) {
    field.value = "";
    replaceOnNextKey = false;
  }
  const start = field.selectionStart ?? field.value.length;
  const end = field.selectionEnd ?? field.value.length;
  field.setRangeText(text, start, end, "end");
  announce(field);
  updatePreview();
}

function backspace(): void {
  const field = target;
  if (!field) {
    return;
  }
  replaceOnNextKey = false;
  const start = field.selectionStart ?? field.value.length;
  const end = field.selectionEnd ?? field.value.length;
  if (start !== end) {
    field.setRangeText("", start, end, "end");
  } else if (start > 0) {
    field.setRangeText("", start - 1, start, "end");
  }
  announce(field);
  updatePreview();
}

/** An edit made in a number field becomes an input event only while it reads as a number. */
function announce(field: Field): void {
  if (switchedFromNumber && !Number.isFinite(Number.parseFloat(field.value))) {
    return;
  }
  notifyInput(field);
}

function done(): void {
  const field = target;
  if (!field) {
    return;
  }
  if (field instanceof HTMLTextAreaElement) {
    field.blur();
    return;
  }
  // Enter first, for fields that commit on it; leaving the field then commits the rest.
  for (const type of ["keydown", "keyup"]) {
    field.dispatchEvent(new KeyboardEvent(type, { key: "Enter", code: "Enter", bubbles: true, cancelable: true }));
  }
  field.blur();
}

function press(key: string): void {
  switch (key) {
    case "back":
      backspace();
      return;
    case "shift":
      setLayout(layout === "lower" ? "upper" : "lower");
      return;
    case "symbols":
      setLayout("symbols");
      return;
    case "letters":
      setLayout("lower");
      return;
    case "space":
      insert(" ");
      return;
    case "done":
      done();
      return;
    case "home":
      goHome();
      return;
    default:
      insert(key);
      // One capital, then back to lower case, as on a phone.
      if (layout === "upper") {
        setLayout("lower");
      }
  }
}

function stopRepeat(): void {
  if (repeatTimer !== null) {
    window.clearTimeout(repeatTimer);
    window.clearInterval(repeatTimer);
    repeatTimer = null;
  }
}

function startRepeat(key: string): void {
  stopRepeat();
  if (key !== "back") {
    return;
  }
  repeatTimer = window.setTimeout(() => {
    repeatTimer = window.setInterval(backspace, 70);
  }, 450);
}

function render(): void {
  if (!keyboard) {
    return;
  }
  keyboard.dataset.layout = layout;
  // The field can sit under the keyboard (a knob's value low in its panel), so what is typed
  // also shows on a line of the keyboard's own, which is also the handle to drag it by.
  keyboard.innerHTML = `<div class="osk-preview" aria-hidden="true"><span class="osk-preview-label"></span><span class="osk-preview-value"></span></div>` + LAYOUTS[layout]
    .map(
      (row) =>
        `<div class="osk-row">${row
          .map((key) => {
            const label = LABELS[key] ?? key;
            const wide = key === "space" ? " osk-key-space" : key === "done" ? " osk-key-done" : LABELS[key] ? " osk-key-fn" : "";
            const pressed = key === "shift" && layout === "upper" ? ' aria-pressed="true"' : "";
            return `<button type="button" class="osk-key${wide}" data-osk-key="${key === '"' ? "&quot;" : key}"${pressed}>${label}</button>`;
          })
          .join("")}</div>`,
    )
    .join("");
}

function setLayout(next: Layout): void {
  layout = next;
  render();
  updatePreview();
  measure();
}

/** The name of the setting `field` edits: a knob's label, else the field's own name. */
function fieldLabel(field: Field): string {
  const own = field.getAttribute("aria-label") || field.placeholder || field.title;
  if (own) {
    return own;
  }
  const label = field.closest(".node-param-group, .node-param, .knob-container, .param-control, label")?.querySelector(".node-param-label, .knob-label, .param-label");
  return label?.textContent?.trim() ?? "";
}

function updatePreview(): void {
  const preview = keyboard?.querySelector<HTMLElement>(".osk-preview");
  if (!preview || !target) {
    return;
  }
  const label = preview.querySelector<HTMLElement>(".osk-preview-label");
  const value = preview.querySelector<HTMLElement>(".osk-preview-value");
  if (label) label.textContent = fieldLabel(target);
  if (value) value.textContent = target.type === "password" ? "•".repeat(target.value.length) : target.value;
}

function ensureKeyboard(): HTMLElement {
  if (keyboard) {
    return keyboard;
  }
  const element = document.createElement("div");
  element.className = "osk";
  element.id = "on-screen-keyboard";
  element.hidden = true;
  element.setAttribute("role", "application");
  element.setAttribute("aria-label", "On-screen keyboard");

  // The keys never take focus: the field keeps it, and with it the caret. Keys act on the
  // press, from pointer or mouse events: the Pi's WebKitGTK sends mouse events only, Chrome
  // both, so a mouse press right after a pointer press is the same press.
  let pointerPressAt = 0;
  const onPress = (event: Event): void => {
    event.preventDefault();
    if (event.type === "pointerdown") {
      pointerPressAt = Date.now();
    } else if (Date.now() - pointerPressAt < 400) {
      return;
    }
    if ((event.target as HTMLElement).closest(".osk-preview")) {
      startDrag(event as MouseEvent);
      return;
    }
    const key = (event.target as HTMLElement).closest<HTMLElement>("[data-osk-key]")?.dataset.oskKey;
    if (key) {
      press(key);
      startRepeat(key);
    }
  };
  element.addEventListener("pointerdown", onPress);
  element.addEventListener("mousedown", onPress);
  // A tap on the keyboard is not a tap outside the window being typed in: menus and choosers
  // that close on an outside click must not see it.
  for (const type of ["click", "mouseup", "pointerup", "touchstart", "touchend"]) {
    element.addEventListener(type, (event) => event.stopPropagation());
  }
  for (const type of ["pointerup", "pointercancel", "pointerleave", "mouseup", "mouseleave"]) {
    element.addEventListener(type, stopRepeat);
  }
  document.body.appendChild(element);
  keyboard = element;
  return element;
}

/** Tells the page how much of the screen the keyboard covers, and brings the field above it. */
/** Where the user dragged the keyboard to, kept until it closes. */
let draggedTo: { left: number; top: number } | null = null;

/** The area the keyboard must leave free: the field and, for a knob's value, the whole control
 *  (knob and label) around it. */
function protectedRect(field: Field): DOMRect {
  const control = field.closest(".node-param-group, .knob-container, .param-control");
  const fieldRect = field.getBoundingClientRect();
  if (!control) {
    return fieldRect;
  }
  const controlRect = control.getBoundingClientRect();
  const left = Math.min(fieldRect.left, controlRect.left);
  const top = Math.min(fieldRect.top, controlRect.top);
  const right = Math.max(fieldRect.right, controlRect.right);
  const bottom = Math.max(fieldRect.bottom, controlRect.bottom);
  return new DOMRect(left, top, right - left, bottom - top);
}

/** Places the floating keyboard fully on screen and clear of the field and its control: below
 *  it, else above, else to the right or left; where none fits, where it covers the least.
 *  Where the user dragged it, it stays. */
function measure(): void {
  if (!keyboard || keyboard.hidden) {
    return;
  }
  const margin = 8;
  const width = keyboard.offsetWidth;
  const height = keyboard.offsetHeight;
  const maxLeft = window.innerWidth - width - margin;
  const maxTop = window.innerHeight - height - margin;
  const clampLeft = (value: number): number => Math.max(margin, Math.min(value, maxLeft));
  const clampTop = (value: number): number => Math.max(margin, Math.min(value, maxTop));

  let left: number;
  let top: number;
  let docked = 0;
  const dockTop = window.innerHeight - height - margin;
  if (draggedTo) {
    left = clampLeft(draggedTo.left);
    top = clampTop(draggedTo.top);
  } else if (layout !== "numeric" && target && target.getBoundingClientRect().bottom <= dockTop - margin) {
    // Letters (a search or a name) sit at the bottom of the screen, and what the field belongs to
    // (a search's result list) makes room above them: see --osk-height.
    left = clampLeft(window.innerWidth / 2 - width / 2);
    top = dockTop;
    docked = height + margin * 2;
  } else {
    if (!target) {
      return;
    }
    const keep = protectedRect(target);
    const centreX = clampLeft(keep.left + keep.width / 2 - width / 2);
    const centreY = clampTop(keep.top + keep.height / 2 - height / 2);
    const candidates: Array<[number, number]> = [
      [centreX, keep.bottom + margin],
      [centreX, keep.top - height - margin],
      [keep.right + margin, centreY],
      [keep.left - width - margin, centreY],
    ];
    const overlap = (x: number, y: number): number =>
      Math.max(0, Math.min(x + width, keep.right) - Math.max(x, keep.left)) *
      Math.max(0, Math.min(y + height, keep.bottom) - Math.max(y, keep.top));
    let best: [number, number] | null = null;
    let bestOverlap = Infinity;
    for (const [x, y] of candidates) {
      const fits = x >= margin && x <= maxLeft && y >= margin && y <= maxTop;
      if (fits) {
        best = [x, y];
        break;
      }
      const clamped: [number, number] = [clampLeft(x), clampTop(y)];
      const covered = overlap(...clamped);
      if (covered < bestOverlap) {
        bestOverlap = covered;
        best = clamped;
      }
    }
    [left, top] = best ?? [clampLeft(0), clampTop(0)];
  }
  keyboard.style.left = `${left}px`;
  keyboard.style.top = `${top}px`;
  setDockedHeight(docked);
}

/** Publishes how much of the screen's bottom the keyboard takes (--osk-height, 0 when it floats
 *  or is closed), and tells panels that size themselves to the window, with a resize event. */
function setDockedHeight(height: number): void {
  const root = document.documentElement;
  const next = `${Math.round(height)}px`;
  if (root.style.getPropertyValue("--osk-height") === next) {
    return;
  }
  root.style.setProperty("--osk-height", next);
  window.dispatchEvent(new Event("resize"));
}

/** Drags the keyboard by its display line, with pointer or mouse events (the Pi's web view
 *  sends mouse events only). */
function startDrag(event: MouseEvent): void {
  if (!keyboard) {
    return;
  }
  event.preventDefault();
  const startX = event.clientX;
  const startY = event.clientY;
  const startLeft = keyboard.offsetLeft;
  const startTop = keyboard.offsetTop;
  const move = (e: MouseEvent): void => {
    draggedTo = { left: startLeft + e.clientX - startX, top: startTop + e.clientY - startY };
    measure();
  };
  const end = (): void => {
    document.removeEventListener("mousemove", move, true);
    document.removeEventListener("mouseup", end, true);
  };
  document.addEventListener("mousemove", move, true);
  document.addEventListener("mouseup", end, true);
}

function open(field: Field): void {
  logUiDiagnostic(`keyboard: open for ${field.tagName.toLowerCase()}.${field.className || field.type}`);
  target = field;
  switchedFromNumber = false;
  if (field instanceof HTMLInputElement && field.type === "number") {
    // "1." and "-" are not numbers yet, so the field shows text until it is left.
    field.type = "text";
    field.inputMode = "decimal";
    switchedFromNumber = true;
  }
  replaceOnNextKey = switchedFromNumber;
  const bar = ensureKeyboard();
  layout = wantsNumberPad(field) ? "numeric" : "lower";
  bar.hidden = false;
  draggedTo = null;
  render();
  updatePreview();
  measure();
}

function restoreField(field: Field): void {
  if (switchedFromNumber && field instanceof HTMLInputElement) {
    field.type = "number";
    switchedFromNumber = false;
  }
}

function closeAndRestore(): void {
  if (target) {
    restoreField(target);
  }
  close();
}

/** Keeps the keyboard from outliving its field: the field left the page, was hidden, or lost focus quietly. */
function watchTarget(): void {
  if (!target) {
    return;
  }
  // Not document.hasFocus(): the Pi's kiosk web view can report no focus while it has it.
  const gone = !target.isConnected || target.offsetParent === null;
  if (gone || document.activeElement !== target) {
    logUiDiagnostic(`keyboard: close, field ${gone ? "gone" : "lost focus"}`);
    closeAndRestore();
  }
}

function close(): void {
  stopRepeat();
  if (keyboard) {
    keyboard.hidden = true;
  }
  setDockedHeight(0);
  draggedTo = null;
  target = null;
}

export function initOnScreenKeyboard(): void {
  traceFirstPointerEvents();
  logUiDiagnostic(`keyboard: mode=${mode()} enabled=${isEnabled()} compact=${isCompact()} coarse=${window.matchMedia("(pointer: coarse)").matches}`);
  // my_gui: the keyboard comes only with a double tap. On a text field (a search, a name) the
  // double tap on the field itself opens it; a knob's value opens its own field on a double tap
  // (knob.ts), and the keyboard follows that field's focus. A single tap or plain focus does not.
  let lastFieldTap: { field: Field; at: number } | null = null;
  document.addEventListener(
    "mouseup",
    (event) => {
      const field = asField(event.target);
      if (!field || event.button !== 0 || !isEnabled()) {
        lastFieldTap = null;
        return;
      }
      const now = Date.now();
      const since = lastFieldTap && lastFieldTap.field === field ? now - lastFieldTap.at : Infinity;
      if (since < 40) {
        return; // the same release reported twice
      }
      if (since <= 500) {
        lastFieldTap = null;
        if (target !== field) {
          if (target) {
            restoreField(target);
          }
          open(field);
        }
        return;
      }
      lastFieldTap = { field, at: now };
    },
    true,
  );

  document.addEventListener("focusin", (event) => {
    const field = asField(event.target);
    if (!field || !isEnabled() || !field.classList.contains("knob-inline-editor")) {
      return;
    }
    if (target && target !== field) {
      restoreField(target);
    }
    open(field);
  });

  document.addEventListener("focusout", (event) => {
    const field = asField(event.target);
    if (!field || field !== target) {
      return;
    }
    // Focus moving straight to another field is a focusin that follows; anywhere else closes.
    window.setTimeout(() => {
      if (target === field && document.activeElement !== field) {
        logUiDiagnostic("keyboard: close, focus left the field");
        restoreField(field);
        close();
      }
    }, 0);
  });

  window.addEventListener("resize", measure);

  // A tap on anything that is not a field or the keyboard leaves the field, even where the
  // browser keeps focus on it. A plugin's own window taking focus counts as leaving too.
  const onOutsidePress = (event: Event): void => {
    const hit = event.target as HTMLElement | null;
    if (!target || !hit || keyboard?.contains(hit) || asField(hit)) {
      return;
    }
    logUiDiagnostic(`keyboard: close, ${event.type} outside`);
    target.blur();
    closeAndRestore();
  };
  document.addEventListener("pointerdown", onOutsidePress, true);
  document.addEventListener("mousedown", onOutsidePress, true);
  window.addEventListener("blur", () => window.setTimeout(watchTarget, 0));
  document.addEventListener("keydown", (event) => {
    if (event.key === "Escape" && target) {
      target.blur();
      closeAndRestore();
    }
  });
  window.setInterval(watchTarget, 500);

  const select = document.getElementById("on-screen-keyboard-select") as HTMLSelectElement | null;
  if (select) {
    select.value = mode();
    // Settings can arrive after this runs: show what is stored whenever the choice is opened.
    select.addEventListener("pointerdown", () => {
      select.value = mode();
    });
    select.addEventListener("change", () => {
      updateAppSetting(ON_SCREEN_KEYBOARD_SETTING, select.value);
      if (!isEnabled() && target) {
        restoreField(target);
        close();
      }
    });
  }
}
