"use strict";

// User files are decoded and validated by the app. Keep their labels and actions
// as data; the three input targets dispatch that data through their own APIs.
const JikaKeyboardDefinition = (() => {
    const arrows = {up: "↑", down: "↓", left: "←", right: "→"};
    const appKeys = {hideKeyboard: "Hide", openSystemKeyboard: "System", showShortcuts: "Shortcuts", toggleFullCompact: "NumberRow"};
    const appLabels = {hideKeyboard: "keyboard.hide", openSystemKeyboard: "keyboard.system.open",
        showShortcuts: "keyboard.shortcuts", toggleFullCompact: "keyboard.number.row"};
    const modifierNames = {shift: "Shift", control: "Ctrl", option: "Alt", command: "Command"};
    const codeNames = {
        Escape: "escape", Backspace: "backspace", Delete: "delete", Enter: "enter", Space: "space", Tab: "tab",
        ArrowUp: "up", ArrowDown: "down", ArrowLeft: "left", ArrowRight: "right", Home: "home", End: "end",
        PageUp: "pageUp", PageDown: "pageDown", Insert: "insert"
    };
    const punctuation = {
        Minus: "-_", Equal: "=+", BracketLeft: "[{", BracketRight: "]}", Backslash: "\\|",
        Semicolon: ";:", Quote: "'\"", Comma: ",<", Period: ".>", Slash: "/?", Backquote: "`~"
    };
    function terminalKey(code, shift) {
        if (/^Key[A-Z]$/.test(code)) return {literal: shift ? code.slice(3) : code.slice(3).toLowerCase()};
        if (/^Digit[0-9]$/.test(code)) return {literal: shift ? ")!@#$%^&*("[Number(code[5])] : code[5]};
        if (Object.hasOwn(punctuation, code)) return {literal: punctuation[code][shift ? 1 : 0]};
        if (/^F([1-9]|1[012])$/.test(code)) return {name: code.toLowerCase()};
        if (Object.hasOwn(codeNames, code)) return {name: codeNames[code]};
        return null;
    }
    function reason(action, press, options) {
        const target = options.definitionTarget;
        if (press && (target !== "screen" || !options.supportsDefinitionHolds)) {
            return target === "screen" ? "keyboard.definition.host.unsupported" : "keyboard.definition.unavailable";
        }
        if (target === "terminal" && (action.modifier === "command" || action.modifiers?.includes("command"))) {
            return "keyboard.definition.unavailable";
        }
        if (action.key && !terminalKey(action.key, false) && target !== "screen") return "keyboard.definition.unavailable";
        if (target === "screen" && !options.supportsDefinitionJIS && action.key &&
            (!terminalKey(action.key, false) || /^F\d+$/.test(action.key) || action.key === "Insert")) {
            return "keyboard.definition.host.unsupported";
        }
        return null;
    }
    function name(action) {
        if (!action) return "";
        if (action.modifier) return modifierNames[action.modifier];
        if (action.key) {
            const flags = action.modifiers ?? [];
            const literal = terminalKey(action.key, flags.includes("shift"))?.literal;
            if (literal && flags.every(m => m === "shift")) return literal;
            const nav = {ArrowLeft:"←", ArrowRight:"→", ArrowUp:"↑", ArrowDown:"↓", PageUp:"PgUp", PageDown:"PgDn"};
            if (!flags.length && nav[action.key]) return nav[action.key];
            const key = action.key.replace(/^Key([A-Z])$/, "$1").replace(/^Digit(\d)$/, "$1");
            return [...(action.modifiers ?? []).map(m => modifierNames[m]), key].join("+");
        }
        if (action.text !== undefined) return action.text;
        if (action.app) return window.jikaTerminalLabels?.[appLabels[action.app]] ?? action.app;
        return action.mouse ?? action.page;
    }
    const keyDefinitions = new WeakMap();
    function shiftOnly(modes, binding) {
        return modes.size === 1 && modes.has("Shift") && (binding?.modifiers ?? []).every(m => m === "shift");
    }
    function paintLabels(root, modes, locked = new Set()) {
        for (const button of root.querySelectorAll("[data-definition-key]")) {
            const key = keyDefinitions.get(button);
            if (!key) continue;
            const letter = /^[a-z]$/.test(key.label) && /^Key[A-Z]$/.test(key.tap?.key);
            const shifted = key.shift?.label ?? key.shift?.text ?? (letter ? key.label.toUpperCase() : key.label);
            const text = !key.icon && shiftOnly(modes, key.tap) ? shifted : key.label;
            if (!key.icon) button.querySelector(".definition-face").textContent = text;
            button.setAttribute("aria-label", text || name(key.tap ?? key.press) || key.id);
        }
        for (const hint of root.querySelectorAll("[data-definition-hint-modifier]")) {
            const modifier = hint.dataset.definitionHintModifier;
            hint.dataset.active = String(modes.has(modifier));
            hint.dataset.locked = String(locked.has(modifier));
        }
    }
    const physicalModifiers = {ShiftLeft:"Shift", ShiftRight:"Shift", ControlLeft:"Ctrl", ControlRight:"Ctrl",
        AltLeft:"Alt", AltRight:"Alt", MetaLeft:"Command", MetaRight:"Command"};
    function input(root, {enabled, options, modes, repeatDelayMs, changedHeld, navigate, dispatch, unavailable}) {
        let held = new Set();
        function effective(captured, gesture) {
            const flags = new Set([...modes(), ...held, ...captured]);
            if (gesture === "flick") flags.delete("Shift");
            return flags;
        }
        function send(binding, button, flags, gesture, continued = false) {
            const after = binding.after, key = keyDefinitions.get(button);
            let result;
            if (binding.shortcut && (flags.has("Ctrl") || flags.has("Command") || flags.has("Alt"))) {
                const blocked = reason(binding.shortcut, false, options());
                if (blocked) { unavailable?.(blocked); return; }
                binding = binding.shortcut;
            }
            const text = gesture === "tap" && shiftOnly(flags, binding) ? key.shift?.text ?? binding.text : binding.text;
            if (text === "") return;
            if (text !== undefined) result = dispatch({text}, button, continued);
            else if (binding.page || binding.app === "goBack" || binding.app === "goToStartPage") {
                navigate(binding);
                return;
            } else if (binding.key) {
                const modifiers = Object.keys(modifierNames).filter(m => flags.has(modifierNames[m]) || binding.modifiers?.includes(m));
                result = dispatch({key:binding.key, modifiers}, button, continued);
            } else if (binding.modifier) result = dispatch({modifier:binding.modifier}, button, continued);
            else result = dispatch({app:binding.app}, button, continued);
            if (result !== false && after) navigate(after);
        }
        const recognizer = touches(root, {
            enabled, modifierChords:true,
            flickLabel:binding => binding.label || name(binding),
            action:(binding, button, captured, gesture) => send(binding, button, effective(captured, gesture), gesture),
            repeatDelayMs:() => terminalKeyboardRepeatDelayMs(repeatDelayMs()),
            repeatStroke(binding, button, gesture) {
                if ((!binding.key && binding.text === undefined) || physicalModifiers[binding.key] ||
                    binding.repeat === false || binding.after) return;
                let initial;
                return captured => {
                    const continued = initial !== undefined;
                    initial ??= effective(captured, gesture);
                    send(binding, button, initial, gesture, continued);
                };
            },
            changedHeld(snapshot) {
                held = new Set([...snapshot.modifiers, ...snapshot.keys.map(k => physicalModifiers[k]).filter(Boolean)]);
                changedHeld(snapshot);
            }
        });
        return {cancel:recognizer.cancel, consumeHeld:recognizer.consumeHeld, heldModifiers:() => new Set(held)};
    }
    const renderSignatures = new WeakMap();
    function signature(options, layout = options.definition) {
        return JSON.stringify([layout, options.slotMode, options.definitionTarget, options.supportsDefinitionHolds, options.supportsDefinitionJIS]);
    }
    const deviceFamily = device => device.startsWith("duo-") ? "duo" : device;
    // Reachability is needed on a same-name reimport: a page may still exist after its only entrance was removed.
    function reachablePages(definition, options) {
        const found = new Map(), queue = [];
        function add(slot, mode, name) {
            if (!slot[mode] || !Object.hasOwn(slot.pages, name)) return;
            const seen = found.get(slot)[mode];
            if (seen.has(name)) return;
            seen.add(name);
            queue.push({slot, mode, name});
        }
        for (const slot of definition.layouts) {
            found.set(slot, {full:new Set(), compact:new Set()});
            for (const mode of ["full", "compact"]) if (slot[mode]) add(slot, mode, slot[mode].startPage);
        }
        for (const {slot, mode, name} of queue) {
            for (const key of slot.pages[name].keys) {
                for (const action of [key.tap, key.longPress, ...Object.values(key.flick ?? {})]) {
                    if (!action || reason(action, false, options)) continue;
                    if (action.text === "" && !(action === key.tap && key.shift?.text) &&
                        (!action.shortcut || reason(action.shortcut, false, options))) continue;
                    const destination = action.after?.page ?? action.page;
                    if (destination) add(slot, mode, destination);
                }
            }
            for (const next of definition.layouts) {
                if (next === slot || deviceFamily(next.device) !== deviceFamily(slot.device)) continue;
                for (const nextMode of ["full", "compact"]) add(next, nextMode, name);
            }
        }
        return found;
    }
    function pages() {
        let current, history = [];
        function reset() { current = undefined; history = []; }
        function select(options, device, orientation, mode) {
            const {definition:requested, standardDefinition, definitionTarget:target, definitionSession:session} = options;
            const find = set => set?.layouts.find(s => s.device === device && s.orientation === orientation && s[mode]);
            let definition = requested, slot = find(requested);
            if (requested && !slot) { definition = standardDefinition; slot = find(standardDefinition); }
            if (!slot) { reset(); return; }
            const id = options.definitionId ?? requested.name, fallback = definition !== requested;
            const start = slot[mode].startPage;
            const rotated = current && (current.slot.device !== device || current.slot.orientation !== orientation);
            const compatible = current && current.id === id && current.session === session && current.target === target &&
                current.fallback === fallback && deviceFamily(current.slot.device) === deviceFamily(device) &&
                (rotated || current.mode === mode);
            let reachable;
            function canRestore(name) {
                if (!Object.hasOwn(slot.pages, name)) return false;
                if (current.definition === definition || name === start) return true;
                if (options.canResumePage) return options.canResumePage(definition, slot, mode, name, target);
                reachable ??= reachablePages(definition, options).get(slot)[mode];
                return reachable.has(name);
            }
            const restoring = compatible && canRestore(current.name);
            const name = restoring ? current.name : start;
            history = restoring && !rotated ? history.filter(canRestore) : [];
            current = {id, session, target, mode, definition, slot, name, fallback};
            return {...current, page:slot.pages[name]};
        }
        function navigate(binding) {
            if (!current) return false;
            const {name, slot, mode} = current;
            if (binding.page) {
                if (binding.page === name || !Object.hasOwn(slot.pages, binding.page)) return false;
                history.push(name);
                current.name = binding.page;
            } else if (binding.app === "goBack") {
                current.name = history.pop() ?? slot[mode].startPage;
            } else if (binding.app === "goToStartPage") {
                history = [];
                current.name = slot[mode].startPage;
            } else return false;
            return true;
        }
        return {select, navigate, reset};
    }
    const colorProperties = {background: "bg", foreground: "fg", activeBackground: "active-bg", activeForeground: "active-fg"};
    function styleKey(button, key) {
        button.className = key.style === "switch" ? "keyboard-switch" : key.style === "function" ? "function-key" : "character-key";
        for (const [name, property] of Object.entries(colorProperties)) {
            const color = key.colors?.[name];
            if (!color) continue;
            for (const theme of ["light", "dark"]) {
                const value = typeof color === "string" ? color : color[theme];
                if (/^#(?:[\da-f]{3}|[\da-f]{6})$/i.test(value)) button.style.setProperty("--def-" + property + "-" + theme, value);
            }
        }
    }
    function drawFace(face, key) {
        if (typeof key.icon === "string" && window.TerminalKeyboardLayout.appendDefinitionIcon(face, key.icon)) return;
        if (key.icon?.svg) {
            // The imported artwork stays in an isolated SVG image. Only bundled icon templates enter the page DOM.
            const document = new DOMParser().parseFromString(key.icon.svg, "image/svg+xml");
            const root = document.documentElement;
            if (root.localName === "svg") {
                if (!root.namespaceURI) root.removeAttribute("xmlns");
                const markup = new XMLSerializer().serializeToString(root);
                const svg = root.namespaceURI ? markup : markup.replace(/^<svg\b/, '<svg xmlns="http://www.w3.org/2000/svg"');
                const mask = face.ownerDocument.createElement("span");
                mask.className = "definition-mask";
                mask.setAttribute("aria-hidden", "true");
                mask.style.setProperty("--definition-image", 'url("data:image/svg+xml,' + encodeURIComponent(svg) + '")');
                face.append(mask);
                return;
            }
        }
        face.textContent = key.label;
    }
    function flickLegends(container, key) {
        const {up, down, left, right} = key.flick;
        const label = action => action?.label ?? name(action);
        // On a one-direction key the first legend sits at the top right. If both directions
        // send the same stroke, there is only one visible legend.
        const sameFlags = (a = [], b = []) => a.length === b.length && a.every(flag => b.includes(flag));
        const same = up && down && ["label", "text", "key", "modifier", "app", "page"].every(k => up[k] === down[k]) &&
            (up.repeat !== false) === (down.repeat !== false) && sameFlags(up.modifiers, down.modifiers) &&
            up.after?.app === down.after?.app && up.after?.page === down.after?.page &&
            up.shortcut?.key === down.shortcut?.key && sameFlags(up.shortcut?.modifiers, down.shortcut?.modifiers);
        const legends = {top:label(down) ? down : up, bottom:label(down) && !same ? up : undefined, left, right};
        for (const [position, binding] of Object.entries(legends)) {
            const text = label(binding);
            if (!text) continue;
            const span = document.createElement("span");
            span.className = "definition-corner " + position;
            if (binding.modifier) span.dataset.definitionHintModifier = modifierNames[binding.modifier];
            span.setAttribute("aria-hidden", "true");
            span.textContent = text;
            container.append(span);
        }
    }
    function render(root, options, layout, rowHeight) {
        const [columns, rows] = layout.size;
        root.style.setProperty("--definition-row-height", rowHeight + "px");
        const version = signature(options, [options.definition.name, layout]);
        if (root.hasAttribute("data-definition") && renderSignatures.get(root) === version) return;
        renderSignatures.set(root, version);
        root.dataset.definition = options.definition.name;
        root.setAttribute("aria-label", options.definition.name);
        const board = document.createElement("div");
        board.className = "definition-board";
        board.style.height = "calc(" + rows + " * var(--definition-row-height))";
        if (layout.keyInset) board.style.setProperty("--def-inset-y", "calc(" + layout.keyInset.y + " * var(--definition-row-height))");
        for (const key of layout.keys) {
            const button = document.createElement("button");
            button.type = "button";
            button.tabIndex = options.focusableDefinitionKeys ? 0 : -1;
            button.dataset.definitionKey = key.id;
            styleKey(button, key);
            if (typeof key.icon === "string") button.dataset.definitionIcon = key.icon;
            const [x, y, width, height] = key.rect;
            button.style.setProperty("--definition-key-height", "calc(" + height + " * var(--definition-row-height))");
            button.style.left = x / columns * 100 + "%";
            button.style.width = width / columns * 100 + "%";
            button.style.top = "calc(" + y + " * var(--definition-row-height))";
            button.style.height = "calc(" + height + " * var(--definition-row-height))";
            let content = button;
            if (layout.keyInset) {
                // Percentages follow the button during a resize. Convert from board units so wide keys get the same gap.
                button.style.setProperty("--def-inset-x", layout.keyInset.x / width * 100 + "%");
                content = document.createElement("span");
                content.className = "definition-keycap";
                button.append(content);
            }
            const face = document.createElement("span");
            face.className = "definition-face";
            drawFace(face, key);
            content.append(face);
            const primary = key.press ?? key.tap;
            button.setAttribute("aria-label", key.label || (primary ? name(primary) : key.id));
            if (key.press || key.tap?.modifier) button.setAttribute("aria-pressed", "false");
            if (key.tap?.app === "toggleFullCompact") {
                button.dataset.definitionSizeToggle = "";
                button.setAttribute("aria-pressed", String(options.full));
                if (key.longPress?.app === "showShortcuts") {
                    const badge = document.createElement("span");
                    badge.className = "definition-shortcut-badge";
                    badge.setAttribute("aria-hidden", "true");
                    window.TerminalKeyboardLayout.appendDefinitionIcon(badge, "showShortcuts");
                    content.append(badge);
                }
            }
            if (key.tap?.modifier) button.dataset.definitionModifier = key.tap.modifier;
            const actions = Object.entries(key.flick ?? {});
            if (primary) actions.unshift(["", primary]);
            if (key.longPress) actions.push(["longPress", key.longPress]);
            const blocked = new Map(), descriptions = [];
            for (const [direction, binding] of actions) {
                const unsupported = reason(binding, !!key.press, options);
                const prefix = direction === "longPress" ? (document.documentElement?.lang?.startsWith("ja") ? "長押し " : "Long press ") : arrows[direction] ?? "";
                const display = prefix + name(binding);
                if (unsupported) {
                    const message = window.jikaTerminalLabels?.[unsupported] ?? (unsupported.endsWith("host.unsupported")
                        ? "Requires a compatible host" : "Unavailable here");
                    blocked.set(binding, message);
                    descriptions.push(display + " (" + message + ")");
                } else if (direction) {
                    descriptions.push(display);
                }
            }
            keyDefinitions.set(button, {...key, blocked});
            if (actions.every(([, binding]) => blocked.has(binding))) {
                const message = blocked.values().next().value;
                button.dataset.unavailable = message;
                button.disabled = true;
                const warning = document.createElement("span");
                warning.className = "definition-reason";
                warning.textContent = message;
                content.append(warning);
            } else if (key.flick) flickLegends(content, key);
            if (descriptions.length) button.setAttribute("aria-description", descriptions.join(" · "));
            if (blocked.size || key.longPress) button.title = descriptions.join(" · ");
            board.append(button);
        }
        root.replaceChildren(board);
    }

    function touches(root, {enabled, action, changedHeld, repeatStroke, repeatDelayMs, flickLabel = name, modifierChords = false}) {
        const contacts = new Map();
        function touchModifier(c) {
            if (modifierChords && !c.direction && !c.longFired && !c.key.blocked.has(c.key.tap)) {
                return modifierNames[c.key.tap?.modifier];
            }
        }
        function captureModifiers(c, committingFlick = false) {
            function chord(modifier, other) {
                const name = touchModifier(modifier);
                if (!name || other.key.tap?.modifier || other.longFired) return;
                // Touching the center of a flick-only key must leave a modifier tap available.
                if (!other.key.tap && !other.key.press && !(other === c && committingFlick)) return;
                // Keep the chord even when the modifier finger lifts before the input finger.
                other.modifiers.add(name);
                modifier.chorded = true;
                clearTimeout(modifier.timer);
            }
            for (const other of contacts.values()) {
                chord(other, c);
                chord(c, other);
            }
        }
        function held() {
            const keys = new Set(), mouse = new Set(), modifiers = new Set();
            for (const c of contacts.values()) {
                const {key} = c;
                if (key.press?.key) keys.add(key.press.key);
                if (key.press?.mouse) mouse.add(key.press.mouse);
                const modifier = touchModifier(c);
                if (modifier) modifiers.add(modifier);
            }
            const snapshot = {keys: [...keys].sort(), mouse: [...mouse].sort()};
            if (modifierChords) snapshot.modifiers = [...modifiers].sort();
            return snapshot;
        }
        let lastHeld = JSON.stringify(held());
        function updateHeld() {
            const snapshot = held(), serialized = JSON.stringify(snapshot);
            if (serialized === lastHeld) return;
            lastHeld = serialized;
            changedHeld(snapshot);
        }
        function paint(button) {
            const stillPressed = [...contacts.values()].filter(c => c.button === button);
            button.toggleAttribute("data-finger-down", stillPressed.length > 0);
            if (keyDefinitions.get(button)?.press) button.setAttribute("aria-pressed", String(stillPressed.length > 0));
            const flick = stillPressed.find(c => c.direction);
            if (flick) {
                const binding = flick.key.flick[flick.direction];
                const label = flick.key.blocked.get(binding) ?? flickLabel(binding);
                const side = flick.direction[0].toUpperCase() + flick.direction.slice(1);
                window.TerminalKeyboardLayout.showFlickPreview(button, side, label);
            } else window.TerminalKeyboardLayout.clearFlickPreview(button);
        }
        function direction(c, event) {
            if (!c.key.flick) return;
            const dx = event.clientX - c.x, dy = event.clientY - c.y;
            const horizontal = !c.verticalPair && Math.abs(dx) > Math.abs(dy);
            if (Math.abs(horizontal ? dx : dy) < (horizontal ? c.thresholdX : c.thresholdY)) return;
            const dir = horizontal ? (dx < 0 ? "left" : "right") : (dy < 0 ? "up" : "down");
            return c.key.flick[dir] ? dir : undefined;
        }
        // Targets opt into auto-repeat by supplying a stroke for this particular contact.
        // Other targets keep their ordinary release-only tap and flick handling.
        function usable(c) {
            return enabled() && c.button.isConnected && !c.button.disabled && !c.button.closest("[hidden]");
        }
        function scheduleGesture(c) {
            clearTimeout(c.timer);
            if (c.key.press || c.chorded || c.longFired || c.outside) return;
            if (c.key.longPress && !c.direction) {
                if (!c.moved) c.timer = setTimeout(() => {
                    if (contacts.get(c.id) !== c || !usable(c)) return;
                    c.longFired = true;
                    updateHeld();
                    if (!c.key.blocked.has(c.key.longPress)) action(c.key.longPress, c.button, c.modifiers, "longPress");
                }, 450);
                return;
            }
            if (!repeatStroke) return;
            const binding = c.direction ? c.key.flick[c.direction] : c.key.tap;
            if (!binding || c.key.blocked.has(binding)) return;
            const stroke = repeatStroke(binding, c.button, c.direction ? "flick" : "tap");
            if (!stroke) return;
            function tick() {
                if (contacts.get(c.id) !== c || !usable(c)) return;
                if (modifierChords && !c.key.tap) captureModifiers(c, true);
                c.lastRepeat = binding;
                stroke(c.modifiers);
                if (contacts.get(c.id) === c) c.timer = setTimeout(tick, 50);
            }
            c.timer = setTimeout(tick, repeatDelayMs());
        }
        function release(id, event) {
            const c = contacts.get(id);
            if (!c) return;
            clearTimeout(c.timer);
            contacts.delete(id);
            paint(c.button);
            if (c.key.press || c.key.tap?.modifier) updateHeld();
            if (!c.key.press && !c.chorded && !c.longFired && event && usable(c)) {
                const dir = direction(c, event);
                const binding = dir ? c.key.flick[dir] : c.key.tap;
                if (c.key.longPress && !dir && (c.moved || movedSinceDown(c, event))) return;
                if (!binding || c.lastRepeat === binding || c.key.blocked.has(binding)) return;
                if (modifierChords && !c.key.tap) captureModifiers(c, true);
                action(binding, c.button, c.modifiers, dir ? "flick" : "tap");
            }
        }
        function movedSinceDown(c, event) {
            return Math.hypot(event.clientX - c.x, event.clientY - c.y) > 10;
        }
        function cancel() {
            // Drop all logical inputs in one snapshot, including duplicate contact owners.
            const buttons = new Set();
            for (const c of contacts.values()) {
                clearTimeout(c.timer);
                buttons.add(c.button);
            }
            contacts.clear();
            for (const button of buttons) paint(button);
            updateHeld();
        }
        root.addEventListener("pointerdown", event => {
            const button = event.target.closest("button[data-definition-key]");
            if (event.button !== 0 || !enabled() || !button || button.disabled || button.closest("[hidden]")) return;
            event.preventDefault();
            release(event.pointerId);
            const rect = button.getBoundingClientRect();
            const key = keyDefinitions.get(button), flick = key.flick;
            const verticalPair = flick?.up && flick.down && !flick.left && !flick.right;
            // An up/down key accepts diagonal travel just like the built-in keyboard. A tall
            // authored rectangle should require no more travel than the normal key on this device.
            const normalHeight = verticalPair && parseFloat(button.closest("#terminal-keyboard")?.style.getPropertyValue("--key-height"));
            const verticalDistance = verticalPair ? Math.min(rect.height, normalHeight || rect.height) / 3 : Math.min(18, rect.height / 3);
            const c = {id: event.pointerId, button, key, verticalPair, x: event.clientX, y: event.clientY, modifiers: new Set(),
                thresholdX: Math.max(1, Math.min(18, rect.width / 3)), thresholdY: Math.max(1, verticalDistance)};
            if (modifierChords) captureModifiers(c);
            contacts.set(c.id, c);
            try { button.setPointerCapture(event.pointerId); } catch {}
            paint(button);
            updateHeld();
            scheduleGesture(c);
        });
        root.addEventListener("pointermove", event => {
            const c = contacts.get(event.pointerId);
            if (!c) return;
            if (!enabled() || !c.button.isConnected) { release(event.pointerId); return; }
            if (c.chorded || c.longFired) return;
            const previous = c.direction, wasMoved = c.moved;
            c.direction = direction(c, event);
            if (c.key.longPress && (c.direction || movedSinceDown(c, event))) c.moved = true;
            if ((repeatStroke || c.key.longPress) && !c.key.press) {
                const rect = c.button.getBoundingClientRect();
                const outside = !c.direction && (event.clientX < rect.left || event.clientX > rect.right ||
                                          event.clientY < rect.top || event.clientY > rect.bottom);
                if (c.key.longPress && outside) c.moved = true;
                if (c.direction !== previous || wasMoved !== c.moved || outside !== Boolean(c.outside)) {
                    c.outside = outside;
                    scheduleGesture(c);
                }
            }
            if (modifierChords && c.key.tap?.modifier && previous !== c.direction) updateHeld();
            paint(c.button);
        });
        root.addEventListener("pointerup", event => release(event.pointerId, event));
        for (const type of ["pointercancel", "lostpointercapture"]) root.addEventListener(type, event => release(event.pointerId));
        root.addEventListener("click", event => {
            const button = event.target.closest("button[data-definition-key]");
            if (!enabled() || !button || button.disabled || button.closest("[hidden]") || event.detail || event.pointerType) return;
            const key = keyDefinitions.get(button);
            const primary = key.tap ?? key.press;
            if (!primary || key.blocked.has(primary)) return;
            const id = Symbol(), c = {key, button, modifiers: new Set()};
            if (modifierChords) captureModifiers(c);
            if (key.tap) {
                if (!c.chorded) action(key.tap, button, c.modifiers, "tap");
            } else {
                contacts.set(id, c);
                updateHeld();
                release(id);
            }
        });
        window.addEventListener("blur", cancel);
        window.addEventListener("pagehide", cancel);
        document.addEventListener("visibilitychange", () => { if (document.hidden) cancel(); });
        function consumeHeld() {
            for (const c of contacts.values()) if (touchModifier(c)) {
                c.chorded = true;
                clearTimeout(c.timer);
            }
        }
        return {cancel, consumeHeld};
    }

    return {render, touches, input, pages, paintLabels, terminalKey, modifierNames, appKeys, signature, reason};
})();
