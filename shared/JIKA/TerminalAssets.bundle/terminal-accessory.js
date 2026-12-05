"use strict";

document.getElementById("keys").innerHTML = `<button type="button" data-key="keyboard" data-icon="Hide" aria-label="keyboard.show" aria-pressed="false"></button>
    <button type="button" data-key="OpenCustom" data-icon="OpenCustom" aria-label="keyboard.custom.open"></button>
    <button type="button" data-key="Dictation" data-icon="Dictation" aria-label="keyboard.dictation"></button>
    <button type="button" data-key="Paste" data-icon="Paste" aria-hidden="true" inert></button>
    <div class="shortcut-keys">
        <button type="button" data-key="ctrl" aria-label="Control" aria-description="keyboard.control.hint" aria-controls="shortcut-list" aria-expanded="false" aria-pressed="false">Ctrl</button>
        <button type="button" data-key="alt" aria-label="Alt" aria-description="keyboard.modifier.hint" aria-pressed="false">Alt</button>
        <button type="button" data-key="shortcuts" aria-label="keyboard.shortcuts" aria-controls="shortcut-list" aria-expanded="false" hidden>⌘</button>
    </div>
    <button type="button" data-key="enter" data-icon="Enter" data-pinned aria-label="keyboard.return"></button>`;

function makeTerminalAccessoryLayout(keys, catalogue, systemVisible, beforeLayout) {
    window.TerminalKeyboardLayout.installAccessoryIcons(keys);
    const strip = keys.querySelector(".shortcut-keys");
    const pinnedReturn = keys.querySelector("[data-pinned]");
    const accessoryButtons = new Map([...strip.children].map(button => [button.dataset.key, button]));
    for (const {id, label, accessibilityLabel, group} of catalogue?.terminalKeys ?? []) {
        const button = accessoryButtons.get(id) ?? document.createElement("button");
        button.type = "button";
        if (id.length === 1) button.dataset.literal = id;
        else button.dataset.key = id;
        button.textContent = label;
        if (accessibilityLabel) button.setAttribute("aria-label", accessibilityLabel);
        button.dataset.group = group;
        accessoryButtons.set(id, button);
    }
    let accessoryLayout;
    function updateReturnButtons() {
        pinnedReturn.hidden = systemVisible();
        const scrollableReturn = accessoryButtons.get("enter");
        if (scrollableReturn) scrollableReturn.hidden = !systemVisible() || !accessoryLayout.includes("enter");
    }
    function setAccessoryLayout(ids) {
        if (!Array.isArray(ids)) return;
        const visible = new Set(ids.filter(id => accessoryButtons.has(id)));
        const next = [...visible];
        if (accessoryLayout && next.length === accessoryLayout.length && next.every((id, i) => id === accessoryLayout[i])) return;
        beforeLayout(visible);
        accessoryLayout = next;
        let previousGroup;
        for (const id of next) {
            const button = accessoryButtons.get(id);
            button.hidden = false;
            button.classList.toggle("group-start", previousGroup !== undefined && previousGroup !== button.dataset.group);
            previousGroup = button.dataset.group;
            strip.append(button);
        }
        for (const [id, button] of accessoryButtons) {
            if (!visible.has(id)) {
                button.hidden = true;
                strip.append(button);
            }
        }
        updateReturnButtons();
    }
    return {setAccessoryLayout, updateReturnButtons};
}

function installTerminalAccessoryTouch(keys, enabled, delayMs, action) {
    const repeatingKeys = new Set(["left", "right", "up", "down", "escape", "tab"]);
    let accessoryTouch, ignoredClick;
    function endAccessoryTouch(suppressClick) {
        if (!accessoryTouch) return;
        const {timer, button, id, handled} = accessoryTouch;
        clearTimeout(timer);
        if (suppressClick || handled) ignoredClick = {button, id, until: performance.now() + 650};
        accessoryTouch = null;
    }
    function cancelAccessoryTouch() { endAccessoryTouch(true); }
    function holdAccessory() {
        const touch = accessoryTouch;
        if (!touch) return;
        const {button} = touch;
        if (!enabled() || !button.isConnected || button.disabled || button.hidden) {
            cancelAccessoryTouch();
            return;
        }
        touch.handled = true;
        if (button.dataset.hold) {
            if (keys.style.display !== "none") action(button.dataset.hold);
        } else if (button.dataset.key === "ctrl") {
            action("HoldCtrl");
        } else {
            action(button.dataset.literal ?? button.dataset.key);
            touch.timer = setTimeout(holdAccessory, 80);
        }
    }
    keys.addEventListener("pointerdown", event => {
        cancelAccessoryTouch();
        if (event.isPrimary === false) return;
        ignoredClick = null;
        const button = event.target.closest("button");
        if (!enabled() || !button || button.disabled || button.hidden || event.button !== 0) return;
        const key = button.dataset.key;
        let delay = terminalKeyboardRepeatDelayMs(delayMs());
        if (button.dataset.hold) delay = 450;
        else if (key === "ctrl") delay = 480;
        else if (!repeatingKeys.has(key)) return;
        accessoryTouch = {button, id: event.pointerId, x: event.clientX, y: event.clientY,
            handled: false, timer: setTimeout(holdAccessory, delay)};
    });
    document.addEventListener("pointermove", event => {
        const touch = accessoryTouch;
        if (touch?.id === event.pointerId && Math.hypot(event.clientX - touch.x, event.clientY - touch.y) > 10) {
            cancelAccessoryTouch();
        }
    }, true);
    for (const type of ["pointerup", "pointercancel", "lostpointercapture"]) {
        document.addEventListener(type, event => {
            if (accessoryTouch?.id === event.pointerId) endAccessoryTouch(type !== "pointerup");
        }, true);
    }
    window.addEventListener("blur", cancelAccessoryTouch);
    function consumesClick(event, button) {
        if (ignoredClick?.button === button &&
            (performance.now() <= ignoredClick.until || (event.detail > 0 && event.pointerId === ignoredClick.id))) {
            ignoredClick = null;
            return true;
        }
        return false;
    }
    keys.addEventListener("contextmenu", event => {
        if (event.target.closest('[data-key="ctrl"], [data-hold]')) event.preventDefault();
    });
    return {cancelAccessoryTouch, consumesClick};
}
