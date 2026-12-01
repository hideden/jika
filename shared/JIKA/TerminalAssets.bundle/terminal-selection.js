"use strict";

// Selection endpoints are buffer cell offsets. Let xterm extract text so soft wraps,
// double-width characters and combining marks agree with its normal Copy command.
window.installTerminalSelection = function ({terminal, panel, viewport, cellSize, canSelect,
                                            cancelPan, panViewport, copy}) {
    const screen = panel.querySelector(".xterm-screen");
    const overlay = document.createElement("div");
    overlay.className = "terminal-selection-handles";
    overlay.setAttribute("aria-hidden", "true");
    panel.append(overlay);
    const handles = {};
    for (const side of ["start", "end"]) {
        const grip = document.createElement("span");
        grip.dataset.selectionHandle = side;
        grip.hidden = true;
        overlay.append(grip);
        handles[side] = grip;
    }
    let pending, drag, mouse, handlesVisible = false, suppressMouseClick = false;
    let edgeFrame = 0, ignoreClickUntil = 0;

    const clamp = (value, min, max) => Math.min(max, Math.max(min, value));
    function range() {
        const pos = terminal.getSelectionPosition();
        if (!pos) return null;
        const lo = pos.start.y * terminal.cols + pos.start.x;
        const hi = pos.end.y * terminal.cols + pos.end.x;
        return lo >= 0 && lo < hi && hi <= terminal.buffer.active.length * terminal.cols ? {lo, hi} : null;
    }
    function setRange({lo, hi}) { terminal.select(lo % terminal.cols, Math.floor(lo / terminal.cols), hi - lo); }
    function glyph(offset) {
        const buffer = terminal.buffer.active;
        offset = clamp(offset, 0, buffer.length * terminal.cols - 1);
        const column = offset % terminal.cols;
        const line = buffer.getLine(Math.floor(offset / terminal.cols));
        const width = line?.getCell(column)?.getWidth() ?? 1;
        if (width === 0 && column > 0) return {lo: offset - 1, hi: offset + 1};
        return {lo: offset, hi: offset + Math.max(1, width)};
    }
    function glyphAt(x, y) {
        const bounds = screen.getBoundingClientRect();
        const {width, height} = cellSize();
        if (!width || !height) return;
        const col = clamp(Math.floor((x - bounds.left) / width), 0, terminal.cols - 1);
        const row = clamp(Math.floor((y - bounds.top) / height), 0, terminal.rows - 1);
        return glyph((terminal.buffer.active.viewportY + row) * terminal.cols + col);
    }
    function center(offset) {
        const box = screen.getBoundingClientRect();
        const cell = cellSize();
        const row = Math.floor(offset / terminal.cols) - terminal.buffer.active.viewportY;
        return {x: box.left + (offset % terminal.cols + 0.5) * cell.width,
                y: box.top + (row + 0.5) * cell.height};
    }
    function paint() {
        if (!handlesVisible && handles.start.hidden && handles.end.hidden) return;
        const selection = handlesVisible && range();
        if (!selection) {
            handlesVisible = false;
            handles.start.hidden = handles.end.hidden = true;
            return;
        }
        const visible = viewport.getBoundingClientRect();
        const clip = panel.getBoundingClientRect();
        const top = Math.max(clip.top, visible.top), bottom = Math.min(clip.bottom, visible.bottom);
        const cell = cellSize();
        for (const [side, grip] of Object.entries(handles)) {
            const start = side === "start";
            const p = center(start ? selection.lo : selection.hi - 1);
            const x = p.x + (start ? -0.5 : 0.5) * cell.width;
            grip.hidden = p.y < top || p.y > bottom || x < Math.max(clip.left, visible.left) - 1 ||
                x > Math.min(clip.right, visible.right) + 1;
            if (grip.hidden) continue;
            // At the first or last visible row, keep the knob inside the terminal.
            const y = p.y + (start ? -0.5 : 0.5) * cell.height;
            const above = start ? y - 13 >= top : y + 13 > bottom;
            grip.classList.toggle("above", above);
            grip.style.left = x + "px";
            grip.style.top = y + "px";
        }
    }
    terminal.onRender(paint);
    terminal.onScroll(paint);
    viewport.addEventListener("scroll", paint);
    panel.addEventListener("scroll", paint);
    new ResizeObserver(paint).observe(panel);

    function stopPending() {
        if (pending) clearTimeout(pending.timer);
        pending = null;
    }
    function stopDrag() {
        drag = null;
        cancelAnimationFrame(edgeFrame);
        edgeFrame = 0;
    }
    function matchesDrag() {
        if (!drag.expected) return true;
        const current = range();
        return current?.lo === drag.expected.lo && current.hi === drag.expected.hi;
    }
    function abortDrag() {
        if (!drag) return;
        const original = drag.original;
        const restore = matchesDrag();
        stopDrag();
        if (restore) {
            if (original) setRange(original);
            else terminal.clearSelection();
        }
        paint();
    }
    function cancel() {
        stopPending();
        stopDrag();
        mouse = null;
        handlesVisible = false;
        paint();
    }
    function pause() {
        stopPending();
        abortDrag();
        mouse = null;
    }
    terminal.onResize(cancel);
    terminal.buffer.onBufferChange(cancel);
    window.addEventListener("blur", pause);
    window.addEventListener("pagehide", pause);
    document.addEventListener("visibilitychange", () => { if (document.hidden) pause(); });

    function renderDrag(point) {
        if (!drag) return false;
        // The buffer can be trimmed by incoming output while the finger is down.
        // Never recreate a stale selection at the same indices in recycled rows.
        if (!matchesDrag()) { stopDrag(); paint(); return false; }
        const next = glyphAt(point.clientX + drag.dx, point.clientY + drag.dy);
        if (!next) return false;
        const lo = Math.min(next.lo, drag.anchor.lo), hi = Math.max(next.hi, drag.anchor.hi);
        const current = range();
        if (current?.lo !== lo || current.hi !== hi) {
            setRange({lo, hi});
        }
        drag.expected = {lo, hi};
        paint();
        return true;
    }
    function scrollAtEdge() {
        edgeFrame = 0;
        if (!drag?.point) return;
        const bounds = viewport.getBoundingClientRect(), clip = panel.getBoundingClientRect(), p = drag.point;
        const distance = (pos, near, far) => pos < near + 12 ? -clamp(near + 12 - pos, 0, 20) :
                                             pos > far - 12 ? clamp(pos - far + 12, 0, 20) : 0;
        const dx = distance(p.clientX, Math.max(bounds.left, clip.left), Math.min(bounds.right, clip.right));
        const dy = distance(p.clientY, Math.max(bounds.top, clip.top), Math.min(bounds.bottom, clip.bottom));
        if (!dx && !dy) return;
        panViewport(dx, dy);
        renderDrag(p);
        edgeFrame = requestAnimationFrame(scrollAtEdge);
    }
    function moveDrag(point) {
        drag.point = {clientX: point.clientX, clientY: point.clientY};
        renderDrag(point);
        if (!edgeFrame) edgeFrame = requestAnimationFrame(scrollAtEdge);
    }
    function startDrag(point, side, pointer) {
        const selection = range();
        if (side && selection && !handles.start.hidden && !handles.end.hidden) {
            // For a short selection the generous hit boxes may overlap. Prefer
            // the visibly closer knob regardless of which element WebKit hit.
            const distances = Object.values(handles).map(grip => {
                const box = grip.getBoundingClientRect();
                return Math.hypot(point.clientX - (box.left + box.width / 2),
                                  point.clientY - (box.top + box.height / 2));
            });
            side = distances[0] <= distances[1] ? "start" : "end";
        }
        const caret = side && selection ? (side === "start" ? selection.lo : selection.hi - 1) : null;
        const p = caret === null ? {x: point.clientX, y: point.clientY} : center(caret);
        const anchor = caret === null ? glyphAt(p.x, p.y) : glyph(side === "start" ? selection.hi - 1 : selection.lo);
        if (!anchor) return false;
        cancelPan();
        drag = {anchor, id: point.identifier, pointer, original: side ? selection : null,
                dx: p.x - point.clientX, dy: p.y - point.clientY};
        handlesVisible = true;
        renderDrag(point);
        return true;
    }
    function copySelection() {
        const text = terminal.getSelection();
        if (text.length) copy(text);
    }
    function finish(point) {
        const valid = renderDrag(point);
        stopDrag();
        if (valid) copySelection();
    }
    function consume(event) {
        if (event.cancelable) event.preventDefault();
        event.stopImmediatePropagation();
    }
    function isTouchPosition(point) {
        const r = screen.getBoundingClientRect();
        return point.clientX >= r.left && point.clientX < r.right && point.clientY >= r.top && point.clientY < r.bottom;
    }

    panel.addEventListener("touchstart", event => {
        stopPending();
        if (!canSelect() || event.touches.length !== 1) {
            if (drag?.pointer === "touch") { abortDrag(); consume(event); }
            return;
        }
        const p = event.touches[0], side = event.target.closest?.("[data-selection-handle]")?.dataset.selectionHandle;
        if (side && startDrag(p, side, "touch")) { consume(event); return; }
        if (!isTouchPosition(p)) return;
        const dismiss = handlesVisible;
        if (dismiss) { handlesVisible = false; terminal.clearSelection(); paint(); }
        pending = {id: p.identifier, x: p.clientX, y: p.clientY, dismiss, timer: setTimeout(() => {
            stopPending();
            if (canSelect()) startDrag(p, null, "touch");
        }, 350)};
    }, {capture: true, passive: false});
    panel.addEventListener("touchmove", event => {
        const p = event.touches[0];
        if (drag?.pointer === "touch" && event.touches.length === 1 && p.identifier === drag.id) {
            moveDrag(p);
            consume(event);
        } else if (pending && (!p || event.touches.length !== 1 || Math.hypot(p.clientX - pending.x, p.clientY - pending.y) >= 8)) {
            stopPending();
        }
    }, {capture: true, passive: false});
    panel.addEventListener("touchend", event => {
        const dismiss = pending?.dismiss;
        stopPending();
        if (drag?.pointer === "touch") {
            const p = Array.from(event.changedTouches).find(point => point.identifier === drag.id);
            if (p) finish(p); else stopDrag();
        } else if (!dismiss) return;
        ignoreClickUntil = performance.now() + 550;
        cancelPan();
        consume(event);
    }, {capture: true, passive: false});
    panel.addEventListener("touchcancel", () => {
        stopPending();
        if (drag?.pointer === "touch") abortDrag();
    }, true);
    panel.addEventListener("click", event => {
        if (suppressMouseClick || event.target.closest?.("[data-selection-handle]") || performance.now() < ignoreClickUntil) {
            suppressMouseClick = false;
            consume(event);
        }
    }, true);
    panel.addEventListener("contextmenu", event => {
        if (pending || drag?.pointer === "touch") event.preventDefault();
    }, true);

    // xterm owns desktop mouse selection (including double-click and Shift+click).
    // Copy on the release that completed a selection, never on parser/search changes.
    panel.addEventListener("mousedown", event => {
        suppressMouseClick = false;
        if (event.button !== 0 || !canSelect() || performance.now() < ignoreClickUntil) return;
        const side = event.target.closest?.("[data-selection-handle]")?.dataset.selectionHandle;
        if (side && startDrag(event, side, "mouse")) { consume(event); return; }
        if (!terminal.element.contains(event.target) ||
            (terminal.modes.mouseTrackingMode !== "none" && !terminal._core._selectionService?.shouldForceSelection?.(event))) return;
        mouse = {x: event.clientX, y: event.clientY, extend: event.shiftKey, clicks: event.detail};
        handlesVisible = false;
        paint();
    }, true);
    document.addEventListener("mousemove", event => {
        if (drag?.pointer === "mouse") { moveDrag(event); consume(event); }
    }, true);
    document.addEventListener("mouseup", event => {
        if (event.button !== 0) return;
        if (drag?.pointer === "mouse") { finish(event); suppressMouseClick = true; consume(event); return; }
        const start = mouse;
        mouse = null;
        if (!start || !(start.extend || start.clicks > 1 || start.x !== event.clientX || start.y !== event.clientY)) return;
        if (terminal.hasSelection()) {
            handlesVisible = true;
            suppressMouseClick = true;
            paint();
            copySelection();
        }
    }, true);
    return {cancel, pause};
};
