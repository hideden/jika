"use strict";

(() => {
    const rows = document.getElementById("terminal-custom-keys");
    const wrapper = rows.parentElement;
    const wireModifier = {Command: "command", Shift: "shift", Ctrl: "control", Alt: "option"};
    let config;
    let definitionSignature;
    let lastHeight;
    let lastPreviewHeadroom;
    let numberRowOverride;
    let modifiers = {};
    const pages = JikaKeyboardDefinition.pages();
    let lastModifierTap;
    let heldDefinitionModifiers = [];
    let previousHeld = [];
    let nextTapID = 0;
    // Project unacknowledged touches so a fast Shift, 2, 2 sequence resolves in order
    // even when native input is waiting for a pending paste.
    const pendingInput = new Map();
    function postInput(type, details, change) {
        const tapID = ++nextTapID;
        pendingInput.set(tapID, change);
        post(type, {...details, tapID});
    }
    function projectedModes() {
        const modes = {...modifiers};
        for (const change of pendingInput.values()) {
            if (change.modifier) {
                const state = modes[change.modifier] ?? "off";
                modes[change.modifier] = state === "off" ? "once" : change.double ? "locked" : "off";
            } else {
                for (const key of Object.keys(modes)) {
                    if (change.reset || modes[key] === "once") modes[key] = "off";
                }
            }
        }
        return modes;
    }
    function activeModes(modes = projectedModes()) {
        return new Set(Object.keys(wireModifier).filter(k => ["once", "locked"].includes(modes[wireModifier[k]])));
    }

    function post(type, details = {}) {
        window.webkit.messageHandlers.screenKeyboard.postMessage({type, session: config.session, ...details});
    }

    function paintModifiers() {
        const held = touches.held();
        for (const key of definitionTouches.heldModifiers()) held.add(key);
        const modes = projectedModes();
        const locked = new Set(Object.keys(wireModifier).filter(k => modes[wireModifier[k]] === "locked"));
        JikaKeyboardDefinition.paintLabels(rows, new Set([...activeModes(modes), ...held]), locked);
        for (const button of rows.querySelectorAll("[data-definition-modifier]")) {
            const modifier = button.dataset.definitionModifier;
            const mode = modes[modifier];
            button.setAttribute("aria-pressed", String(held.has(JikaKeyboardDefinition.modifierNames[modifier]) || mode === "once" || mode === "locked"));
            button.dataset.locked = String(mode === "locked");
        }
        window.TerminalKeyboardLayout.paintShiftLabels(rows, held.has("Shift") || modes.shift === "once" || modes.shift === "locked");
        for (const button of rows.querySelectorAll("button[aria-pressed]")) {
            const {key, down} = button.dataset;
            if (!Object.hasOwn(wireModifier, key)) continue;
            const state = modes[wireModifier[key]];
            button.setAttribute("aria-pressed", String(held.has(key) || state === "locked" || state === "once"));
            button.dataset.locked = String(state === "locked");
            if (Object.hasOwn(wireModifier, down)) {
                const secondary = modes[wireModifier[down]];
                button.dataset.downPressed = String(held.has(down) || secondary === "locked" || secondary === "once");
                button.dataset.downLocked = String(secondary === "locked");
            }
        }
    }

    function postHeld() {
        const names = [...new Set([...touches.held(), ...heldDefinitionModifiers])].map(key => wireModifier[key]).sort();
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
            const modifier = wireModifier[key];
            postInput("modifier", {modifier, count: double ? 2 : 1}, {modifier, double});
            paintModifiers();
            return;
        }
        lastModifierTap = undefined;
        switch (key) {
        case "NumberRow":
            pages.reset();
            releasePageInput();
            numberRowOverride = {device: rows.dataset.device, family: rows.dataset.family, orientation: rows.dataset.orientation,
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
    function releasePageInput() {
        touches.cancel();
        definitionTouches.cancel();
        lastModifierTap = undefined;
        if (config.definition) postInput("definitionReset", {}, {reset:true});
    }
    const definitionTouches = JikaKeyboardDefinition.input(rows, {
        enabled: () => config?.enabled,
        options: () => config,
        modes: activeModes,
        repeatDelayMs: () => config?.repeatDelayMs,
        navigate(binding) {
            if (pages.navigate(binding)) {
                releasePageInput();
                render();
            }
        },
        dispatch(action, button, continued) {
            if (action.modifier) send(JikaKeyboardDefinition.modifierNames[action.modifier]);
            else if (action.app) send(JikaKeyboardDefinition.appKeys[action.app]);
            else {
                lastModifierTap = undefined;
                if (!continued) {
                    postInput("definitionAction", {action}, {});
                    paintModifiers();
                } else post("definitionAction", {action, continued:true});
            }
        },
        changedHeld({keys, mouse, modifiers}) {
            heldDefinitionModifiers = modifiers;
            post("definitionHeld", {keys, mouse});
            postHeld();
            paintModifiers();
        }
    });

    function reportHeight() {
        if (!config) return;
        const height = Math.ceil(wrapper.getBoundingClientRect().height);
        const firstRow = rows.firstElementChild;
        if (!firstRow) return;
        const windowHeight = config.display?.windowHeight ?? config.height;
        const style = getComputedStyle(rows);
        const rowHeight = rows.hasAttribute("data-definition") ? parseFloat(style.getPropertyValue("--key-height")) :
            firstRow.getBoundingClientRect().height;
        const previewHeadroom = Math.max(0, Math.min(height, Math.floor(windowHeight - height),
            Math.ceil(rowHeight + parseFloat(style.getPropertyValue("--key-row-gap")))));
        if (height > 1 && (height !== lastHeight || previewHeadroom !== lastPreviewHeadroom)) {
            lastHeight = height;
            lastPreviewHeadroom = previewHeadroom;
            document.body.style.paddingTop = previewHeadroom + "px";
            post("height", {height, previewHeadroom});
        }
    }

    function render() {
        const full = (config.display?.horizontal ?? (config.width > config.height)) ? config.landscapeFull : config.portraitFull;
        window.TerminalKeyboardLayout.render(rows, null, {...config, full, numberRowOverride, definitionPages:pages});
        paintModifiers();
        reportHeight();
    }

    function cancel() {
        pendingInput.clear();
        touches.cancel();
        definitionTouches.cancel();
        lastModifierTap = undefined;
        if (!config?.definition) numberRowOverride = undefined;
        if (config) render();
    }

    function configure(options) {
        if (!options || !Number.isFinite(options.session) || !(options.width > 0 && options.height > 0)) return;
        options = {...options, definitionSession:options.definitionSession ?? options.session};
        const changedSession = !config || config.session !== options.session;
        const signature = JikaKeyboardDefinition.signature(options);
        const changedDefinition = definitionSignature !== signature;
        const activeOrientation = (options.display?.horizontal ?? (options.width > options.height)) ? "landscapeFull" : "portraitFull";
        if (!config || config.definitionSession !== options.definitionSession || config.definition?.name !== options.definition?.name ||
            config.definitionTarget !== options.definitionTarget || config[activeOrientation] !== options[activeOrientation]) {
            numberRowOverride = undefined;
        }
        if (changedSession || changedDefinition || config.width !== options.width || config.height !== options.height ||
            config.viewportWidth !== options.viewportWidth || config.isPad !== options.isPad || config.screenSharing !== options.screenSharing ||
            ["width", "height", "aspectRatio", "horizontal", "windowHeight", "availableHeight"].some(k => config.display?.[k] !== options.display?.[k]) ||
            ["left", "right", "bottom"].some(k => config.safeInsets?.[k] !== options.safeInsets?.[k]) ||
            config[activeOrientation] !== options[activeOrientation] ||
            !options.enabled) {
            pendingInput.clear();
            touches.cancel();
            definitionTouches.cancel();
            lastModifierTap = undefined;
        }
        if (changedSession) lastHeight = undefined;
        definitionSignature = signature;
        config = options;
        modifiers = options.modifiers ?? modifiers;
        render();
    }

    window.screenKeyboard = {
        configure, cancel,
        setModifiers({modes, session, tapID}) {
            if (session !== config?.session) return;
            for (const id of pendingInput.keys()) if (id <= tapID) pendingInput.delete(id);
            modifiers = modes;
            paintModifiers();
        },
        consumeHeld() { touches.held(true); definitionTouches.consumeHeld(); lastModifierTap = undefined; }
    };
    new ResizeObserver(reportHeight).observe(wrapper);
    window.webkit.messageHandlers.screenKeyboard.postMessage({type: "ready"});
})();
