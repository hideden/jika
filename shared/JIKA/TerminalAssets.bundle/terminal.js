"use strict";

(() => {
    const labels = window.jikaTerminalLabels || {};
    const label = key => labels[key] ?? key;
    for (const attribute of ["aria-label", "aria-description"]) {
        document.querySelectorAll(`#keys[${attribute}], #keys [${attribute}], #shortcut-list[${attribute}]`).forEach(element => {
            element.setAttribute(attribute, label(element.getAttribute(attribute)));
        });
    }
    const notify = payload => window.webkit.messageHandlers.terminalEvents.postMessage(payload);
    const initialGrid = {cols: 80, rows: 24};
    const defaultFontSize = 13;
    const terminal = new Terminal({
        ...initialGrid, scrollback: 10_000, fontSize: defaultFontSize, fontFamily: "Menlo, monospace",
        cursorBlink: true, allowTransparency: true, theme: {background: "#101416", foreground: "#e3e9e8"},
        disableStdin: true, linkHandler: {activate() {}}
    });
    const fit = new FitAddon.FitAddon();
    const serializer = new SerializeAddon.SerializeAddon();
    terminal.loadAddon(fit);
    terminal.loadAddon(serializer);
    let search;
    let host = false, active = false, backgroundReplies = false, replying = false;
    let draftOpen = false;
    let sharedViewport = false, followSharedCursor = false;
    let imageAddon, imageQueryHandlers = [], previousImageID = 0;
    // Only the host answers a terminal application's capability/position queries.
    // Both renderers continue to receive the same bytes and accept real keystrokes.
    function handleHostQuery() {
        if (!host) return true;
        if (!active && backgroundReplies) {
            // Let xterm's built-in parser answer this query during the same turn.
            // Key, paste, and composition events remain disabled between queries.
            replying = true;
            terminal.options.disableStdin = false;
            queueMicrotask(() => {
                replying = false;
                terminal.options.disableStdin = !active;
            });
        }
        return false;
    }
    for (const id of [
        {final: "c"}, {prefix: ">", final: "c"}, {final: "n"}, {prefix: "?", final: "n"},
        {intermediates: "$", final: "p"}, {prefix: "?", intermediates: "$", final: "p"}
    ]) terminal.parser.registerCsiHandler(id, handleHostQuery);
    terminal.parser.registerDcsHandler({intermediates: "$", final: "q"}, handleHostQuery);
    for (const osc of [4, 10, 11, 12]) {
        terminal.parser.registerOscHandler(osc, data => data.split(";").includes("?") && handleHostQuery());
    }
    // A remote terminal program may emit clipboard and hyperlink escape sequences.
    terminal.parser.registerOscHandler(52, () => true);
    terminal.parser.registerOscHandler(8, () => true);
    // Window titles (OSC 0 / 2) are display hints for the local Mac sidebar.
    // Leave the foreground process name and the shared tab catalog alone.
    terminal.onTitleChange(value => {
        if (host) notify({type: "windowTitle", value: value.length <= 512 ? value : ""});
    });
    // Only the PTY owner answers and tracks Program Status. Viewers get a
    // catalog, so replaying a snapshot can never trigger a second alert.
    terminal.parser.registerOscHandler(7501, body => {
        if (host && body.length <= 4087) {
            if (body.trim() === "?") input(encoder.encode("\x1b]7501;?\x1b\\"), true);
            else notify({type: "programStatus", value: body});
        }
        return true;
    });
    terminal.parser.registerOscHandler(133, body => {
        if (host && (body === "A" || body.startsWith("A;"))) notify({type: "programPrompt"});
        return false;
    });
    terminal.parser.registerEscHandler({final: "c"}, () => {
        if (host) {
            notify({type: "windowTitle", value: ""});
            notify({type: "programStatus", value: "state=clear"});
        }
        return false;
    });
    const panel = document.getElementById("terminal");
    const viewport = document.createElement("div");
    viewport.className = "terminal-viewport";
    panel.append(viewport);
    terminal.open(viewport);
    function setInlineImages(enabled) {
        if (enabled === Boolean(imageAddon)) return;
        if (!enabled) {
            // Buffer cells retain their image IDs even after the add-on is disposed.
            previousImageID = imageAddon._storage._lastId;
            imageQueryHandlers.forEach(handler => handler.dispose());
            imageQueryHandlers = [];
            imageAddon.dispose();
            imageAddon = undefined;
            return;
        }
        imageAddon = new ImageAddon.ImageAddon({
            iipSupport: false, enableSizeReports: false, showPlaceholder: false,
            pixelLimit: 2_000_000, sixelSizeLimit: 2 * 1024 * 1024, storageLimit: 8
        });
        terminal.loadAddon(imageAddon);
        imageAddon._storage._lastId = imageAddon._storage._lowestId = previousImageID;
        // Register last so the host-only reply policy also covers the add-on's handlers.
        imageQueryHandlers = [
            terminal.parser.registerCsiHandler({final: "c"}, handleHostQuery),
            terminal.parser.registerCsiHandler({prefix: "?", final: "S"}, handleHostQuery)
        ];
    }
    // xterm brackets pasted text as is. An ESC inside it could end the bracket
    // early, and zsh drops the bracket at a Ctrl-C; either way the shell would
    // run the rest as typed input. Keep only tab and line breaks of the controls.
    const pasteText = text => terminal.modes.bracketedPasteMode
        ? text.replace(/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f]/g, "") : text;
    // A native system/keyboard paste reaches xterm as a trusted DOM event.
    // Native accessory and menu actions call terminal.paste directly.
    viewport.addEventListener("paste", event => {
        const text = event.clipboardData?.getData("text/plain");
        if (text && pasteText(text) !== text) {
            // Keep the original text from xterm's own paste listeners.
            event.preventDefault();
            event.stopPropagation();
            if (active) terminal.paste(pasteText(text));
        }
        if (!event.isTrusted || !active || host || !viewportActive || draftOpen ||
            !panel.classList.contains("phone-input")) return;
        if (text) notify({type: "systemPaste", text});
    }, true);
    const webLinks = installTerminalWebLinks(terminal, () => cellSize(), canOpenLinkWithMouse);
    function openLink(link) {
        if (link.startsWith("/")) notify({type: "openSharedPath", path: link});
        else notify({type: "openURL", url: link});
    }
    let pressedLink, ownsApplicationMousePress = false;
    let previouslySelected = false;
    terminal.onSelectionChange(() => {
        const selected = terminal.hasSelection();
        if (selected) {
            followSharedCursor = false;
            stopTerminalMomentum();
        }
        if (selected !== previouslySelected) {
            previouslySelected = selected;
            notify({type: "selection", selected});
        }
    });
    terminal.textarea.setAttribute("autocapitalize", "none");
    terminal.textarea.setAttribute("autocorrect", "off");
    terminal.textarea.setAttribute("spellcheck", "false");
    terminal.textarea.setAttribute("aria-label", label("terminal.mac.title"));
    function showKeyboard() {
        if (!active) return;
        terminal.focus();
    }
    function reopenKeyboard() {
        if (!active) return;
        // A readonly or previously dismissed textarea can still have DOM focus.
        if (document.activeElement === terminal.textarea) terminal.blur();
        terminal.focus();
    }
    const doubleTapInterval = 350;
    const reportsMouse = () => terminal.modes.mouseTrackingMode !== "none";
    function canOpenLinkWithMouse(event) {
        return !host && viewportActive && !draftOpen && !event.shiftKey && !event.ctrlKey && !event.altKey &&
            (!active || !reportsMouse() || event.metaKey);
    }
    let touchStart, previousPasteTap, touchWheelPan, momentumFrame = null, ignoreTouchClickUntil = 0;
    function suppressTouchClick(event) {
        if (event.cancelable) event.preventDefault();
        ignoreTouchClickUntil = performance.now() + 500;
    }
    const selection = installTerminalSelection({
        terminal, panel, viewport, cellSize: () => cellSize(),
        canSelect: () => viewportActive && !draftOpen,
        cancelPan: cancelTerminalPan, panViewport: panTerminalViewport,
        copy: text => notify({type: "copySelection", text})
    });
    panel.addEventListener("pointerdown", event => {
        if (event.pointerType === "mouse") ignoreTouchClickUntil = 0;
    }, true);
    panel.addEventListener("mousedown", event => {
        pressedLink = undefined;
        if (panel.classList.contains("phone-input") && performance.now() < ignoreTouchClickUntil) {
            event.preventDefault();
            event.stopImmediatePropagation();
            return;
        }
        if (event.isTrusted && event.button === 0 && canOpenLinkWithMouse(event) && !hasSelectedText()) {
            pressedLink = webLinks.at(event.clientX, event.clientY);
        }
        // Keep the down, drag and up for a viewer link out of the application.
        ownsApplicationMousePress = Boolean(pressedLink) && reportsMouse();
        if (ownsApplicationMousePress) {
            event.preventDefault();
            event.stopImmediatePropagation();
        }
    }, true);
    document.addEventListener("mousemove", event => {
        if (ownsApplicationMousePress && event.buttons & 1) event.stopImmediatePropagation();
    }, true);
    document.addEventListener("mouseup", event => {
        if (event.button !== 0 || !ownsApplicationMousePress) return;
        ownsApplicationMousePress = false;
        event.preventDefault();
        event.stopImmediatePropagation();
    }, true);
    window.addEventListener("blur", () => { pressedLink = undefined; ownsApplicationMousePress = false; });
    panel.addEventListener("click", event => {
        if (panel.classList.contains("phone-input") && performance.now() < ignoreTouchClickUntil) return;
        const link = pressedLink;
        pressedLink = undefined;
        if (link && event.isTrusted && event.detail === 1 && !host && viewportActive && !draftOpen &&
            !hasSelectedText() && link === webLinks.at(event.clientX, event.clientY)) {
            openLink(link);
            return;
        }
        if (active && viewportActive && !draftOpen && !panel.classList.contains("phone-input")) showKeyboard();
    });
    function hasSelectedText() {
        return terminal.hasSelection() || window.getSelection()?.isCollapsed === false;
    }
    function sendTouchClick(point) {
        // Use xterm's cell and pixel coordinates and its negotiated mouse encoding.
        const core = terminal._core;
        const screen = core.screenElement;
        const bounds = screen.getBoundingClientRect();
        if (point.clientX < bounds.left || point.clientX >= bounds.right ||
            point.clientY < bounds.top || point.clientY >= bounds.bottom) return;
        const coords = core._mouseService.getMouseReportCoords(point, screen);
        if (!coords) return;
        const click = {...coords, button: 0, ctrl: false, alt: false, shift: false};
        core.coreMouseService.triggerMouseEvent({...click, action: 1});
        core.coreMouseService.triggerMouseEvent({...click, action: 0});
    }
    document.addEventListener("touchstart", event => {
        if (!panel.contains(event.target)) previousPasteTap = null;
    }, {capture: true, passive: true});
    panel.addEventListener("touchstart", event => {
        const point = event.touches[0];
        const braking = stopTerminalMomentum();
        ignoreTouchClickUntil = braking ? performance.now() + 500 : 0;
        touchStart = event.touches.length === 1 && !hasSelectedText()
            ? {id: point.identifier, x: point.clientX, y: point.clientY, time: event.timeStamp, wheelMode: applicationWheelMode(),
               pan: null, braking, previousPasteTap, link: webLinks.at(point.clientX, point.clientY)}
            : null;
        previousPasteTap = null;
    }, {capture: true, passive: true});
    panel.addEventListener("touchmove", event => {
        if (!touchStart) return;
        const point = event.touches[0];
        if (event.touches.length !== 1 || point.identifier !== touchStart.id) {
            touchStart = null;
            return;
        }
        const dx = Math.abs(point.clientX - touchStart.x);
        const dy = Math.abs(point.clientY - touchStart.y);
        if (Math.max(dx, dy) >= 12) touchStart.moved = true;
        if (!touchStart.pan && !hasSelectedText() &&
            event.timeStamp - touchStart.time < 500 && Math.max(dx, dy) >= 12) {
            const axis = dx >= dy ? "x" : "y";
            if (sharedOverflow(axis) || (axis === "y" && panel.classList.contains("phone-input"))) {
                const position = axis === "x" ? -touchStart.x : -touchStart.y;
                touchStart.pan = {axis, position, x: touchStart.x, y: touchStart.y,
                                  wheelMode: axis === "y" ? touchStart.wheelMode : null, wheelPixels: 0,
                                  samples: [{position, time: touchStart.time}],
                                  direction: 0, lastMovement: touchStart.time};
                historyScrollPixels = 0;
            }
        }
        if (touchStart.pan) {
            moveTerminalTouch(touchStart.pan, point, event.timeStamp);
            if (event.cancelable) event.preventDefault();
            return;
        }
        if (dy >= 12 && dy > dx) touchStart = null;
    }, {capture: true, passive: false});
    panel.addEventListener("touchcancel", cancelTerminalPan, {capture: true, passive: true});
    panel.addEventListener("touchend", event => {
        const start = touchStart;
        touchStart = null;
        const point = event.changedTouches[0];
        if (!start || !point || point.identifier !== start.id || event.touches.length !== 0) return;
        const dx = point.clientX - start.x;
        const dy = point.clientY - start.y;
        const tapped = Math.hypot(dx, dy) < 12;
        if (start.pan || (start.braking && tapped)) {
            suppressTouchClick(event);
            if (start.pan && !hasSelectedText()) {
                moveTerminalTouch(start.pan, point, event.timeStamp);
                startTerminalMomentum(start.pan, event.timeStamp);
            }
            return;
        }
        const elapsed = event.timeStamp - start.time;
        if (host || hasSelectedText() || !panel.classList.contains("phone-input")) return;
        if (!start.moved && tapped && elapsed < doubleTapInterval && viewportActive && !draftOpen && paneFocused) {
            const buffer = terminal.buffer.active;
            if (active && reportsMouse() && buffer.viewportY === buffer.baseY) {
                suppressTouchClick(event);
                sendTouchClick(point);
            } else if (event.isTrusted && start.link && start.link === webLinks.at(point.clientX, point.clientY)) {
                suppressTouchClick(event);
                openLink(start.link);
            } else if (active) {
                suppressTouchClick(event);
                const previous = start.previousPasteTap;
                if (previous && event.timeStamp - previous.time <= doubleTapInterval &&
                    Math.hypot(point.clientX - previous.x, point.clientY - previous.y) <= 24) {
                    if (event.isTrusted) notify({type: "doubleTapPaste"});
                } else {
                    previousPasteTap = {x: point.clientX, y: point.clientY, time: event.timeStamp};
                }
            }
        } else if (active && !sharedOverflow("x") && elapsed <= 600 &&
                   Math.abs(dx) >= 55 && Math.abs(dx) >= 1.5 * Math.abs(dy)) {
            notify({type: "switchTab", forward: dx < 0});
        }
    }, {capture: true, passive: false});

    function input(bytes, isReply = false) {
        if ((!isReply && (!active || draftOpen)) || !bytes.length) return;
        if (!isReply && !touchWheelPan) {
            stopTerminalMomentum();
            if (sharedViewport) {
                followSharedCursor = true;
                scheduleSharedReveal();
            }
        }
        for (let start = 0; start < bytes.length; start += 1024) {
            const slice = bytes.subarray(start, start + 1024);
            notify({type: isReply ? "reply" : "input", value: btoa(String.fromCharCode(...slice))});
        }
    }
    const encoder = new TextEncoder();
    const keys = document.getElementById("keys");
    const modifiers = {ctrl: false, alt: false, shift: false};
    const keyboardRoot = document.getElementById("terminal-keyboard");
    const customModifierNames = {Ctrl: "ctrl", Alt: "alt", Shift: "shift"};
    function latchedModifierNames() {
        return new Set(Object.keys(customModifierNames).filter(name => modifiers[customModifierNames[name]]));
    }
    function paintTerminalKeyModifiers() {
        const held = new Set([...keyboardTouches.held(), ...definitionTouches.heldModifiers()]);
        window.TerminalKeyboardLayout.paintShiftLabels(keyboardRoot, held.has("Shift") || Boolean(modifiers.shift));
        const locked = new Set(Object.keys(customModifierNames).filter(name => modifiers[customModifierNames[name]] === "locked"));
        JikaKeyboardDefinition.paintLabels(keyboardRoot, new Set([...held, ...latchedModifierNames()]), locked);
        for (const button of keyboardRoot.querySelectorAll("[data-definition-modifier]")) {
            const name = JikaKeyboardDefinition.modifierNames[button.dataset.definitionModifier];
            const mode = modifiers[customModifierNames[name]];
            button.setAttribute("aria-pressed", String(Boolean(mode) || held.has(name)));
            button.dataset.locked = String(mode === "locked");
        }
        for (const button of keyboardRoot.querySelectorAll('[data-key="Shift"],[data-key="Ctrl"],[data-key="Alt"]')) {
            const name = button.dataset.key;
            const mode = modifiers[customModifierNames[name]];
            button.setAttribute("aria-pressed", String(Boolean(mode) || held.has(name)));
            button.dataset.locked = String(mode === "locked");
            if (button.dataset.down === "Alt") {
                button.dataset.downPressed = String(Boolean(modifiers.alt) || held.has("Alt"));
                button.dataset.downLocked = String(modifiers.alt === "locked");
            }
        }
    }
    let keyEvent;
    let lastModifier, lastTapTime = -Infinity;
    function setModifier(key, mode) {
        modifiers[key] = mode;
        if (usesSharedKeyboard && paneFocused && (key === "ctrl" || key === "alt")) {
            notify({type: "accessoryModifiers", ctrl: modifiers.ctrl || "", alt: modifiers.alt || ""});
        }
        paintTerminalKeyModifiers();
        const button = keys.querySelector('[data-key="' + key + '"]');
        if (!button) return;
        const name = key === "ctrl" ? "Control" : "Alt";
        button.setAttribute("aria-pressed", String(Boolean(mode)));
        button.dataset.locked = String(mode === "locked");
        button.setAttribute("aria-label", name + (mode === "locked" ? label("keyboard.modifier.locked.suffix") : mode === "once" ? label("keyboard.modifier.once.suffix") : ""));
    }
    function tapModifier(key, withShortcuts = true) {
        const now = performance.now();
        const doubleTap = modifiers[key] === "once" && lastModifier === key && now - lastTapTime <= 350;
        setModifier(key, doubleTap ? "locked" : modifiers[key] ? false : "once");
        lastModifier = key;
        lastTapTime = now;
        if (key === "ctrl" && withShortcuts) showShortcuts(modifiers.ctrl === "once", ctrlButton);
    }
    function finishKeystroke() {
        lastModifier = null;
        for (const key of Object.keys(modifiers)) {
            if (modifiers[key] === "once") setModifier(key, false);
        }
        if (!shortcutList.hidden) showShortcuts(false);
    }
    function resetModifiers() {
        keyEvent = null;
        lastModifier = null;
        cancelTerminalKeyTouches();
        for (const key of Object.keys(modifiers)) setModifier(key, false);
    }
    function modifiedKey(value, ctrl = modifiers.ctrl, alt = modifiers.alt) {
        if (!ctrl && !alt) return value;
        // Ctrl changes a navigation key's CSI parameter; touch Alt (Meta) prefixes the resulting key.
        const seq = /^(?:\x1b\[|\x1bO)(\d*)(?:;(\d+))?([ABCDHFPQRS~])$/.exec(value);
        const hasMeta = value.length === 2 && value.startsWith("\x1b");
        let char = hasMeta ? value[1] : value;
        if (seq && ctrl) {
            const mask = (Number(seq[2] || 1) - 1) | 4;
            char = "\x1b[" + (seq[1] || "1") + ";" + (mask + 1) + seq[3];
        } else if (ctrl && char.length === 1 && char.charCodeAt(0) <= 127) {
            const code = char.toUpperCase().charCodeAt(0);
            if (code >= 64 && code <= 95) char = String.fromCharCode(code & 31);
            else if (char === " " || char === "2") char = "\x00";
            else if (char >= "3" && char <= "7") char = String.fromCharCode(27 + Number(char) - 3);
            else if (char === "?" || char === "8") char = "\x7f";
            else if (char === "\x7f") char = "\x08";
        }
        return alt || hasMeta ? "\x1b" + char : char;
    }
    // xterm emits physical keys and iOS insertText through onData, alongside
    // paste, IME commits and terminal reports. Only modify a live keystroke.
    function rememberKey(event) {
        if ((modifiers.ctrl || modifiers.alt) && !event.isComposing && !event.metaKey &&
            !event.getModifierState?.("AltGraph")) keyEvent = event;
    }
    const textarea = terminal.textarea;
    const compositionView = terminal.element.querySelector(".composition-view");
    const compositionSegments = new Intl.Segmenter(undefined, {granularity: "grapheme"});
    let compositionCellWidth;
    function alignComposition() {
        if (!compositionView.classList.contains("active")) return;
        if (panel.classList.contains("phone-input")) {
            // iOS also uses its native text input to display marked text.
            textarea.style.setProperty("--ime-font-family", terminal.options.fontFamily);
            textarea.style.setProperty("--ime-font-size", terminal.options.fontSize + "px");
        }
        const {width} = cellSize();
        if (!width || (compositionView.firstElementChild && compositionCellWidth === width)) return;
        const text = compositionView.textContent;
        if (!text) return;
        // xterm replaces the overlay text on compositionupdate. Give its glyphs
        // the same advances as the buffer without changing the text that the IME commits.
        const fragment = document.createDocumentFragment();
        const unicode = terminal._core.unicodeService;
        for (const {segment} of compositionSegments.segment(text)) {
            const glyph = document.createElement("span");
            glyph.textContent = segment;
            glyph.style.width = (width * unicode.getStringCellWidth(segment)) + "px";
            fragment.append(glyph);
        }
        compositionView.replaceChildren(fragment);
        compositionCellWidth = width;
        // WebKit positions the IME using the textarea's rectangle.
        textarea.style.width = Math.max(compositionView.getBoundingClientRect().width, 1) + "px";
    }
    textarea.addEventListener("compositionstart", alignComposition);
    textarea.addEventListener("compositionupdate", alignComposition);
    terminal.onRender(alignComposition);

    // WebKit can commit text while a key is down without firing keypress.
    // xterm ignores composed insertText in that interval. Take the committed
    // text before the textarea changes, unless xterm already sent this key.
    let composingOnPhone = false;
    // The iOS keyboard only repeats Backspace while its focused editor has
    // something to erase. xterm sends DEL and cancels the edit. This local
    // space keeps the native key repeating without entering the terminal.
    function preparePhoneBackspace() {
        if (active && !host && !composingOnPhone &&
            panel.classList.contains("phone-input") && !textarea.value) {
            textarea.value = " ";
            textarea.setSelectionRange(1, 1);
        }
    }
    textarea.addEventListener("focus", preparePhoneBackspace);
    textarea.addEventListener("compositionstart", () => {
        composingOnPhone = active && !host && panel.classList.contains("phone-input");
    }, true);
    textarea.addEventListener("compositionend", () => { composingOnPhone = false; }, true);
    let pendingPhoneKey = null;
    function clearPhoneKey() { pendingPhoneKey = null; }
    textarea.addEventListener("keydown", event => {
        // Return, paste or an input method may have emptied the helper since focus.
        if ((event.key === "Backspace" || event.keyCode === 8) &&
            !event.isComposing && event.keyCode !== 229) preparePhoneBackspace();
        clearPhoneKey();
        if (active && !host && panel.classList.contains("phone-input") && !event.isComposing &&
            !event.ctrlKey && !event.altKey && !event.metaKey && event.key !== "Dead") {
            pendingPhoneKey = {emitted: null};
        }
    }, true);
    for (const name of ["keyup", "blur", "compositionstart", "compositionend"]) {
        textarea.addEventListener(name, clearPhoneKey, true);
    }
    terminal.onKey(({key, domEvent}) => {
        // xterm clears its textarea before reporting Return and Ctrl+C.
        if (key === "\r" || key === "\x03") preparePhoneBackspace();
        if (pendingPhoneKey) pendingPhoneKey.emitted = key;
        rememberKey(domEvent);
    });
    textarea.addEventListener("beforeinput", event => {
        if (!active || composingOnPhone || !pendingPhoneKey || !event.cancelable || event.defaultPrevented ||
            event.isComposing || event.inputType !== "insertText" || !/^[a-z0-9]+$/i.test(event.data ?? "")) return;
        event.preventDefault();
        const alreadySent = pendingPhoneKey.emitted === event.data;
        pendingPhoneKey.emitted = null;
        keyEvent = null;
        if (alreadySent) return;
        if (event.data.length === 1) rememberKey(event);
        terminal.input(event.data, true);
    });
    panel.addEventListener("input", event => {
        // Leave marked text in the textarea for xterm's compositionend handler.
        // An insertText during composition can describe the entire revised phrase.
        if (composingOnPhone && event.target === textarea && event.inputType === "insertText") {
            event.stopPropagation();
            return;
        }
        if (event.target === terminal.textarea && event.inputType === "insertText" && event.data?.length === 1) {
            rememberKey(event);
        }
    }, true);
    terminal.onData(text => {
        const event = keyEvent;
        keyEvent = null;
        if (!host && (text === "\x1b[I" || text === "\x1b[O")) return;
        if (!host && !replying && event && event.eventPhase !== Event.NONE &&
            (event.type !== "input" || text === event.data) && /^[\x00-\x7f]+$/.test(text)) {
            text = modifiedKey(text);
            finishKeystroke();
        }
        input(encoder.encode(text), replying);
    });
    terminal.onBinary(text => input(Uint8Array.from(text, char => char.charCodeAt(0) & 255)));

    const keyValues = {
        escape: "\x1b", tab: "\t", backtab: "\x1b[Z", enter: "\r", backspace: "\x7f", delete: "\x1b[3~",
        space: " ", pageUp: "\x1b[5~", pageDown: "\x1b[6~", insert: "\x1b[2~",
        f1: "\x1bOP", f2: "\x1bOQ", f3: "\x1bOR", f4: "\x1bOS",
        f5: "\x1b[15~", f6: "\x1b[17~", f7: "\x1b[18~", f8: "\x1b[19~",
        f9: "\x1b[20~", f10: "\x1b[21~", f11: "\x1b[23~", f12: "\x1b[24~"
    };
    const cursorKeys = {up: "A", down: "B", right: "C", left: "D", home: "H", end: "F"};
    const keyboardButton = keys.querySelector('[data-key="keyboard"]');
    const strip = keys.querySelector(".shortcut-keys");
    const ctrlButton = strip.querySelector('[data-key="ctrl"]');
    const shortcutList = document.getElementById("shortcut-list");
    const shortcutOverlay = document.getElementById("shortcut-overlay");
    const shortcutBackdrop = document.getElementById("shortcut-backdrop");
    const catalogue = window.jikaProgrammingAccessory;
    const {setAccessoryLayout, updateReturnButtons} = makeTerminalAccessoryLayout(keys, catalogue, () => keyboardVisible, visible => {
        cancelAccessoryTouch();
        showShortcuts(false);
        for (const key of ["ctrl", "alt"]) {
            if (!visible.has(key)) setModifier(key, false);
        }
    });
    for (const shortcut of catalogue?.shortcuts ?? []) {
        const button = document.createElement("button");
        button.type = "button";
        button.dataset.control = shortcut.letter.toUpperCase();
        const chord = document.createElement("span");
        chord.className = "chord";
        chord.textContent = shortcut.title;
        const meaning = document.createElement("span");
        meaning.className = "meaning";
        meaning.textContent = shortcut.description;
        button.append(chord, meaning);
        shortcutList.append(button);
    }
    function fitShortcuts() {
        if (shortcutList.hidden) return;
        // WKWebView's viewport units can include the area behind the keyboard.
        const visibleTop = window.visualViewport?.offsetTop ?? 0;
        const shared = usesSharedKeyboard && !draftOpen;
        const custom = shared || keyboardRoot.contains(paletteOpener);
        const bar = custom ? keyboardRoot : keys;
        const bottom = shared ? panel.getBoundingClientRect().bottom : bar.getBoundingClientRect().top;
        const space = Math.max(0, bottom - visibleTop);
        shortcutOverlay.style.top = visibleTop + "px";
        shortcutOverlay.style.height = space + "px";
        shortcutOverlay.classList.toggle("custom", custom);
    }
    new ResizeObserver(fitShortcuts).observe(panel);
    window.visualViewport?.addEventListener("resize", fitShortcuts);
    let paletteOpener;
    function showShortcuts(show, opener) {
        paletteOpener?.setAttribute("aria-expanded", "false");
        if (show) paletteOpener = opener;
        const returnFocus = !show && shortcutList.contains(document.activeElement);
        shortcutList.hidden = !show;
        shortcutOverlay.hidden = !show;
        if (show) opener?.setAttribute("aria-expanded", "true");
        if (returnFocus) paletteOpener?.focus({preventScroll: true});
        if (show) {
            fitShortcuts();
            shortcutList.scrollTop = 0;
            if (opener !== ctrlButton && document.activeElement === opener) shortcutList.firstElementChild?.focus({preventScroll: true});
        }
    }
    shortcutOverlay.addEventListener("pointerdown", event => event.preventDefault());
    shortcutOverlay.addEventListener("click", event => {
        if (shortcutList.hidden || !active) return;
        if (event.target === shortcutBackdrop) showShortcuts(false);
        else {
            const button = event.target.closest("button[data-control]");
            if (button) sendAccessoryKey(button);
        }
    });
    function sendAccessoryKey(button) {
        const {key, literal, control} = button.dataset;
        sendTerminalKey(key, literal, control);
    }
    function sendTerminalKey(key, literal, control, held, resolved = false, continued = false) {
        let value = literal ?? keyValues[key];
        if (control) value = String.fromCharCode(control.charCodeAt(0) - 64);
        else if (cursorKeys[key]) value = (terminal.modes.applicationCursorKeysMode ? "\x1bO" : "\x1b[") + cursorKeys[key];
        if (!value) return;
        const ctrl = held?.has("Ctrl") || (!resolved && modifiers.ctrl);
        const alt = held?.has("Alt") || (!resolved && modifiers.alt);
        terminal.input(control ? value : modifiedKey(value, ctrl, alt), true);
        if (control) setModifier("ctrl", false);
        if (!continued) finishKeystroke();
    }
    function canUseSharedKeyboard() {
        return usesSharedKeyboard && paneFocused && active && viewportActive && !draftOpen && keyboardMode === "custom";
    }
    function sendSharedKeyboardKey(name, literal, flags, fromDefinition) {
        if (!canUseSharedKeyboard() || (!name && literal === "")) return;
        const names = {leftArrow: "left", rightArrow: "right", upArrow: "up", downArrow: "down",
            returnKey: "enter"};
        const key = names[name] ?? (/^F\d+$/.test(name) ? name.toLowerCase() : name);
        if (fromDefinition && !name && literal != null) {
            terminal.input(literal, true);
            finishKeystroke();
            return;
        }
        sendDefinitionStroke(key, literal, flags, fromDefinition);
    }
    function sendDefinitionStroke(key, literal, flags, definition, continued = false) {
        const held = new Set();
        if (flags.includes("control")) held.add("Ctrl");
        if (flags.includes("option")) held.add("Alt");
        if (flags.includes("shift")) {
            if (key === "tab") key = "backtab";
            else if (key === "enter") literal = "\n";
            else if (definition && Object.hasOwn(cursorKeys, key)) { literal = "\x1b[1;2" + cursorKeys[key]; key = ""; }
            else if (definition && /^(?:f\d+|insert|delete|pageUp|pageDown)$/.test(key) && keyValues[key]) {
                literal = keyValues[key].replace(/^\x1bO([PQRS])$/, "\x1b[1;2$1")
                    .replace(/(\d+)~$/, "$1;2~");
            }
        }
        sendTerminalKey(key, literal, undefined, held, definition, continued);
    }
    const customKeyAliases = {Esc: "escape", ShiftTab: "backtab", PageUp: "pageUp", PageDown: "pageDown"};
    function sendCustomTerminalKey(key, shifted, held, opener) {
        if (key === "Shortcuts") {
            showShortcuts(shortcutList.hidden, opener);
        } else if (["Hide", "System", "OpenCustom", "OpenSystem", "Dictation", "PasswordInput", "Menu", "NumberRow"].includes(key)) {
            performTerminalKeyboardAction(key);
        } else if (Object.hasOwn(customModifierNames, key)) {
            tapModifier(customModifierNames[key], false);
        } else {
            if (modifiers.shift || held?.has("Shift")) {
                if (/^[a-z]$/.test(key)) key = key.toUpperCase();
                else if (key === "Enter") key = "\n";
                else if (key === "Tab") key = "ShiftTab";
                else if (key.length === 1 && shifted) key = shifted;
            }
            sendTerminalKey(customKeyAliases[key] ?? key.toLowerCase(), key.length === 1 ? key : undefined,
                            undefined, held);
        }
    }
    let repeatDelayMs;
    const keyboardTouches = terminalKeyboardTouches(keyboardRoot, {
        enabled: () => active && !host && viewportActive && panel.classList.contains("phone-input"),
        repeatDelayMs: () => repeatDelayMs,
        send: sendCustomTerminalKey, modifiersChanged: paintTerminalKeyModifiers
    });
    const definitionPages = JikaKeyboardDefinition.pages();
    const definitionTouches = JikaKeyboardDefinition.input(keyboardRoot, {
        enabled: () => active && !host && viewportActive && paneFocused && !usesSharedKeyboard && !draftOpen && keyboardMode === "custom",
        options: () => ({definitionTarget: "terminal"}),
        modes: latchedModifierNames,
        repeatDelayMs: () => terminalKeyboardRepeatDelayMs(repeatDelayMs),
        changedHeld: paintTerminalKeyModifiers,
        navigate(binding) {
            if (!definitionPages.navigate(binding)) return;
            resetModifiers();
            keyboardLayoutSignature = undefined;
            renderKeyboardRows();
            fitViewport();
        },
        dispatch(action, button, continued) {
            if (action.app) {
                sendCustomTerminalKey(JikaKeyboardDefinition.appKeys[action.app], undefined, undefined, button);
            } else if (action.modifier) {
                tapModifier(customModifierNames[JikaKeyboardDefinition.modifierNames[action.modifier]], false);
            } else if (action.text !== undefined) {
                if (action.text === "") return;
                terminal.input(action.text, true);
                if (!continued) finishKeystroke();
            } else {
                const flags = action.modifiers ?? [];
                const value = JikaKeyboardDefinition.terminalKey(action.key, flags.includes("shift"));
                if (!value) return false;
                sendDefinitionStroke(value.name, value.literal, flags, true, continued);
            }
        }
    });
    function cancelTerminalKeyTouches() {
        keyboardTouches.cancel();
        definitionTouches.cancel();
    }
    const {cancelAccessoryTouch, consumesClick} = installTerminalAccessoryTouch(keys, () => active, () => repeatDelayMs, key => {
        if (key === "HoldCtrl") {
            lastModifier = null;
            if (!modifiers.ctrl) setModifier("ctrl", "once");
            showShortcuts(true, ctrlButton);
        } else if (key === "PasswordInput") performTerminalKeyboardAction(key);
        else sendTerminalKey(key, key.length === 1 ? key : undefined);
    });
    window.addEventListener("pagehide", () => {
        cancelAccessoryTouch();
        cancelTerminalPan();
    });
    document.addEventListener("visibilitychange", () => {
        if (document.hidden) {
            cancelAccessoryTouch();
            cancelTerminalPan();
            showShortcuts(false);
        }
    });
    strip.addEventListener("scroll", () => {
        cancelAccessoryTouch();
        if (!shortcutList.hidden) showShortcuts(false);
    }, {passive: true});
    document.addEventListener("keydown", event => {
        if (event.key !== "Escape" || shortcutList.hidden ||
            (paletteOpener === ctrlButton && event.target === terminal.textarea)) return;
        event.preventDefault();
        event.stopPropagation();
        showShortcuts(false);
    }, true);
    const closedRow = document.getElementById("terminal-closed-keys");
    const customRows = document.getElementById("terminal-custom-keys");
    const originalInputMode = textarea.getAttribute("inputmode");
    let keyboardMode = "closed", keyboardVisible = false;
    let draftKeyboardMode = "closed", draftFooterHeight = 0;
    let focusCustomAfterDismissal = false;
    let keyboardGeometry, keyboardLayoutSignature, keyboardDefinition, keyboardDefinitionId;
    let portraitFull = false, landscapeFull = false;
    let numberRowOverride;
    let pasteFramePending = false, lastPasteFrame;

    function schedulePasteKeyFrame() {
        if (pasteFramePending || (!lastPasteFrame && !panel.classList.contains("phone-input"))) return;
        pasteFramePending = true;
        requestAnimationFrame(() => {
            pasteFramePending = false;
            const row = keys.style.display !== "none" ? keys : closedRow;
            const slot = active && viewportActive && !host && !draftOpen && panel.classList.contains("phone-input")
                ? row.querySelector('[data-key="Paste"]') : null;
            const rect = slot?.getBoundingClientRect();
            const frame = rect?.width && rect.height ? [rect.x, rect.y, rect.width, rect.height] : [0, 0, 0, 0];
            if (lastPasteFrame && frame.every((v, i) => v === lastPasteFrame[i])) return;
            lastPasteFrame = frame;
            const [x, y, width, height] = frame;
            notify({type: "pasteKeyFrame", x, y, width, height});
        });
    }

    let paneFocused = true, usesSharedKeyboard = false;
    function setPaneFocused(focused, shared = false) {
        if (focused === paneFocused && usesSharedKeyboard === shared) return;
        paneFocused = focused;
        usesSharedKeyboard = shared;
        if (!focused) {
            previousPasteTap = null;
            restorePhoneKeyboard("closed");
        }
        renderKeyboardRows();
        fitViewport();
    }

    function renderKeyboardRows() {
        const phone = paneFocused && panel.classList.contains("phone-input");
        const mode = draftOpen ? draftKeyboardMode : keyboardMode;
        // Native draft controls draw over these inert rows. Keep the normal
        // closed/system footprints, and fit custom keys to the actual native deck.
        keyboardRoot.style.height = draftOpen && mode === "custom" && draftFooterHeight > 0
            ? draftFooterHeight + "px" : "";
        // The IME can have focus with only a hardware keyboard attached. Its
        // frame, rather than a focus request, tells us when to show the accessory.
        const system = mode === "system" && (draftOpen || keyboardVisible);
        keys.style.display = phone && system && (!usesSharedKeyboard || draftOpen) ? "" : "none";
        keyboardRoot.hidden = !phone || system || (usesSharedKeyboard && !draftOpen);
        customRows.hidden = keyboardRoot.hidden || mode !== "custom";
        closedRow.hidden = keyboardRoot.hidden || mode === "custom";
        schedulePasteKeyFrame();
        if (!phone) return;
        const width = keyboardGeometry?.width ?? window.innerWidth;
        const height = keyboardGeometry?.height ?? window.innerHeight;
        const isPad = keyboardGeometry?.isPad;
        const display = keyboardGeometry?.display;
        const viewportWidth = document.documentElement.clientWidth;
        const safeInsets = keyboardGeometry?.safeInsets ?? {left: 0, right: 0, bottom: 0};
        const full = (display?.horizontal ?? (width > height)) ? landscapeFull : portraitFull;
        const signature = [width, height, isPad, viewportWidth, safeInsets.left, safeInsets.right, safeInsets.bottom,
            display?.width, display?.height, display?.aspectRatio, display?.horizontal, display?.windowHeight, display?.availableHeight,
            full, numberRowOverride?.device, numberRowOverride?.family, numberRowOverride?.orientation, numberRowOverride?.full].join("/");
        if (keyboardLayoutSignature === signature) return;
        cancelTerminalKeyTouches();
        if (!shortcutList.hidden && keyboardRoot.contains(paletteOpener)) showShortcuts(false);
        const previousPage = customRows.dataset.page;
        const previousMode = customRows.dataset.full;
        const previousDevice = customRows.dataset.device;
        const previousOrientation = customRows.dataset.orientation;
        const layout = window.TerminalKeyboardLayout.render(customRows, closedRow,
            {width, height, display, isPad, viewportWidth, safeInsets, full, numberRowOverride,
             definition: keyboardDefinition, definitionId: keyboardDefinitionId, definitionPages, definitionTarget: "terminal"});
        if (previousPage !== customRows.dataset.page || previousMode !== customRows.dataset.full ||
            previousDevice !== customRows.dataset.device || previousOrientation !== customRows.dataset.orientation) {
            resetModifiers();
        }
        notify({type: "closedRowLayout", layout: layout.closedRow});
        for (const microphone of document.querySelectorAll('[data-key="Dictation"]')) {
            microphone.dataset.hold = "PasswordInput";
            microphone.setAttribute("aria-description", label("keyboard.password.input.hold"));
        }
        keyboardLayoutSignature = signature;
        for (const button of keyboardRoot.querySelectorAll("button")) button.disabled = !active || button.hasAttribute("data-unavailable");
        paintTerminalKeyModifiers();
    }

    function setKeyboardGeometry(width, height, left, right, bottom, isPad, display) {
        keyboardGeometry = {width, height, isPad, display, safeInsets: {left, right, bottom}};
        renderKeyboardRows();
        fitViewport();
    }
    function setKeyboardDefinition(definition, id = definition?.name) {
        resetModifiers();
        if (id !== keyboardDefinitionId) {
            definitionPages.reset();
            numberRowOverride = undefined;
        }
        keyboardDefinition = definition;
        keyboardDefinitionId = id;
        keyboardLayoutSignature = undefined;
        renderKeyboardRows();
        fitViewport();
    }
    function setCustomKeyboardPreferences(vertical, horizontal, delayMs = repeatDelayMs) {
        if (numberRowOverride && (numberRowOverride.orientation === "portrait"
            ? portraitFull !== vertical : landscapeFull !== horizontal)) {
            numberRowOverride = undefined;
        }
        portraitFull = vertical;
        landscapeFull = horizontal;
        repeatDelayMs = delayMs;
        renderKeyboardRows();
    }
    window.addEventListener("resize", renderKeyboardRows);
    let lastControlsHeight;
    const controlsObserver = new ResizeObserver(() => {
        if (!panel.classList.contains("phone-input")) return;
        schedulePasteKeyFrame();
        const height = Math.ceil(keys.getBoundingClientRect().height + keyboardRoot.getBoundingClientRect().height);
        if (height !== lastControlsHeight) {
            lastControlsHeight = height;
            notify({type: "keyboardControlsHeight", height});
        }
    });
    controlsObserver.observe(keys);
    controlsObserver.observe(keyboardRoot);
    controlsObserver.observe(panel);

    function updatePhoneInputMode() {
        if (panel.classList.contains("phone-input") && keyboardMode !== "system") textarea.setAttribute("inputmode", "none");
        else if (originalInputMode === null) textarea.removeAttribute("inputmode");
        else textarea.setAttribute("inputmode", originalInputMode);
    }

    function restorePhoneKeyboard(next, physicalKeyboard = false, resuming = false) {
        // Only resume the keyboard that still owns input when a draft closes.
        if (resuming && (next !== keyboardMode || (next === "closed" && !physicalKeyboard))) return;
        // WebKit can keep the IME onscreen when blur and focus happen in one
        // gesture. Return hardware input to xterm after UIKit reports the hide.
        focusCustomAfterDismissal = next === "custom" && keyboardVisible;
        if (next !== keyboardMode) {
            previousPasteTap = null;
            if (!keyboardDefinition) numberRowOverride = undefined;
            cancelTerminalKeyTouches();
            cancelAccessoryTouch();
            showShortcuts(false);
            resetModifiers();
        }
        keyboardMode = next;
        updatePhoneInputMode();
        renderKeyboardRows();
        if (focusCustomAfterDismissal || (next === "closed" && !physicalKeyboard)) terminal.blur();
        else reopenKeyboard();
    }

    function performTerminalKeyboardAction(name) {
        if (!active || draftOpen || !panel.classList.contains("phone-input")) return;
        if (name === "Dictation" || name === "PasswordInput") {
            if (host || !viewportActive) return;
            cancelAccessoryTouch();
            resetModifiers();
            showShortcuts(false);
            notify({type: name === "Dictation" ? "dictationDraft" : "passwordInput",
                    systemKeyboard: keyboardMode === "system" && keyboardVisible});
            return;
        }
        if (name === "Menu") {
            notify({type: "terminalMenu"});
            return;
        }
        if (name === "NumberRow" && keyboardMode === "custom") {
            // This choice belongs to the open layout. The settings menu owns the saved defaults.
            definitionPages.reset();
            resetModifiers();
            const {device, family, orientation, full} = customRows.dataset;
            numberRowOverride = {device, family, orientation, full: full !== "true"};
            renderKeyboardRows();
            return;
        }
        const next = {OpenCustom: "custom", OpenSystem: "system", System: "system", Hide: "closed"}[name];
        if (!next) return;
        restorePhoneKeyboard(next);
        notify({type: "keyboardPreference", mode: next, visible: next !== "closed"});
    }

    function setKeyboardVisible(visible) {
        keyboardVisible = visible;
        if (!visible && focusCustomAfterDismissal) {
            focusCustomAfterDismissal = false;
            if (active && keyboardMode === "custom") showKeyboard();
        }
        renderKeyboardRows();
        updateReturnButtons();
        keyboardButton.setAttribute("aria-label", label(visible ? "keyboard.hide" : "keyboard.show"));
        keyboardButton.setAttribute("aria-pressed", String(visible));
    }
    keys.addEventListener("pointerdown", event => {
        if (event.target.closest("button") !== keyboardButton || keyboardVisible) event.preventDefault();
    });
    keys.addEventListener("click", event => {
        const button = event.target.closest("button");
        if (!active || button?.disabled) return;
        if (!button || button.hidden) return;
        if (consumesClick(event, button)) return;
        const {key, control} = button.dataset;
        if (key !== "ctrl" && key !== "alt") lastModifier = null;
        if (key === "shortcuts") {
            showShortcuts(shortcutList.hidden, button);
            return;
        }
        if (control && shortcutList.hidden) return;
        if (key === "ctrl" || key === "alt") {
            tapModifier(key);
            return;
        }
        if (key === "keyboard") {
            performTerminalKeyboardAction(keyboardVisible ? "Hide" : "OpenSystem");
            return;
        }
        if (key === "OpenCustom" || key === "Dictation") {
            performTerminalKeyboardAction(key);
            return;
        }
        sendAccessoryKey(button);
    });

    let lastGridReport = "", lastCols = 0, lastRows = 0, fixedGrid = null, viewportActive = true;
    let hostCell = null;
    let preferredFontSize = defaultFontSize;
    let requestedHostSize = "";
    let unobscuredViewport;
    let historyScrollPixels = 0;
    let pendingSearchReveal = false, sharedRevealFrame = 0;

    const cellSize = () => terminal._core._renderService.dimensions.css.cell;
    function scrollGutter() { return terminal.options.scrollback === 0 ? 0 : (terminal.options.overviewRuler?.width || 14); }

    function sharedOverflow(axis) {
        if (!sharedViewport) return false;
        return axis === "x" ? viewport.scrollWidth > viewport.clientWidth : viewport.scrollHeight > viewport.clientHeight;
    }

    function applicationWheelMode() {
        const buffer = terminal.buffer.active;
        if (!active || !viewportActive || draftOpen || buffer.viewportY !== buffer.baseY) return null;
        const mode = terminal.modes.mouseTrackingMode;
        if (mode === "vt200" || mode === "drag" || mode === "any") return mode;
        // In a fitting alternate screen, xterm also supports apps which use its
        // ordinary wheel-to-cursor behavior (the same path as a Mac trackpad).
        return mode === "none" && buffer.type === "alternate" && !sharedOverflow("y") ? "alternate" : null;
    }

    function dispatchTouchWheel(pan, distance) {
        if (!distance) return;
        let steps = 1, delta = distance, deltaMode = WheelEvent.DOM_DELTA_PIXEL;
        if (pan.wheelMode) {
            if (pan.wheelMode !== applicationWheelMode()) return;
            const height = cellSize().height;
            if (!(height > 0)) return;
            if (Math.sign(distance) !== Math.sign(pan.wheelPixels)) pan.wheelPixels = 0;
            pan.wheelPixels += distance;
            const lines = Math.trunc(pan.wheelPixels / height);
            pan.wheelPixels -= lines * height;
            // One line-mode event is one physical notch. Bound bursts after a
            // delayed touch sample so a TUI won't keep scrolling on stale input.
            steps = Math.min(6, Math.abs(lines));
            delta = Math.sign(lines);
            deltaMode = WheelEvent.DOM_DELTA_LINE;
        }
        touchWheelPan = pan;
        try {
            for (let i = 0; i < steps; i++) {
                terminal.element.dispatchEvent(new WheelEvent("wheel", {
                    bubbles: true, cancelable: true, clientX: pan.x, clientY: pan.y, deltaMode,
                    deltaX: pan.axis === "x" ? delta : 0, deltaY: pan.axis === "y" ? delta : 0
                }));
            }
        } finally {
            touchWheelPan = null;
        }
    }

    function moveTerminalTouch(pan, point, time) {
        const position = pan.axis === "x" ? -point.clientX : -point.clientY;
        const previous = pan.samples.at(-1);
        const delta = position - pan.position;
        pan.position = position;
        dispatchTouchWheel(pan, delta);
        if (time <= previous.time) return;
        if (delta) {
            const direction = Math.sign(delta);
            if (direction !== pan.direction) pan.samples = [previous];
            pan.direction = direction;
            pan.lastMovement = time;
        }
        pan.samples.push({position, time});
        // Keep a recent segment, including its leading sample for a slow drag.
        while (pan.samples.length > 2 && (pan.samples[1].time < time - 100 || pan.samples.length > 16)) {
            pan.samples.shift();
        }
    }

    function stopTerminalMomentum() {
        if (momentumFrame === null) return false;
        cancelAnimationFrame(momentumFrame);
        momentumFrame = null;
        return true;
    }

    function cancelTerminalPan() {
        previousPasteTap = null;
        if (touchStart?.pan) ignoreTouchClickUntil = performance.now() + 500;
        touchStart = null;
        stopTerminalMomentum();
    }

    terminal.buffer.onBufferChange(cancelTerminalPan);
    let lastMouseMode = terminal.modes.mouseTrackingMode;
    terminal._core.coreMouseService.onProtocolChange(() => {
        const mode = terminal.modes.mouseTrackingMode;
        if (mode !== lastMouseMode) cancelTerminalPan();
        lastMouseMode = mode;
    });

    function canPanTerminal({axis, wheelMode}, direction) {
        if (wheelMode) return wheelMode === applicationWheelMode();
        if (axis === "x") {
            return sharedOverflow("x") && (direction < 0 ? viewport.scrollLeft > 0 :
                viewport.scrollLeft + viewport.clientWidth < viewport.scrollWidth - 0.5);
        }
        const buffer = terminal.buffer.active;
        if (direction < 0 ? buffer.viewportY > 0 : buffer.viewportY < buffer.baseY) return true;
        return sharedOverflow("y") && (direction < 0 ? viewport.scrollTop > 0 :
            viewport.scrollTop + viewport.clientHeight < viewport.scrollHeight - 0.5);
    }

    function startTerminalMomentum(pan, releasedAt) {
        const {samples, lastMovement} = pan;
        const first = samples[0];
        const last = samples.at(-1);
        const duration = releasedAt - first.time;
        if (duration < 12 || releasedAt - lastMovement > 90) return;
        let velocity = Math.max(-7, Math.min(7, (last.position - first.position) / duration));
        if (Math.abs(velocity) < 0.12) return;
        const direction = Math.sign(velocity);
        const timeConstant = pan.wheelMode ? 220 : 330;
        const start = performance.now();
        let previous = start;
        const coast = now => {
            momentumFrame = null;
            if (!viewportActive || document.hidden || hasSelectedText() || now - start > 2200 ||
                !canPanTerminal(pan, direction)) return;
            const elapsed = Math.min(50, Math.max(0, now - previous));
            previous = Math.max(previous, now);
            const nextVelocity = velocity * Math.exp(-elapsed / timeConstant);
            const distance = (velocity - nextVelocity) * timeConstant;
            dispatchTouchWheel(pan, distance);
            velocity = nextVelocity;
            if (Math.abs(velocity) >= 0.025) momentumFrame = requestAnimationFrame(coast);
        };
        if (canPanTerminal(pan, direction)) momentumFrame = requestAnimationFrame(coast);
    }

    function panTerminalViewport(dx, dy) {
        followSharedCursor = false;
        pendingSearchReveal = false;
        if (sharedViewport && dx) viewport.scrollLeft += dx;
        if (!dy) return;
        const buffer = terminal.buffer.active;
        // At the history/active-screen boundary, scroll through the retained
        // lines before continuing down through the oversized active grid.
        if (sharedViewport && (dy < 0 || buffer.viewportY === buffer.baseY)) {
            const top = viewport.scrollTop;
            viewport.scrollTop += dy;
            dy -= viewport.scrollTop - top;
        }
        if (!dy) return;
        const height = cellSize().height;
        if (!height || (dy < 0 && buffer.viewportY === 0) || (dy > 0 && buffer.viewportY === buffer.baseY)) {
            historyScrollPixels = 0;
            return;
        }
        if (Math.sign(dy) !== Math.sign(historyScrollPixels)) historyScrollPixels = 0;
        historyScrollPixels += dy;
        const lines = Math.trunc(historyScrollPixels / height);
        if (lines) {
            historyScrollPixels -= lines * height;
            terminal.scrollLines(lines);
        }
    }

    viewport.addEventListener("wheel", event => {
        if (touchWheelPan) {
            // Application wheels continue to xterm, which encodes the mouse
            // report at the original touch position. Local wheels use pixels.
            if (!touchWheelPan.wheelMode) {
                event.preventDefault();
                event.stopPropagation();
                panTerminalViewport(event.deltaX, event.deltaY);
            } else {
                followSharedCursor = pendingSearchReveal = false;
            }
            return;
        }
        stopTerminalMomentum();
        // Keep xterm's wheel and mouse-reporting behavior when the fixed grid fits.
        const horizontal = Math.abs(event.deltaX) > Math.abs(event.deltaY);
        if (!sharedOverflow(horizontal ? "x" : "y") || !event.cancelable || event.ctrlKey) return;
        if (active && terminal.element.classList.contains("enable-mouse-events") && !event.shiftKey) return;
        event.preventDefault();
        event.stopPropagation();
        const unit = event.deltaMode === 2 ? (horizontal ? viewport.clientWidth : viewport.clientHeight)
                   : event.deltaMode === 1 ? cellSize().height : 1;
        panTerminalViewport(horizontal ? event.deltaX * unit : 0, horizontal ? 0 : event.deltaY * unit);
    }, {capture: true, passive: false});

    viewport.addEventListener("pointerdown", event => {
        if (event.pointerType !== "touch") stopTerminalMomentum();
        if (sharedViewport && event.target === viewport) followSharedCursor = false;
    });

    function revealSharedCell(column, row) {
        const {width, height} = cellSize();
        if (!width || !height || column < 0 || row < 0 || row >= terminal.rows) return;
        const left = width * Math.min(column, terminal.cols - 1);
        const top = height * row;
        if (left < viewport.scrollLeft) viewport.scrollLeft = left;
        else if (left + width > viewport.scrollLeft + viewport.clientWidth) viewport.scrollLeft = left + width - viewport.clientWidth;
        if (top < viewport.scrollTop) viewport.scrollTop = top;
        else if (top + height > viewport.scrollTop + viewport.clientHeight) viewport.scrollTop = top + height - viewport.clientHeight;
    }

    function scheduleSharedReveal() {
        if (!viewportActive || !sharedViewport || sharedRevealFrame || (!followSharedCursor && !pendingSearchReveal)) return;
        sharedRevealFrame = requestAnimationFrame(() => {
            sharedRevealFrame = 0;
            if (!viewportActive || !sharedViewport) return;
            const buffer = terminal.buffer.active;
            if (pendingSearchReveal) {
                const result = terminal.getSelectionPosition();
                if (!result) pendingSearchReveal = false;
                else if (result.start.y >= buffer.viewportY && result.start.y < buffer.viewportY + terminal.rows) {
                    pendingSearchReveal = false;
                    revealSharedCell(result.start.x, result.start.y - buffer.viewportY);
                }
            } else if (followSharedCursor && buffer.viewportY === buffer.baseY) {
                revealSharedCell(buffer.cursorX, buffer.cursorY);
            }
        });
    }
    terminal.onCursorMove(scheduleSharedReveal);
    terminal.onScroll(scheduleSharedReveal);

    function stableRowsForVisibleRows(rows) {
        if ((!paneFocused && !usesSharedKeyboard) || !panel.classList.contains("phone-input") || !unobscuredViewport) return rows;
        // A shared PTY uses the one-row accessory even while a larger keyboard covers the viewer.
        const keyStyle = getComputedStyle(keyboardRoot);
        const closedStyle = getComputedStyle(closedRow);
        const panelStyle = getComputedStyle(panel);
        const cssNumber = value => parseFloat(value) || 0;
        const accessoryHeight = (cssNumber(keyStyle.getPropertyValue("--key-height")) || 44) +
            cssNumber(keyStyle.borderTopWidth) + cssNumber(closedStyle.paddingTop) + unobscuredViewport.bottomInset;
        const terminalPadding = cssNumber(panelStyle.paddingTop) + cssNumber(panelStyle.paddingBottom);
        return Math.floor((unobscuredViewport.height - (paneFocused || usesSharedKeyboard ? accessoryHeight : 0) - terminalPadding) / cellSize().height);
    }

    function applyFontMetrics(size, family) {
        if (preferredFontSize === size && terminal.options.fontFamily === family) return;
        preferredFontSize = size;
        hostCell = null;
        requestedHostSize = "";
        terminal.options.fontFamily = family;
        terminal.options.fontSize = size;
        fitViewport();
    }
    function restoreHostFont() {
        requestedHostSize = "";
        hostCell = null;
        if (terminal.options.fontSize !== preferredFontSize) terminal.options.fontSize = preferredFontSize;
    }
    function fitSharedHost() {
        // Keep reporting the Mac's natural grid to the PTY owner for when the peer detaches.
        // The displayed grid, including its wrap positions, still belongs to the peer.
        if (!hostCell) {
            const {width, height} = cellSize();
            if (!width || !height) return;
            hostCell = {width, height};
        }
        const gutter = scrollGutter();
        const availableWidth = Math.max(1, viewport.clientWidth - gutter);
        const availableHeight = viewport.clientHeight;
        const gridWidth = fixedGrid.cols * hostCell.width;
        const gridHeight = fixedGrid.rows * hostCell.height;
        const width = Math.ceil(gridWidth + gutter + panel.clientWidth - viewport.clientWidth);
        const height = Math.ceil(gridHeight + panel.clientHeight - viewport.clientHeight);
        const request = width + "/" + height;
        if (request !== requestedHostSize) {
            requestedHostSize = request;
            notify({type: "hostGridSize", width, height});
        }

        const scale = Math.min(1, availableWidth / gridWidth, availableHeight / gridHeight);
        const tenths = Math.max(10, Math.floor(preferredFontSize * scale * 10));
        if (terminal.options.fontSize !== tenths / 10) terminal.options.fontSize = tenths / 10;
        // xterm rounds cell heights to device pixels. A proportional estimate alone
        // can clip the bottom row, especially with many rows in a short window.
        const fits = () => cellSize().width * fixedGrid.cols <= availableWidth &&
            cellSize().height * fixedGrid.rows <= availableHeight;
        if (!fits() && tenths > 10) {
            let low = 10, high = tenths - 1;
            while (low < high) {
                const mid = Math.ceil((low + high) / 2);
                terminal.options.fontSize = mid / 10;
                if (fits()) low = mid;
                else high = mid - 1;
            }
            terminal.options.fontSize = low / 10;
        }
        return {cols: Math.floor(availableWidth / hostCell.width), rows: Math.floor(availableHeight / hostCell.height)};
    }
    function fitViewport() {
        if (!viewportActive || !viewport.clientWidth || !viewport.clientHeight) return;
        const size = host && fixedGrid && !sharedViewport ? fitSharedHost() : fit.proposeDimensions();
        if (!size) return;
        const cols = Math.max(2, Math.min(500, size.cols));
        const rows = Math.max(1, Math.min(250, size.rows));
        const stableCols = cols;
        const stableRows = Math.max(1, Math.min(250, stableRowsForVisibleRows(rows)));
        const grid = fixedGrid ?? {cols, rows};
        if (terminal.cols !== grid.cols || terminal.rows !== grid.rows) terminal.resize(grid.cols, grid.rows);
        if (sharedViewport) {
            viewport.style.setProperty("--terminal-grid-width", (fixedGrid.cols * cellSize().width + scrollGutter()) + "px");
            scheduleSharedReveal();
        }
        const metrics = cellSize();
        const cellWidth = host ? metrics.width : 0;
        const cellHeight = host ? metrics.height : 0;
        const report = [cols, rows, stableCols, stableRows, cellWidth, cellHeight].join("/");
        if (report !== lastGridReport) {
            lastGridReport = report;
            lastCols = cols; lastRows = rows;
            notify({type: "resize", cols, rows, stableCols, stableRows, cellWidth, cellHeight});
        }
    }
    new ResizeObserver(fitViewport).observe(viewport);

    const ansiSlots = ["black", "red", "green", "yellow", "blue", "magenta", "cyan", "white",
                       "brightBlack", "brightRed", "brightGreen", "brightYellow", "brightBlue",
                       "brightMagenta", "brightCyan", "brightWhite"];
    let selectedTheme = "jika";
    let visualBell = false;
    let bellTimer;
    terminal.onBell(() => {
        if (!visualBell || !viewportActive) return;
        panel.classList.add("visual-bell");
        clearTimeout(bellTimer);
        bellTimer = setTimeout(() => panel.classList.remove("visual-bell"), 140);
    });
    const isHexColor = value => typeof value === "string" && /^#[0-9a-f]{6}$/i.test(value);
    window.peerTerminal = {
        setHost(value, touchControls = !value) {
            if (value || !touchControls) previousPasteTap = null;
            if (!value) restoreHostFont();
            host = value;
            panel.classList.toggle("phone-input", touchControls);
            updatePhoneInputMode();
            renderKeyboardRows();
            if (!touchControls) {
                cancelAccessoryTouch();
                showShortcuts(false);
                resetModifiers();
            }
        },
        setWebLinksEnabled(value) { webLinks.setEnabled(!host && value); },
        setSharedPathRoots(values, home) { webLinks.setSharedRoots(host ? [] : values, host ? "" : home); },
        setInlineImages,
        setViewportActive(value) {
            if (!value) {
                selection.pause();
                cancelTerminalPan();
                requestedHostSize = "";
                cancelAccessoryTouch();
                resetModifiers();
                showShortcuts(false);
            }
            viewportActive = value;
            schedulePasteKeyFrame();
            fitViewport();
        },
        setUnobscuredViewport(height, bottomInset) {
            if (!Number.isFinite(height) || height <= 0 || !Number.isFinite(bottomInset) || bottomInset < 0) return;
            if (unobscuredViewport?.height === height && unobscuredViewport.bottomInset === bottomInset) return;
            unobscuredViewport = {height, bottomInset};
            fitViewport();
        },
        setGrid(cols, rows, shared = false) {
            const nextShared = Boolean(cols && rows && shared);
            if (host && !sharedViewport && (nextShared || (fixedGrid && (!cols || !rows)))) {
                notify({type: "hostGridReleased"});
            }
            fixedGrid = cols && rows ? {cols, rows} : null;
            if (!fixedGrid || (nextShared && !sharedViewport)) restoreHostFont();
            if (nextShared !== sharedViewport) {
                cancelTerminalPan();
                sharedViewport = nextShared;
                followSharedCursor = nextShared;
                pendingSearchReveal = false;
                historyScrollPixels = 0;
                viewport.scrollLeft = viewport.scrollTop = 0;
            }
            panel.classList.toggle("fixed-size", Boolean(fixedGrid) && !sharedViewport);
            panel.classList.toggle("shared-viewport", sharedViewport);
            // The WebView may be offscreen when attaching to a running session.
            if (fixedGrid) terminal.resize(cols, rows);
            else if (!viewportActive) terminal.resize(lastCols || initialGrid.cols, lastRows || initialGrid.rows);
            fitViewport();
        },
        setAppearance(fontSize, foreground, background, options = {}) {
            if (!Number.isInteger(fontSize) || fontSize < 4 || fontSize > 32 ||
                !isHexColor(foreground) || !isHexColor(background)) return;
            foreground = foreground.toLowerCase();
            background = background.toLowerCase();
            const theme = terminal.options.theme;
            const themeChanged = options.theme && selectedTheme !== options.theme;
            // A single native layer paints the translucent Mac backing; the glyphs stay opaque.
            const cssBackground = options.nativeBackground ? background + "00" : background;
            if (theme.foreground !== foreground || theme.background !== cssBackground || themeChanged) {
                const next = {...theme, foreground, background: cssBackground, cursor: foreground, cursorAccent: background};
                const ansiChanged = themeChanged && options.ansi?.length === ansiSlots.length && options.ansi.every(isHexColor);
                if (ansiChanged) ansiSlots.forEach((name, index) => { next[name] = options.ansi[index]; });
                const themeService = terminal._core._themeService;
                const existingAnsi = themeService.colors.ansi;
                terminal.options.theme = next;
                // An edit to the base colors preserves OSC 4 overrides made by the shell.
                if (!ansiChanged) themeService.modifyColors(colors => { colors.ansi = existingAnsi; });
                selectedTheme = options.theme || selectedTheme;
            }
            panel.classList.toggle("native-background", options.nativeBackground === true);
            const style = document.documentElement.style;
            style.setProperty("--terminal-background", options.nativeBackground ? "transparent" : background);
            style.setProperty("--terminal-foreground", foreground);
            if (Number.isInteger(options.scrollback) && options.scrollback >= 0 && options.scrollback <= 100000 &&
                terminal.options.scrollback !== options.scrollback) {
                terminal.options.scrollback = options.scrollback;
                requestAnimationFrame(fitViewport);
            }
            if (["block", "underline", "bar"].includes(options.cursorStyle)) terminal.options.cursorStyle = options.cursorStyle;
            if (typeof options.cursorBlink === "boolean") terminal.options.cursorBlink = options.cursorBlink;
            if (typeof options.optionAsMeta === "boolean") terminal.options.macOptionIsMeta = options.optionAsMeta;
            visualBell = options.visualBell === true;
            applyFontMetrics(fontSize, options.fontFamily || "Menlo, monospace");
        },
        selectedText() { return terminal.getSelection(); },
        selectAll() { selection.cancel(); terminal.selectAll(); },
        paste(text) { if (active) terminal.paste(pasteText(text)); },
        imagePasteBracketed() { return active && !draftOpen ? terminal.modes.bracketedPasteMode : null; },
        setDraftOpen(open) {
            draftOpen = open;
            panel.inert = open;
            keys.inert = open;
            keyboardRoot.inert = open;
            draftKeyboardMode = keyboardMode;
            draftFooterHeight = 0;
            if (open) {
                selection.pause();
                cancelTerminalPan();
                focusCustomAfterDismissal = false;
                cancelAccessoryTouch();
                cancelTerminalKeyTouches();
                resetModifiers();
                showShortcuts(false);
                terminal.blur();
            }
            renderKeyboardRows();
        },
        setDraftKeyboardLayout(mode, height) {
            if (!draftOpen) return;
            draftKeyboardMode = mode;
            draftFooterHeight = height;
            renderKeyboardRows();
        },
        prepareDraftPaste(text) {
            if (!draftOpen || !active || host || !panel.classList.contains("phone-input")) return "";
            // Insert only printable text. Dictation must not execute a command.
            const printable = text.replace(/[\x00-\x1f\x7f-\x9f]/g, "");
            if (!printable) return "";
            // Let xterm apply the shell's bracketed-paste mode without forwarding
            // raw keyboard events while the local editor owns input.
            let paste = "";
            const subscription = terminal.onData(data => { paste += data; });
            try {
                terminal.paste(printable);
                return paste;
            } finally {
                subscription.dispose();
            }
        },
        insertScreenText(text) {
            if (active && !panel.classList.contains("phone-input") && document.activeElement === textarea) terminal.input(text, true);
        },
        clearDisplay() { terminal.clear(); },
        scrollToTop() {
            terminal.scrollToTop();
            if (sharedViewport) {
                followSharedCursor = pendingSearchReveal = false;
                viewport.scrollTop = 0;
            }
        },
        scrollToBottom() {
            stopTerminalMomentum();
            terminal.scrollToBottom();
            if (sharedViewport) {
                followSharedCursor = pendingSearchReveal = false;
                viewport.scrollTop = viewport.scrollHeight;
            }
        },
        serialize() {
            // Include as much retained history as fits the existing terminal snapshot envelope.
            // Full-screen programs use the alternate buffer, but their shell's
            // normal history still needs to be restored when they exit.
            const retained = Math.min(terminal.options.scrollback, terminal.buffer.normal.baseY);
            // SerializeAddon restores mouse tracking but omits the coordinate encoding.
            // Read xterm's parsed state so mode resets and alternate-screen transitions agree with the host.
            const encoding = terminal._core.coreMouseService.activeEncoding;
            const mouseMode = encoding === "SGR" ? "\x1b[?1006h" : encoding === "SGR_PIXELS" ? "\x1b[?1016h" : "";
            const limit = 512000 - mouseMode.length;
            let lines = 0;
            let state = serializer.serialize({scrollback: lines});
            if (encoder.encode(state).byteLength > limit) throw new Error("Terminal snapshot too large");
            let step = 128;
            while (lines < retained) {
                const count = Math.min(lines + step, retained);
                const candidate = serializer.serialize({scrollback: count});
                if (encoder.encode(candidate).byteLength <= limit) {
                    state = candidate;
                    lines = count;
                    step *= 2;
                } else if (step === 1) {
                    break;
                } else {
                    step = Math.max(1, Math.floor((count - lines) / 2));
                }
            }
            return state + mouseMode;
        },
        setActive(value, replyWhenInactive = false) {
            if (active && !value) cancelTerminalPan();
            active = value;
            schedulePasteKeyFrame();
            backgroundReplies = replyWhenInactive;
            terminal.options.disableStdin = !value;
            if (value) preparePhoneBackspace();
            if (!value) {
                composingOnPhone = false;
                clearPhoneKey();
                cancelAccessoryTouch();
                cancelTerminalKeyTouches();
                showShortcuts(false);
                resetModifiers();
            }
            if (!value && !host) terminal.blur();
            for (const button of keys.querySelectorAll("button")) button.disabled = !value;
            for (const button of keyboardRoot.querySelectorAll("button")) button.disabled = !value || button.hasAttribute("data-unavailable");
        },
        showKeyboard(expectedMode) {
            if (!expectedMode || keyboardMode === expectedMode) reopenKeyboard();
        },
        findText(query, previous, incremental) {
            selection.cancel();
            stopTerminalMomentum();
            pendingSearchReveal = false;
            if (!query) {
                terminal.clearSelection();
                return false;
            }
            if (!search) {
                search = new SearchAddon.SearchAddon();
                terminal.loadAddon(search);
            }
            const found = previous ? search.findPrevious(query) : search.findNext(query, {incremental});
            if (sharedViewport && found) {
                pendingSearchReveal = true;
                scheduleSharedReveal();
            }
            return found;
        },
        setPaneFocused, setKeyboardVisible, setAccessoryLayout, setKeyboardGeometry, setCustomKeyboardPreferences, setKeyboardDefinition, restorePhoneKeyboard,
        sendSharedKeyboardKey,
        performSharedAccessoryKey(key) {
            if (!usesSharedKeyboard || !paneFocused || !active || !viewportActive || draftOpen || keyboardMode === "custom") return;
            if (["Dictation", "PasswordInput", "OpenCustom", "OpenSystem"].includes(key)) performTerminalKeyboardAction(key);
            else if (key === "HoldCtrl") {
                lastModifier = null;
                if (!modifiers.ctrl) setModifier("ctrl", "once");
                showShortcuts(true, ctrlButton);
            } else if (key === "ctrl" || key === "alt") tapModifier(key);
            else if (key === "shortcuts") showShortcuts(shortcutList.hidden);
            else sendTerminalKey(key, key.length === 1 ? key : undefined);
        },
        toggleSharedKeyboardShortcuts() { if (canUseSharedKeyboard()) showShortcuts(shortcutList.hidden); },
        dismissShortcuts() { cancelTerminalPan(); cancelAccessoryTouch(); showShortcuts(false); },
        hideKeyboard() { selection.pause(); cancelTerminalPan(); focusCustomAfterDismissal = false; cancelAccessoryTouch(); cancelTerminalKeyTouches(); showShortcuts(false); terminal.blur(); },
        write(base64) {
            const bytes = Uint8Array.from(atob(base64), char => char.charCodeAt(0));
            return new Promise(resolve => terminal.write(bytes, () => {
                scheduleSharedReveal();
                resolve(true);
            }));
        }
    };
    setAccessoryLayout(catalogue?.terminalDefaultKeys ?? []);
    window.peerTerminal.setActive(false);
    fitViewport();
    notify({type: "ready"});
})();
