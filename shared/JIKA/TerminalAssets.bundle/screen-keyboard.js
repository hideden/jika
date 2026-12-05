"use strict";

(() => {
    const rows = document.getElementById("terminal-custom-keys");
    const wrapper = rows.parentElement;
    const wireModifier = {Command: "command", Shift: "shift", Ctrl: "control", Alt: "option"};
    let config;
    let lastHeight;
    let lastPreviewHeadroom;
    let numberRowOverride;
    let modifiers = {};
    let lastModifierTap;
    let previousHeld = [];
    let nextTapID = 0;
    const pendingModifierTaps = new Map();

    function post(type, details = {}) {
        window.webkit.messageHandlers.screenKeyboard.postMessage({type, session: config.session, ...details});
    }

    function paintModifiers() {
        const held = touches.held();
        // Keep the pressed appearance until native input commits the tap, even across other repaints.
        for (const key of pendingModifierTaps.values()) held.add(key);
        window.TerminalKeyboardLayout.paintShiftLabels(rows, held.has("Shift") || modifiers.shift === "once" || modifiers.shift === "locked");
        for (const button of rows.querySelectorAll("button[aria-pressed]")) {
            const {key, down} = button.dataset;
            if (!Object.hasOwn(wireModifier, key)) continue;
            const state = modifiers[wireModifier[key]];
            button.setAttribute("aria-pressed", String(held.has(key) || state === "locked" || state === "once"));
            button.dataset.locked = String(state === "locked");
            if (Object.hasOwn(wireModifier, down)) {
                const secondary = modifiers[wireModifier[down]];
                button.dataset.downPressed = String(held.has(down) || secondary === "locked" || secondary === "once");
                button.dataset.downLocked = String(secondary === "locked");
            }
        }
    }

    function postHeld() {
        const names = [...touches.held()].map(key => wireModifier[key]).sort();
        if (names.join() !== previousHeld.join()) {
            previousHeld = names;
            post("held", {modifiers: names});
        }
    }

    function send(key, shifted, held) {
        if (!config?.enabled) return;
        if (Object.hasOwn(wireModifier, key)) {
            postHeld();
            const time = performance.now();
            const double = lastModifierTap?.key === key && time - lastModifierTap.time <= 350;
            lastModifierTap = double ? undefined : {key, time};
            const tapID = ++nextTapID;
            pendingModifierTaps.set(tapID, key);
            post("modifier", {modifier: wireModifier[key], count: double ? 2 : 1, tapID});
            paintModifiers();
            return;
        }
        lastModifierTap = undefined;
        switch (key) {
        case "NumberRow":
            touches.cancel();
            numberRowOverride = {family: rows.dataset.family, orientation: rows.dataset.orientation,
                full: rows.dataset.full !== "true"};
            render();
            return;
        case "Menu":
        case "Shortcuts":
            post("action", {action: "Shortcuts"});
            return;
        case "Hide":
        case "System":
            post("action", {action: key});
            return;
        default:
            const details = {key, held: [...(held ?? [])].map(name => wireModifier[name])};
            if (shifted !== undefined) details.shifted = shifted;
            post("key", details);
        }
    }

    const touches = terminalKeyboardTouches(rows, {
        enabled: () => config?.enabled, repeatDelayMs: () => config?.repeatDelayMs,
        send,
        modifiersChanged() {
            postHeld();
            paintModifiers();
        }
    });

    function reportHeight() {
        if (!config) return;
        const height = Math.ceil(wrapper.getBoundingClientRect().height);
        const firstRow = rows.firstElementChild;
        if (!firstRow) return;
        const previewHeadroom = Math.ceil(firstRow.getBoundingClientRect().height + parseFloat(getComputedStyle(rows).rowGap));
        if (height > 1 && (height !== lastHeight || previewHeadroom !== lastPreviewHeadroom)) {
            lastHeight = height;
            lastPreviewHeadroom = previewHeadroom;
            document.body.style.paddingTop = previewHeadroom + "px";
            post("height", {height, previewHeadroom});
        }
    }

    function render() {
        const full = config.width > config.height ? config.landscapeFull : config.portraitFull;
        window.TerminalKeyboardLayout.render(rows, null, {...config, full, numberRowOverride, screenSharing: config.screenSharing !== false});
        paintModifiers();
        reportHeight();
    }

    function cancel() {
        pendingModifierTaps.clear();
        touches.cancel();
        lastModifierTap = undefined;
        numberRowOverride = undefined;
        if (config) render();
    }

    function configure(options) {
        if (!options || !Number.isFinite(options.session) || !(options.width > 0 && options.height > 0)) return;
        const changedSession = !config || config.session !== options.session;
        if (changedSession || !options.enabled) pendingModifierTaps.clear();
        const activeOrientation = options.width > options.height ? "landscapeFull" : "portraitFull";
        if (changedSession || config[activeOrientation] !== options[activeOrientation] || !options.enabled) {
            numberRowOverride = undefined;
        }
        if (changedSession || config.width !== options.width || config.height !== options.height ||
            config.viewportWidth !== options.viewportWidth || config[activeOrientation] !== options[activeOrientation] ||
            !options.enabled) {
            touches.cancel();
            lastModifierTap = undefined;
        }
        if (changedSession) lastHeight = undefined;
        config = options;
        modifiers = options.modifiers ?? modifiers;
        render();
    }

    window.screenKeyboard = {
        configure, cancel,
        setModifiers({modes, session, tapID}) {
            if (session !== config?.session) return;
            pendingModifierTaps.delete(tapID);
            modifiers = modes;
            paintModifiers();
        },
        consumeHeld() { touches.held(true); lastModifierTap = undefined; }
    };
    new ResizeObserver(reportHeight).observe(wrapper);
    window.webkit.messageHandlers.screenKeyboard.postMessage({type: "ready"});
})();
