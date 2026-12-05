"use strict";

(() => {
    const keys = document.getElementById("keys");
    const wrapper = document.getElementById("terminal-keyboard");
    const closed = document.getElementById("terminal-closed-keys");
    const custom = document.getElementById("terminal-custom-keys");
    const labels = window.jikaTerminalLabels ?? {};
    const send = (type, details = {}) => {
        if (state) window.webkit.messageHandlers.splitAccessory.postMessage({type, token: state.token, ...details});
    };
    let state;
    let pressedToken;
    document.addEventListener("pointerdown", () => { pressedToken = state?.token; }, true);
    document.addEventListener("click", event => {
        if ((event.detail || event.pointerType) && pressedToken !== state?.token) event.stopImmediatePropagation();
    }, true);
    for (const attribute of ["aria-label", "aria-description"]) {
        for (const element of [keys, ...keys.querySelectorAll("[" + attribute + "]")]) {
            const value = element.getAttribute(attribute);
            if (labels[value]) element.setAttribute(attribute, labels[value]);
        }
    }
    const closedAliases = {Esc: "escape", ShiftTab: "backtab", Tab: "tab", Enter: "enter",
        Left: "left", Right: "right", Up: "up", Down: "down"};
    const action = key => { if (state?.enabled) send("key", {key: closedAliases[key] ?? key}); };
    const closedTouch = terminalKeyboardTouches(wrapper, {
        enabled: () => state?.enabled, repeatDelayMs: () => state?.delay, send: action, modifiersChanged() {}
    });
    const systemTouch = installTerminalAccessoryTouch(keys, () => state?.enabled, () => state?.delay, action);
    const layout = makeTerminalAccessoryLayout(keys, window.jikaProgrammingAccessory, () => true,
        () => systemTouch.cancelAccessoryTouch());
    keys.addEventListener("pointerdown", event => event.preventDefault());
    keys.addEventListener("click", event => {
        const button = event.target.closest("button");
        if (button && !button.disabled && !systemTouch.consumesClick(event, button)) {
            action(button.dataset.literal ?? button.dataset.key);
        }
    });
    keys.querySelector(".shortcut-keys").addEventListener("scroll", systemTouch.cancelAccessoryTouch, {passive: true});
    document.addEventListener("visibilitychange", () => {
        if (document.hidden) { closedTouch.cancel(); systemTouch.cancelAccessoryTouch(); pressedToken = undefined; }
    });
    function measure() {
        if (!state) return;
        const row = state.system ? keys : wrapper;
        const paste = row.querySelector('[data-key="Paste"]').getBoundingClientRect();
        send("layout", {height: row.getBoundingClientRect().height, x: paste.x, y: paste.y, w: paste.width, h: paste.height});
    }
    window.splitAccessory = {
        configure(next) {
            if (!state || state.token !== next.token || !next.enabled) {
                closedTouch.cancel();
                systemTouch.cancelAccessoryTouch();
            }
            state = next;
            wrapper.hidden = next.system;
            keys.style.display = next.system ? "" : "none";
            TerminalKeyboardLayout.render(custom, closed, next);
            layout.setAccessoryLayout(next.keys);
            const keyboard = keys.querySelector('[data-key="keyboard"]');
            keyboard.setAttribute("aria-label", labels["keyboard.hide"] ?? "Hide");
            keyboard.setAttribute("aria-pressed", "true");
            for (const key of ["ctrl", "alt"]) {
                const button = keys.querySelector('[data-key="' + key + '"]');
                button.setAttribute("aria-pressed", String(Boolean(next[key])));
                button.dataset.locked = String(next[key] === "locked");
            }
            for (const button of document.querySelectorAll("button")) {
                button.disabled = !next.enabled || (next.browser && button.dataset.key === "Dictation");
            }
            for (const button of document.querySelectorAll('[data-key="Dictation"]')) {
                button.dataset.hold = "PasswordInput";
                button.setAttribute("aria-description", labels["keyboard.password.input.hold"] ?? "");
            }
            keys.style.paddingLeft = Math.max(6, next.safeInsets.left) + "px";
            keys.style.paddingRight = Math.max(6, next.safeInsets.right) + "px";
            requestAnimationFrame(measure);
        }
    };
    new ResizeObserver(measure).observe(document.body);
    window.webkit.messageHandlers.splitAccessory.postMessage({type: "ready"});
})();
