"use strict";

(() => {
    const spec = window.jikaKeyboardSpec;
    const labels = {
        Menu: "≡", NumberRow: "123",
        Shift: "⇧", Ctrl: "Ctrl", Alt: "Alt", Command: "⌘", Space: "␣", Backspace: "⌫", Delete: "Del",
        Enter: "⏎", ShiftTab: "⇧Tab", Left: "←", Down: "↓", Up: "↑", Right: "→",
        PageUp: "PgUp", PageDown: "PgDn"
    };
    const strings = window.jikaTerminalLabels || {};
    const localized = key => strings[key] ?? key;
    if (strings.lang) document.documentElement.lang = strings.lang;
    const accessibilityLabels = {
        Hide: "keyboard.hide", System: "keyboard.system.open",
        OpenCustom: "keyboard.custom.open",
        Dictation: "keyboard.dictation",
        Esc: "keyboard.escape", Tab: "keyboard.tab", Enter: "keyboard.return",
        ShiftTab: "keyboard.shift.tab", Backspace: "keyboard.backspace",
        Left: "keyboard.left", Right: "keyboard.right",
        Up: "keyboard.up", Down: "keyboard.down",
        Menu: "keyboard.menu", NumberRow: "keyboard.number.row",
        Shortcuts: "keyboard.shortcuts", Command: "keyboard.command", Space: "keyboard.space",
        CursorPad: "keyboard.cursor.pad",
        PagePad: "keyboard.page.pad"
    };
    accessibilityLabels.OpenSystem = accessibilityLabels.System;
    const iconTemplates = {
        Paste: "paste-key-icon", Dictation: "dictation-mic-icon", Hide: "hide-keyboard-icon", OpenCustom: "custom-keyboard-icon",
        System: "system-keyboard-globe", OpenSystem: "system-keyboard-globe",
        Shift: "shift-key-icon", Enter: "return-key-icon", Backspace: "backspace-key-icon",
        CursorPad: "cursor-pad-icon", PagePad: "page-pad-icon", Shortcuts: "keyboard-shortcuts-icon"
    };
    const icons = document.createElement("template");
    icons.innerHTML = `
<template id="shift-key-icon">
    <svg aria-hidden="true" focusable="false" width="24" height="24" viewBox="0 0 24 24"
         fill="none" stroke="currentColor" stroke-width="1.7" stroke-linejoin="round">
        <path d="M12 3.75 3.5 12.5h4.75v7.75h7.5V12.5h4.75Z"/>
    </svg>
</template>
<template id="return-key-icon">
    <svg aria-hidden="true" focusable="false" width="24" height="24" viewBox="0 0 24 24"
         fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round">
        <path d="M20.5 5.25v5.5a3.5 3.5 0 0 1-3.5 3.5H3.5m4.75-4.75L3.5 14.25 8.25 19"/>
    </svg>
</template>
<template id="backspace-key-icon">
    <svg aria-hidden="true" focusable="false" width="24" height="24" viewBox="0 0 24 24"
         fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round">
        <path d="M9 5.25h11a1.75 1.75 0 0 1 1.75 1.75v10A1.75 1.75 0 0 1 20 18.75H9L2.25 12Z"/>
        <path d="m11.5 9.5 5 5m0-5-5 5"/>
    </svg>
</template>
<template id="cursor-pad-icon">
    <svg aria-hidden="true" focusable="false" width="24" height="24" viewBox="0 0 24 24"
         fill="none" stroke="currentColor" stroke-width="1.55" stroke-linecap="round" stroke-linejoin="round">
        <path d="M12 9V2.5m-3 3 3-3 3 3M12 15v6.5m-3-3 3 3 3-3M9 12H2.5m3-3-3 3 3 3M15 12h6.5m-3-3 3 3-3 3"/>
    </svg>
</template>
<template id="page-pad-icon">
    <svg aria-hidden="true" focusable="false" width="26" height="26" viewBox="0 0 26 26"
         fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round">
        <path d="m10.5 6 2.5-2.5L15.5 6m-5 14 2.5 2.5 2.5-2.5M2 10.5v5m4-5L3.5 13 6 15.5M24 10.5v5m-4-5 2.5 2.5-2.5 2.5"/>
        <text x="13" y="16.1" fill="currentColor" stroke="none" text-anchor="middle" font-size="9.5" font-weight="650">Pg</text>
    </svg>
</template>
<template id="keyboard-shortcuts-icon">
    <svg aria-hidden="true" focusable="false" width="22" height="20" viewBox="0 0 24 22"
         fill="none" stroke="currentColor" stroke-width="1.65" stroke-linejoin="round" stroke-linecap="round">
        <path d="m12 2 9.5 6.25L12 14.5 2.5 8.25Z" fill="currentColor" fill-opacity=".16"/>
        <path d="m6.1 10.65-3.6 2.4L12 19.3l9.5-6.25-3.6-2.4"/>
    </svg>
</template>
<template id="paste-key-icon">
    <svg aria-hidden="true" focusable="false" width="20" height="20" viewBox="0 0 24 24"
         fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round">
        <path d="M8.5 4.5h-3a2 2 0 0 0-2 2v13a2 2 0 0 0 2 2h13a2 2 0 0 0 2-2v-13a2 2 0 0 0-2-2h-3"/>
        <rect x="8.5" y="2" width="7" height="5" rx="1.5"/>
        <path d="M8 12h8m-8 4h5"/>
    </svg>
</template>
<template id="dictation-mic-icon">
    <svg aria-hidden="true" focusable="false" width="20" height="20" viewBox="0 0 24 24"
         fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round">
        <path d="M19.5 6V5.75A2.75 2.75 0 0 0 16.75 3h-12A2.75 2.75 0 0 0 2 5.75v8.5A2.75 2.75 0 0 0 4.75 17H10m-4-9h6m-6 3.75h3"/>
        <rect x="15.5" y="8.75" width="5" height="8.5" rx="2.5" fill="currentColor" stroke="none"/>
        <path d="M13.25 14a4.75 4.75 0 0 0 9.5 0M18 18.75V22m-2.5 0h5"/>
    </svg>
</template>
<template id="system-keyboard-globe">
    <svg aria-hidden="true" focusable="false" width="18" height="18" viewBox="0 0 24 24"
         fill="none" stroke="currentColor" stroke-width="1.6">
        <circle cx="12" cy="12" r="9.5"/>
        <ellipse cx="12" cy="12" rx="4" ry="9.5"/>
        <path d="M3.7 7.5h16.6M2.5 12h19M3.7 16.5h16.6"/>
    </svg>
</template>
<template id="custom-keyboard-icon">
    <svg aria-hidden="true" focusable="false" width="22" height="20" viewBox="0 0 24 22"
         fill="none" stroke="currentColor" stroke-width="1.65" stroke-linecap="round" stroke-linejoin="round">
        <rect x="1.5" y="3" width="21" height="16" rx="3"/>
        <path d="m6.5 7 2.8 2.5-2.8 2.5m5.2 0h4.3M6 15.6h1.3m2.5 0h7.8"/>
    </svg>
</template>
<template id="hide-keyboard-icon">
    <svg aria-hidden="true" focusable="false" width="22" height="20" viewBox="0 0 24 22"
         fill="none" stroke="currentColor" stroke-width="1.65" stroke-linecap="round" stroke-linejoin="round">
        <rect x="1.5" y="1.5" width="21" height="12" rx="2.6"/>
        <path d="M5.5 5.5h.6m3.4 0h.6m3.4 0h.6m3.4 0h.6M7.6 9.5h8.8m-8.6 7.2 4.2 3.5 4.2-3.5"/>
    </svg>
</template>
`;
    function appendIcon(element, key) {
        element.append(icons.content.getElementById(iconTemplates[key]).content.cloneNode(true));
    }
    const definitionIcons = {hideKeyboard: "Hide", openSystemKeyboard: "System", shift: "Shift", enter: "Enter",
        backspace: "Backspace", cursorPad: "CursorPad", pagePad: "PagePad", showShortcuts: "Shortcuts"};
    function appendDefinitionIcon(element, name) {
        if (!Object.hasOwn(definitionIcons, name)) return false;
        appendIcon(element, definitionIcons[name]);
        return true;
    }
    function installAccessoryIcons(row) {
        for (const button of row.querySelectorAll("button[data-icon]")) {
            if (!button.querySelector(":scope > svg")) appendIcon(button, button.dataset.icon);
        }
    }
    const modifiers = new Set(["Shift", "Ctrl", "Alt", "Command"]);
    const keyboardSwitches = new Set(["Hide", "System", "OpenSystem", "OpenCustom", "Dictation", "Paste"]);
    const normalize = key => typeof key === "string" ? {k: key} : key;
    const blockCounts = Object.fromEntries(Object.entries(spec.families).map(([id, family]) => [
        id, Math.max(...family.rows.map(row => row.keys.filter(key => key.gap).length))
    ]));

    function sidePadding(screen, safeInset) {
        if (!Number.isFinite(safeInset)) return screen.pad.side;
        // The phone and outer Duo landscape reference margins include the camera.
        const layoutMargin = screen.id === "iphone-landscape" || screen.id === "duo-outer-landscape"
            ? 4 : screen.pad.side;
        return Math.max(layoutMargin, safeInset);
    }

    function geometry(options) {
        const {width, height, display, safeInsets = {}} = options;
        const viewportWidth = options.viewportWidth ?? width;
        const horizontal = display?.horizontal ?? (width > height);
        const orientation = horizontal ? "horizontal" : "vertical";
        const screenOrientation = horizontal ? "landscape" : "portrait";
        const short = Math.min(display?.width ?? width, display?.height ?? height);
        const long = Math.max(display?.width ?? width, display?.height ?? height);
        const aspect = display?.aspectRatio ?? long / short;
        const duoScreens = spec.screens.filter(s => s.orientation === "portrait" && s.id.startsWith("duo-"));
        const nearestDuo = duoScreens.reduce((a, b) => Math.abs(short - a.width) <= Math.abs(short - b.width) ? a : b);
        const device = options.isPad ? "ipad" : aspect >= 1.6 ? "iphone" : nearestDuo.id.replace("-portrait", "");
        const standardID = options.screenSharing === true ? "jika-standard-desktop" : "jika-standard-terminal";
        const standard = spec.standardSets[standardID];
        const slot = standard.layouts.find(slot => slot.device === device && slot.orientation === orientation);
        let screen = spec.screens.find(s => s.id === device + "-" + screenOrientation);
        const left = sidePadding(screen, safeInsets.left);
        const right = sidePadding(screen, safeInsets.right);
        const availableWidth = viewportWidth - left - right;
        // Built-in rows adapt to the space in their pane. The user's slot belongs to the display.
        let family = slot.family;
        if (!options.isPad) {
            const widthFamily = spec.familyByWidth.find(rule => rule.max === undefined || availableWidth <= rule.max).family;
            if (!horizontal && widthFamily !== screen.family) {
                family = widthFamily;
                screen = spec.screens.find(s => s.orientation === screenOrientation && s.family === family);
            } else if (horizontal && widthFamily !== "c15") {
                family = widthFamily;
            }
        }
        const bottom = Number.isFinite(safeInsets.bottom) ? Math.max(0, safeInsets.bottom) : screen.pad.bottom;
        const pitch = (availableWidth - blockCounts[family] * screen.blockGap + screen.gap) / spec.families[family].columns;
        return {family, screen, pitch, left, right, bottom, device, orientation, standardID, standard};
    }

    function shiftedValue(button) {
        const {key, down} = button.dataset;
        return down ?? (/^[0-9]$/.test(key) ? ")!@#$%^&*("[Number(key)] : undefined);
    }

    function paintShiftLabels(root, active) {
        for (const button of root.querySelectorAll("button[data-key]")) {
            const key = button.dataset.key;
            if (key.length !== 1) continue;
            let value = key;
            if (active) value = /^[a-z]$/.test(key) ? key.toUpperCase() : shiftedValue(button) ?? key;
            const label = button.querySelector(".key-label");
            if (label.textContent === value) continue;
            label.textContent = value;
            button.setAttribute("aria-label", value);
        }
    }

    function createKey(key, full, shortcutHold = false, screenSharing = false) {
        const button = document.createElement("button");
        button.type = "button";
        button.tabIndex = -1;
        button.dataset.key = key.k;
        if (key.k === "Paste") {
            // The native key handles taps, holds and accessibility at this position.
            button.setAttribute("aria-hidden", "true");
            button.inert = true;
        }
        if (keyboardSwitches.has(key.k)) button.classList.add("keyboard-switch");
        else button.classList.add(key.k.length === 1 ? "character-key" : "function-key");
        const label = document.createElement("span");
        label.className = "key-label";
        const visualKey = screenSharing && key.k === "Menu" ? "Shortcuts" : key.k;
        if (Object.hasOwn(iconTemplates, visualKey)) {
            appendIcon(label, visualKey);
        } else {
            label.textContent = labels[key.k] ?? key.k;
            if (label.textContent.length > 1) button.style.setProperty("--label-length", label.textContent.length);
        }
        button.append(label);
        const accessible = accessibilityLabels[visualKey];
        button.setAttribute("aria-label", accessible ? localized(accessible) : key.k);
        if (modifiers.has(key.k)) button.setAttribute("aria-pressed", "false");
        if (key.k === "NumberRow") button.setAttribute("aria-pressed", String(full));
        if (visualKey === "Shortcuts" || (key.k === "NumberRow" && shortcutHold)) {
            if (screenSharing) {
                button.setAttribute("aria-haspopup", "menu");
            } else {
                button.setAttribute("aria-controls", "shortcut-list");
                button.setAttribute("aria-expanded", "false");
            }
            if (key.k === "NumberRow") {
                button.dataset.hold = "Shortcuts";
                button.setAttribute("aria-description", localized("keyboard.shortcuts.hold"));
                appendIcon(button, "Shortcuts");
            }
        }
        if (key.w) button.style.setProperty("--key-units", key.w);
        if (key.gap) button.classList.add("keyboard-block-start");
        if (key.c && full) return button;

        const down = full ? key.d : key.compactDown ?? key.d;
        const up = full ? key.u : key.compactUp ?? key.u;
        for (const [property, action] of [["down", down], ["up", up]]) {
            if (!action) continue;
            button.dataset[property] = action;
            if (property === "up" && action === down) continue;
            const hint = document.createElement("span");
            hint.className = "key-" + property;
            hint.setAttribute("aria-hidden", "true");
            hint.textContent = labels[action] ?? action;
            button.append(hint);
        }
        return button;
    }

    const previews = new Map();
    const opposite = {Up: "Down", Down: "Up", Left: "Right", Right: "Left"};
    const clamp = (value, min, max) => Math.max(min, Math.min(value, max));
    const previewText = document.createElement("canvas").getContext("2d");
    previewText.font = "600 25px system-ui";

    function adjacentKey(button, direction, centerX) {
        if (direction === "Left") return button.previousElementSibling;
        if (direction === "Right") return button.nextElementSibling;
        const row = direction === "Up" ? button.parentElement.previousElementSibling : button.parentElement.nextElementSibling;
        return row && Array.from(row.children).find(key => {
            const bounds = key.getBoundingClientRect();
            return bounds.left <= centerX && centerX < bounds.right;
        });
    }

    function updateCoveredKey(target) {
        if (!target) return;
        // Several fingers can point at the same key. Releasing the latest one
        // restores the label placement of whichever preview is still visible.
        const pending = [...previews.values()].reverse().find(preview => preview.target === target);
        if (pending) {
            target.dataset.flickPreview = pending.tile.textContent;
            target.style.setProperty("--uncovered-label-offset", pending.labelOffset + "px");
        } else {
            delete target.dataset.flickPreview;
            target.style.removeProperty("--uncovered-label-offset");
        }
    }

    function clearFlickPreview(button) {
        const preview = previews.get(button);
        if (!preview) return;
        preview.tile.remove();
        delete button.dataset.preview;
        delete button.dataset.previewDirection;
        delete button.dataset.flickValue;
        previews.delete(button);
        updateCoveredKey(preview.target);
    }

    function showFlickPreview(button, direction, action) {
        const root = button.closest("#terminal-custom-keys");
        const board = button.closest(".definition-board");
        const label = board ? action : labels[action] ?? action;
        if (!root || !label || !opposite[direction]) { clearFlickPreview(button); return; }
        if (button.dataset.previewDirection === direction && button.dataset.preview === label) return;
        clearFlickPreview(button);
        const style = getComputedStyle(root);
        const metric = name => parseFloat(style.getPropertyValue("--key-" + name));
        const cap = board && button.querySelector(".definition-keycap");
        const rect = (cap || button).getBoundingClientRect();
        const centerX = (rect.left + rect.right) / 2;
        const viewport = window.visualViewport;
        const minX = viewport?.offsetLeft ?? 0;
        const minY = viewport?.offsetTop ?? 0;
        const maxX = minX + (viewport?.width ?? window.innerWidth);
        const maxY = minY + (viewport?.height ?? window.innerHeight);
        const keyWidth = metric("pitch") - metric("gap");
        const trim = cap ? 0 : 4;
        const width = Math.min(maxX - minX, board ? clamp(rect.width - trim, 24, Math.max(24, keyWidth)) : keyWidth);
        const keyHeight = Math.min(maxY - minY, board ? clamp(rect.height - trim, 24, Math.max(24, metric("height"))) : rect.height);
        const room = {Up: rect.top - minY, Down: maxY - (board ? 0 : metric("bottom")) - rect.bottom,
                      Left: rect.left - minX, Right: maxX - rect.right};
        const horizontalSide = side => side === "Left" || side === "Right";
        const gapFor = side => metric(horizontalSide(side) ? "gap" : "row-gap");
        const required = side => gapFor(side) + (horizontalSide(side) ? width : keyHeight);
        // Native keyboards can present a top-row preview above their web view.
        const aboveKeyboard = !board && direction === "Up" && button.parentElement === root.firstElementChild;
        let side = direction;
        // Defined keys are free-standing rectangles. DOM order need not match any direction.
        let target = board ? null : adjacentKey(button, side, centerX);
        if (board && room[side] < required(side)) {
            const alternatives = [side, opposite[side], ...(horizontalSide(side) ? ["Up", "Down"] : ["Left", "Right"])];
            side = alternatives.find(candidate => room[candidate] >= required(candidate)) ??
                alternatives.reduce((best, candidate) => room[candidate] / required(candidate) > room[best] / required(best) ? candidate : best);
        } else if (!board && !aboveKeyboard && !target && room[side] < required(side) && room[opposite[side]] > room[side]) {
            side = opposite[side];
            target = adjacentKey(button, side, centerX);
        }
        const gap = gapFor(side);
        const bounds = target?.getBoundingClientRect();
        const height = Math.min(bounds?.height ?? keyHeight, maxY - minY);
        let x = centerX - width / 2;
        let y = board ? (rect.top + rect.bottom - height) / 2 : rect.top;
        if (horizontalSide(side)) {
            x = side === "Left" ? (bounds?.right ?? rect.left - gap) - width : (bounds?.left ?? rect.right + gap);
        } else {
            if (bounds) x = clamp(x, bounds.left, bounds.right - width);
            y = bounds?.top ?? (side === "Up" ? rect.top - gap - height : rect.bottom + gap);
        }
        x = clamp(x, minX, maxX - width);
        if (!aboveKeyboard) y = clamp(y, minY, maxY - height);
        const tile = document.createElement("span");
        tile.className = "key-flick-preview";
        tile.setAttribute("aria-hidden", "true");
        tile.dataset.side = side;
        tile.textContent = label;
        tile.style.left = x + "px";
        tile.style.top = y + "px";
        tile.style.width = width + "px";
        tile.style.height = height + "px";
        const textWidth = previewText.measureText(tile.textContent).width;
        tile.style.fontSize = Math.max(0, Math.min(25, height - 4, 25 * (width - 6) / Math.max(1, textWidth))) + "px";
        const bridge = {Left: rect.left - (x + width), Right: x - rect.right,
                        Up: rect.top - (y + height), Down: y - rect.bottom};
        tile.style.setProperty("--bridge", Math.max(0, bridge[side]) + 3 + "px");

        // Keep the underlying label centered in the larger uncovered part of
        // wide keys (for example, Enter to the right of the direction pad).
        let labelOffset = 0;
        if (bounds && bounds.width > width * 1.5) {
            const before = x - bounds.left;
            const after = bounds.right - (x + width);
            labelOffset = before > after ? (before - bounds.width) / 2 : (bounds.width - after) / 2;
        }
        button.dataset.preview = tile.textContent;
        button.dataset.previewDirection = direction;
        // Each defined key is a CSS size container and would trap a fixed child.
        if (board) button.dataset.flickValue = label;
        (board ?? button).append(tile);
        previews.set(button, {tile, target, labelOffset});
        updateCoveredKey(target);
    }

    function renderablePage(page) {
        if (!page) return;
        const [width, rows] = page.size;
        if (rows >= 1e-4 && rows <= 1e6) return page;
        // CSS lengths have a finite range; the same rectangles can be expressed in one row unit.
        const normalized = {...page, size:[width, 1], keys:page.keys.map(key => {
            const [x, y, w, h] = key.rect;
            return {...key, rect:[x, y / rows, w, h / rows]};
        })};
        if (page.keyInset) normalized.keyInset = {...page.keyInset, y:page.keyInset.y / rows};
        return normalized;
    }

    function render(custom, closed, options) {
        const {family, screen, pitch, left, right, bottom, device, orientation, standardID, standard} = geometry(options);
        const temporary = options.numberRowOverride;
        const full = temporary?.family === family && temporary.orientation === screen.orientation &&
            (!temporary.device || temporary.device === device)
            ? temporary.full : options.full ?? (spec.defaults[screen.orientation] === "full");
        const mode = full ? "full" : "compact";
        const pages = options.definitionPages ?? (options.definition && JikaKeyboardDefinition.pages());
        const selection = pages?.select(options, device, orientation, mode);
        const board = renderablePage(selection?.page);
        const windowHeight = options.display?.windowHeight ?? options.height;
        const padding = screen.pad.top + bottom + 1; // Includes the deck's top border.
        const availableHeight = options.display?.availableHeight ?? windowHeight;
        custom.dataset.orientation = screen.orientation;
        custom.dataset.device = device;
        const wrapper = custom.parentElement;
        const metrics = {
            "key-left": left, "key-right": right, "key-bottom": bottom, "key-top": screen.pad.top,
            "key-gap": screen.gap, "key-row-gap": screen.rowGap, "key-block-gap": screen.blockGap,
            "key-pitch": pitch, "key-height": screen.keyH
        };
        // The accessory row above the system keyboard uses the closed row's key size, so the
        // two rows look the same; it scrolls the keys that the closed row would not have room for.
        const accessory = wrapper.ownerDocument.getElementById("keys");
        for (const [name, value] of Object.entries(metrics)) {
            wrapper.style.setProperty("--" + name, value + "px");
            accessory?.style.setProperty("--" + name, value + "px");
        }
        accessory?.style.setProperty("--closed-key-count", spec.closedRow.length);
        // Imported rectangles cover the safe area edge to edge, independently of the closed bar.
        for (const side of ["left", "right"]) {
            if (board) {
                custom.style.setProperty("--key-" + side, (options.safeInsets?.[side] ?? 0) + "px");
            } else {
                custom.style.removeProperty("--key-" + side);
            }
        }
        const screenSharing = options.screenSharing === true;
        const rows = spec.families[family].rows.filter(row => full || !row.fullOnly)
            .map(row => standard.rowOverrides?.[family]?.[row.id] ?? row);
        if (board) {
            for (const button of previews.keys()) clearFlickPreview(button);
            const units = board.size[1];
            const height = Math.max(1, Math.min(windowHeight * board.heightPercent / 100, availableHeight) - padding);
            const slotMode = device + "/" + orientation + "/" + mode;
            custom.dataset.page = selection.name;
            custom.dataset.heightPercent = board.heightPercent;
            JikaKeyboardDefinition.render(custom, {...options, definition:selection.definition, slotMode, full}, board, height / units);
        } else if (custom.hasAttribute("data-definition") || custom.dataset.family !== family || custom.dataset.full !== String(full) ||
            custom.dataset.standardSet !== standardID) {
            delete custom.dataset.definition;
            delete custom.dataset.page;
            delete custom.dataset.heightPercent;
            custom.style.removeProperty("--definition-row-height");
            for (const button of previews.keys()) clearFlickPreview(button);
            const keyRows = rows.map(row => {
                const keys = full ? row.keys : row.compactKeys ?? row.keys;
                return {height: row.h, keys: keys.map(raw => normalize(!full && raw.compact ? raw.compact : raw))};
            });
            const shortcutHold = !keyRows.some(row => row.keys.some(key => key.k === "Shortcuts"));
            const elements = keyRows.map(row => {
                const element = document.createElement("div");
                element.className = "terminal-keyboard-row";
                if (row.height) element.style.setProperty("--row-height", row.height);
                for (const key of row.keys) element.append(createKey(key, full, shortcutHold, screenSharing));
                return element;
            });
            custom.replaceChildren(...elements);
            custom.setAttribute("aria-label", localized("keyboard.custom.title"));
        }
        custom.dataset.family = family;
        custom.dataset.full = String(full);
        custom.dataset.screenSharing = String(screenSharing);
        custom.dataset.standardSet = standardID;
        if (closed && !closed.childElementCount) {
            closed.replaceChildren(...spec.closedRow.map(key => createKey({k: key}, false)));
            closed.setAttribute("aria-label", localized("keyboard.terminal.keys"));
        }
        return {family, screen: screen.id, selection, closedRow: {
            keyHeight: screen.keyH, gap: screen.gap, left, right, top: screen.pad.top, bottom
        }};
    }

    window.TerminalKeyboardLayout = {render, installAccessoryIcons, appendDefinitionIcon, showFlickPreview, clearFlickPreview, paintShiftLabels, shiftedValue};
})();
