function terminalKeyboardRepeatDelayMs(value) {
    return Number.isFinite(value) ? Math.min(2000, Math.max(100, value)) : 1000;
}

// Pointer capture keeps a flick on its original key, including at the edge of a row.
// Each finger owns a timer so a modifier can stay down while another key repeats.
function terminalKeyboardTouches(root, {enabled, send, modifiersChanged, repeatDelayMs}) {
    const contacts = new Map();
    const modifiers = new Set(["Shift", "Ctrl", "Alt", "Command"]);
    const repeatable = new Set(["Space", "Backspace", "Delete", "Left", "Down", "Up", "Right",
        "Home", "End", "PageUp", "PageDown", "Esc", "Tab", "Enter"]);
    const pageActions = {Left: "Home", Right: "End", Up: "PageUp", Down: "PageDown"};
    const previewOwners = new WeakMap();
    function held(markUsed = false) {
        const names = new Set();
        for (const touch of contacts.values()) {
            if (!modifiers.has(touch.key)) continue;
            names.add(touch.key);
            if (markUsed) {
                touch.chorded = true;
                preview(touch);
            }
        }
        return names;
    }
    function usable(button) {
        return enabled() && button && button.isConnected && !button.disabled && !button.closest("[hidden]");
    }
    function preview(touch, direction, action) {
        if (touch.previewDirection === direction) return;
        touch.previewDirection = direction;
        if (direction) {
            previewOwners.set(touch.button, touch);
            window.TerminalKeyboardLayout.showFlickPreview(touch.button, direction, action);
        } else if (previewOwners.get(touch.button) === touch) {
            previewOwners.delete(touch.button);
            window.TerminalKeyboardLayout.clearFlickPreview(touch.button);
        }
    }
    function release(id, tappedKey) {
        const touch = contacts.get(id);
        if (!touch) return;
        clearTimeout(touch.timer);
        preview(touch);
        contacts.delete(id);
        // A tap hands the held modifier straight to send(), which updates its latched state.
        if (modifiers.has(touch.key) && tappedKey !== touch.key) modifiersChanged();
    }
    function cancel() {
        for (const id of contacts.keys()) release(id);
    }
    function stroke(touch, value) {
        // Releasing Ctrl slightly before the letter still completes that chord.
        const heldForStroke = new Set([...touch.heldAtPress, ...held(true)]);
        touch.heldAtPress.clear();
        send(value, value === touch.key ? window.TerminalKeyboardLayout.shiftedValue(touch.button) : undefined,
             heldForStroke, touch.button);
    }
    function repeat(touch, key) {
        if (contacts.get(touch.id) !== touch) return;
        if (!usable(touch.button)) { release(touch.id); return; }
        touch.didRepeat = true;
        touch.repeatedDirection = touch.direction;
        stroke(touch, key);
        if (contacts.get(touch.id) === touch) touch.timer = setTimeout(() => repeat(touch, key), 50);
    }
    function startRepeat(touch, key) {
        const delay = terminalKeyboardRepeatDelayMs(repeatDelayMs?.());
        touch.timer = setTimeout(() => repeat(touch, key), delay);
    }
    function padDirection(touch, event) {
        const dx = event.clientX - touch.x;
        const dy = event.clientY - touch.y;
        if (Math.abs(dx) > Math.abs(dy)) {
            if (Math.abs(dx) >= touch.horizontalThreshold) return dx < 0 ? "Left" : "Right";
        } else if (Math.abs(dy) >= touch.threshold) {
            return dy < 0 ? "Up" : "Down";
        }
    }
    function flickDirection(touch, event) {
        if (touch.key === "CursorPad" || touch.key === "PagePad") return padDirection(touch, event);
        if (!touch.button.dataset.down && !touch.button.dataset.up) return;
        const dy = event.clientY - touch.y;
        if (Math.abs(dy) >= touch.threshold) return dy < 0 ? "Up" : "Down";
    }
    function flickValue(touch, direction) {
        if (touch.key === "CursorPad") return direction;
        if (touch.key === "PagePad") return pageActions[direction];
        const {down, up} = touch.button.dataset;
        return direction === "Up" ? up ?? down : down ?? up;
    }
    function selectDirection(touch, direction) {
        if (touch.direction === direction) return;
        clearTimeout(touch.timer);
        touch.direction = direction;
        touch.repeatedDirection = undefined;
        const action = direction && flickValue(touch, direction);
        preview(touch, direction, action);
        // Only keystrokes repeat. For example, repeating a flick to Alt would toggle its lock.
        if (action && (action.length === 1 || repeatable.has(action) || action === "ShiftTab")) {
            startRepeat(touch, action);
        }
    }
    root.addEventListener("pointerdown", event => {
        const button = event.target.closest("button[data-key]");
        if (event.button !== 0 || !usable(button)) return;
        // With the editor blurred, the system keyboard needs a native click.
        // In custom mode keep focus on the editor until its inputmode changes.
        if (button.dataset.key === "OpenSystem") return;
        event.preventDefault();
        release(event.pointerId);
        const key = button.dataset.key;
        if (key === "CursorPad" && [...contacts.values()].some(touch => touch.key === key)) return;
        const rect = button.getBoundingClientRect();
        const touch = {id: event.pointerId, key, button, x: event.clientX, y: event.clientY,
            threshold: Math.max(1, rect.height / 3), horizontalThreshold: Math.max(1, rect.width / 3),
            heldAtPress: modifiers.has(key) ? new Set() : held(true)};
        contacts.set(touch.id, touch);
        // Pointer capture is available for live touches, but not synthesized accessibility events.
        if (button.hasPointerCapture?.(touch.id) === false) {
            try { button.setPointerCapture(touch.id); } catch {}
        }
        if (modifiers.has(key)) modifiersChanged();
        else if (button.dataset.hold) {
            touch.timer = setTimeout(() => {
                if (!usable(button)) { release(touch.id); return; }
                touch.heldAction = true;
                send(button.dataset.hold, undefined, undefined, button);
            }, 450);
        } else if (key.length === 1 || repeatable.has(key)) {
            startRepeat(touch, key);
        }
    });
    root.addEventListener("pointermove", event => {
        const touch = contacts.get(event.pointerId);
        if (!touch) return;
        if (!usable(touch.button)) { release(touch.id); return; }
        if (touch.button.dataset.hold && Math.hypot(event.clientX - touch.x, event.clientY - touch.y) > 10) {
            clearTimeout(touch.timer);
            touch.cancelTap = true;
        } else if (!touch.chorded) {
            selectDirection(touch, flickDirection(touch, event));
        }
    });
    function releasedKey(touch, event) {
        if (touch.heldAction || touch.cancelTap || touch.chorded || !usable(touch.button)) return;
        const direction = flickDirection(touch, event);
        if (direction && direction === touch.repeatedDirection) return;
        if (!direction && (touch.didRepeat || touch.key === "CursorPad" || touch.key === "PagePad")) return;
        return direction ? flickValue(touch, direction) : touch.key;
    }
    root.addEventListener("pointerup", event => {
        const touch = contacts.get(event.pointerId);
        if (!touch) return;
        const key = releasedKey(touch, event);
        release(touch.id, key);
        if (!key) return;
        if (modifiers.has(key)) send(key);
        else stroke(touch, key);
    });
    for (const type of ["pointercancel", "lostpointercapture"]) {
        root.addEventListener(type, event => release(event.pointerId));
    }
    root.addEventListener("click", event => {
        const button = event.target.closest("button[data-key]");
        if (!usable(button)) return;
        // All other touch keys already fired on release. VoiceOver/keyboard
        // activations still come through here without a preceding touch.
        if (button.dataset.key !== "OpenSystem" && (event.detail !== 0 || event.pointerType)) return;
        if (button.dataset.key === "CursorPad" || button.dataset.key === "PagePad") return;
        send(button.dataset.key, window.TerminalKeyboardLayout.shiftedValue(button), held(true), button);
    });
    root.addEventListener("contextmenu", event => event.preventDefault());
    window.addEventListener("blur", cancel);
    window.addEventListener("pagehide", cancel);
    document.addEventListener("visibilitychange", () => { if (document.hidden) cancel(); });
    return {cancel, held};
}
