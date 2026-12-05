"use strict";

// Read the rendered buffer, so only a link the user can see can be opened.
// Cell widths and string indices differ for wide glyphs and combining marks.
window.installTerminalWebLinks = function (terminal, cellSize, canOpenWithMouse) {
    const screen = terminal.element.querySelector(".xterm-screen");
    const overlay = document.createElement("div");
    overlay.className = "terminal-web-links";
    overlay.setAttribute("aria-hidden", "true");
    screen.append(overlay);
    let webEnabled = false;
    let sharedRoots = [];
    let sharedHome = "";
    let segments = [];
    const maxURLLength = 8192;

    function urls(text) {
        const found = [];
        for (const match of text.matchAll(/\bhttps?:\/\/(?!\/)[^\s<>"'\\`\x00-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069「」『』【】（）［］，。：；、！？“”‘’]+/gi)) {
            let literal = match[0].replace(/[.,;:!?]+$/, "");
            for (const [open, close] of [["(", ")"], ["[", "]"], ["{", "}"]]) {
                if (!literal.endsWith(close)) continue;
                let excess = literal.split(close).length - literal.split(open).length;
                while (excess-- > 0 && literal.endsWith(close)) literal = literal.slice(0, -1);
            }
            if (literal.length > maxURLLength) continue;
            try {
                const url = new URL(literal);
                if (url.hostname && !url.username && !url.password) {
                    found.push({start: match.index, end: match.index + literal.length, href: url.href});
                }
            } catch { /* Ignore incomplete addresses in command output. */ }
        }
        return found;
    }

    function sharedPaths(text) {
        const found = [];
        const candidates = /'~?\/[^'\r\n]*'|"~?\/[^"\r\n]*"|(?:(?:file:\/\/(?:localhost)?(?=\/))?\/|~\/)(?:\\[ "'\\]|[^\s<>"'`\\|;&()[\]{}\x00-\x1f\x7f-\x9f「」『』【】（）［］，。：；、！？“”‘’])*/gi;
        for (const match of text.matchAll(candidates)) {
            const literal = match[0];
            const start = match.index;
            if (literal.length > maxURLLength ||
                (start > 0 && !/[\s"'`=(\[{<>,]/.test(text[start - 1]))) continue;
            let path = literal;
            if (path.startsWith("'") || path.startsWith('"')) path = path.slice(1, -1);
            else if (/^file:/i.test(path)) {
                try { path = decodeURIComponent(path.replace(/^file:\/\/(?:localhost)?/i, "")); }
                catch { continue; }
            } else path = path.replace(/\\([ "'\\])/g, "$1");
            if (path.startsWith("~/")) {
                if (!sharedHome) continue;
                path = (sharedHome === "/" ? "" : sharedHome) + path.slice(1);
            }
            const normalized = path.length > 1 ? path.replace(/\/$/, "") : path;
            const components = normalized.slice(1).split("/");
            if (normalized !== "/" && components.some(part => !part || part === "." || part === "..")) continue;
            if (sharedRoots.some(root => normalized === root || normalized.startsWith(root === "/" ? "/" : root + "/"))) {
                found.push({start, end: start + literal.length, href: path});
            }
        }
        return found;
    }

    function columnAt(line, offset) {
        let index = 0;
        for (let col = 0; col < terminal.cols; col++) {
            const cell = line.getCell(col);
            if (!cell?.getWidth()) continue;
            if (index >= offset) return col;
            index += (cell.getChars() || " ").length;
        }
        return terminal.cols;
    }

    function visibleSegments() {
        const buffer = terminal.buffer.active;
        const top = buffer.viewportY, bottom = Math.min(top + terminal.rows, buffer.length);
        const result = [];
        // A link can start or finish outside the viewport. Bound work to one
        // maximum-length URL on each side, even for megabytes of unbroken output.
        const margin = Math.ceil(maxURLLength / terminal.cols) + 1;
        let row = top;
        while (row > 0 && row > top - margin && buffer.getLine(row)?.isWrapped) row--;
        while (row < bottom) {
            let text = "";
            const lines = [];
            const truncatedStart = row > 0 && buffer.getLine(row)?.isWrapped;
            do {
                const line = buffer.getLine(row);
                if (!line) break;
                const start = text.length;
                const next = buffer.getLine(row + 1);
                // A wide character wrapping at the last column leaves an empty
                // padding cell there; it isn't a space in the printed address.
                const wideWrap = next?.isWrapped && !line.getCell(terminal.cols - 1)?.getChars() &&
                    line.getCell(terminal.cols - 1)?.getWidth() === 1 && next.getCell(0)?.getWidth() === 2;
                text += line.translateToString(!next?.isWrapped, 0, terminal.cols - (wideWrap ? 1 : 0));
                if (row >= top && row < bottom) lines.push({row, line, start, end: text.length});
                row++;
            } while (row < bottom + margin && buffer.getLine(row)?.isWrapped);
            if (!lines.length) break;
            const links = webEnabled ? urls(text) : [];
            if (sharedRoots.length) links.push(...sharedPaths(text));
            for (const link of links) {
                if ((truncatedStart && !link.start) ||
                    (buffer.getLine(row)?.isWrapped && link.end === text.length)) continue;
                for (const part of lines) {
                    if (link.start >= part.end || link.end <= part.start) continue;
                    const left = columnAt(part.line, Math.max(0, link.start - part.start));
                    const right = columnAt(part.line, Math.min(part.end, link.end) - part.start);
                    result.push({row: part.row - top, left, right, href: link.href});
                }
            }
        }
        return result;
    }

    function refresh() {
        const next = webEnabled || sharedRoots.length ? visibleSegments() : [];
        if (!segments.length && !next.length) return;
        segments = next;
        if (!segments.length) screen.classList.remove("web-link-hover");
        const {width, height} = cellSize();
        const marks = segments.map(({row, left, right}) => {
            const mark = document.createElement("span");
            mark.style.left = left * width + "px";
            mark.style.top = (row + 1) * height - 2 + "px";
            mark.style.width = (right - left) * width + "px";
            return mark;
        });
        overlay.replaceChildren(...marks);
    }
    function at(x, y) {
        if (!webEnabled && !sharedRoots.length) return;
        const bounds = screen.getBoundingClientRect();
        const {width, height} = cellSize();
        const col = Math.floor((x - bounds.left) / width);
        const row = Math.floor((y - bounds.top) / height);
        return segments.find(s => s.row === row && col >= s.left && col < s.right)?.href;
    }
    terminal.onRender(refresh);
    screen.addEventListener("mousemove", e => {
        screen.classList.toggle("web-link-hover", canOpenWithMouse(e) && Boolean(at(e.clientX, e.clientY)));
    });
    screen.addEventListener("mouseleave", () => screen.classList.remove("web-link-hover"));
    return {
        at,
        setEnabled(value) {
            if (webEnabled === value) return;
            webEnabled = value;
            refresh();
        },
        setSharedRoots(values, home = "") {
            const roots = values.map(root => root !== "/" ? root.replace(/\/$/, "") : root);
            const remoteHome = home === "/" ? home : home.replace(/\/$/, "");
            if (sharedHome === remoteHome && sharedRoots.length === roots.length &&
                sharedRoots.every((root, index) => root === roots[index])) return;
            sharedRoots = roots;
            sharedHome = remoteHome;
            refresh();
        }
    };
};
