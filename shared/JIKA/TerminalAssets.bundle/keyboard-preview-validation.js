"use strict";

// The preview and editors use the same bundled schema. Cross-references, physical
// key codes and rectangle geometry also need checking before a page is rendered.
function createKeyboardDefinitionValidator(loadSchema, readSVGElements, language = "ja") {
    let schema;
    const resumableBySet = new WeakMap();
    const physicalCodes = new Set((
        "Enter Escape Backspace Space Tab Delete Insert Home End PageUp PageDown ArrowLeft ArrowRight ArrowUp ArrowDown " +
        "Minus Equal BracketLeft BracketRight Backslash Semicolon Quote Comma Period Slash Backquote " +
        "IntlBackslash IntlYen IntlRo Lang2 Lang1 NumpadComma NumpadDecimal NumpadMultiply NumpadAdd NumLock " +
        "NumpadDivide NumpadEnter NumpadSubtract NumpadEqual ShiftLeft ShiftRight ControlLeft ControlRight " +
        "AltLeft AltRight MetaLeft MetaRight"
    ).split(" "));
    function short(value) {
        return value.length > 96 ? value.slice(0, 96) + "…" : value;
    }
    function describe(value) {
        if (typeof value === "string") return JSON.stringify(short(value));
        if (Array.isArray(value)) return `Array(${value.length})`;
        if (value !== null && typeof value === "object") return "Object";
        return String(value);
    }
    function fail(path, ja, en, actual) {
        const japanese = language === "ja";
        let reason = japanese ? ja : en;
        if (arguments.length === 4) {
            reason += (japanese ? " 指定値: " : " Received: ") + describe(actual);
        }
        const error = new Error(path + (japanese ? "：" : ": ") + reason);
        error.field = path;
        error.reason = reason;
        throw error;
    }
    function object(value, path) {
        if (value === null || typeof value !== "object" || Array.isArray(value)) {
            fail(path, "オブジェクトを指定してください。", "Use a JSON object.", value);
        }
    }
    function propertyPath(path, name) {
        if (/^[a-zA-Z_$][a-zA-Z0-9_$]*$/.test(name)) {
            return (path === "$" ? "" : path + ".") + short(name);
        }
        return path + "[" + describe(name) + "]";
    }
    function fields(value, path, rule) {
        object(value, path);
        for (const name of rule.required ?? []) {
            if (!Object.hasOwn(value, name)) {
                fail(propertyPath(path, name), name + " が必要です。", "Add the required property " + name + ".");
            }
        }
        for (const name of Object.keys(value)) {
            if (!Object.hasOwn(rule.properties, name)) {
                fail(propertyPath(path, name), short(name) + " は指定できません。", "Remove the unsupported property " + describe(name) + ".");
            }
        }
    }
    function list(value, path, rule) {
        if (!Array.isArray(value) || value.length < rule.minItems || (rule.maxItems !== undefined && value.length > rule.maxItems)) {
            const count = rule.maxItems === undefined ? rule.minItems + "個以上" : rule.minItems + "〜" + rule.maxItems + "個";
            const range = rule.maxItems === undefined ? "at least " + rule.minItems : rule.minItems + "–" + rule.maxItems;
            fail(path, count + "の配列を指定してください。", "Use an array with " + range + " items.", value);
        }
    }
    function string(value, path, allowEmpty = false) {
        if (typeof value !== "string" || (!allowEmpty && !value.length)) {
            fail(path, allowEmpty ? "文字列を指定してください。" : "空でない文字列を指定してください。",
                allowEmpty ? "Use a string." : "Use a nonempty string.", value);
        }
    }
    function choice(value, path, rule) {
        if (!rule.enum.includes(value)) {
            const options = rule.enum.join(" / ");
            fail(path, options + " から選んでください。", "Choose one of " + options + ".", value);
        }
    }
    function oneField(value, path, names) {
        const selected = names.filter(name => Object.hasOwn(value, name));
        if (selected.length !== 1) {
            const options = names.join(" / ");
            fail(path, options + " のいずれか1つを指定してください。", "Set exactly one of " + options + ".");
        }
        return selected[0];
    }
    function code(value, path) {
        string(value, path);
        if (!physicalCodes.has(value) && !/^(?:Key[A-Z]|(?:Digit|Numpad)[0-9]|F(?:[1-9]|1[0-9]|20))$/.test(value)) {
            fail(path, short(value) + " はJIKAの物理キーコードにありません。", "Unknown JIKA physical key code " + describe(value) + ".");
        }
    }
    function pageReference(value, path, pages) {
        string(value, path);
        if (!Object.hasOwn(pages, value)) {
            fail(path, "同じ端末・向きにページ「" + short(value) + "」がありません。",
                "Page " + describe(value) + " does not exist in this device and orientation.");
        }
    }

    const svgShapes = new Set((
        "svg g defs symbol use path rect circle ellipse line polyline polygon title desc " +
        "clipPath mask marker linearGradient radialGradient stop pattern text tspan"
    ).split(" "));
    function svgIcon(source, path) {
        string(source, path);
        if (source.includes("<!DOCTYPE")) fail(path, "DOCTYPE を含まないアイコン用のSVGを指定してください。", "Remove the DOCTYPE from the SVG icon.");
        const elements = readSVGElements(source);
        const root = elements?.[0], namespace = "http://www.w3.org/2000/svg";
        if (!root || root[0] !== "svg" || (root[1] !== "" && root[1] !== namespace)) {
            fail(path, "ルート要素が svg の正しい静的SVGを指定してください。", "Use valid static SVG with an svg root element.");
        }
        for (const [tag, ns, attributes] of elements) {
            if (ns !== root[1] || !svgShapes.has(tag)) {
                fail(path, short(tag) + " はアイコン用のSVGに指定できません。", "The element " + describe(tag) + " is not supported in SVG icons.");
            }
            for (const [name, raw] of attributes) {
                const value = raw.trim();
                if (name === "href" && /^#[^\s]+$/.test(value)) continue;
                if (/^on/i.test(name) || ["href", "src", "base", "style"].includes(name)) {
                    fail(path, short(name) + " 属性には対応していません。図形と直接の描画属性を指定してください。",
                        "Remove the unsupported attribute " + describe(name) + ". Use shapes and direct drawing attributes.");
                }
                if (value.includes("\\") || value.includes("/*") ||
                    (/url\s*\(/i.test(value) && !/^url\(\s*(["']?)#[\w.:-]+\1\s*\)$/i.test(value))) {
                    fail(path, "SVGの参照先には同じ画像内の #id を指定してください。", "Use an #id in the same SVG for references.");
                }
            }
        }
    }
    function appearance(key, path) {
        const defs = schema.$defs;
        if (Object.hasOwn(key, "style")) choice(key.style, path + ".style", defs.key.properties.style);
        if (Object.hasOwn(key, "colors")) {
            const colorPath = path + ".colors", hex = new RegExp(defs.hexColor.pattern);
            fields(key.colors, colorPath, defs.keyColors);
            if (!Object.keys(key.colors).length) fail(colorPath, "色を1つ以上指定してください。", "Set at least one color.");
            for (const [name, color] of Object.entries(key.colors)) {
                const field = colorPath + "." + name;
                if (typeof color === "string") {
                    if (!hex.test(color)) fail(field, "#RGB または #RRGGBB の色を指定してください。", "Use a #RGB or #RRGGBB color.", color);
                } else {
                    fields(color, field, defs.keyColor.oneOf[1]);
                    for (const [theme, value] of Object.entries(color)) {
                        if (typeof value !== "string" || !hex.test(value)) {
                            fail(field + "." + theme, "#RGB または #RRGGBB の色を指定してください。", "Use a #RGB or #RRGGBB color.", value);
                        }
                    }
                }
            }
        }
        if (Object.hasOwn(key, "icon")) {
            const iconPath = path + ".icon";
            if (typeof key.icon === "string") choice(key.icon, iconPath, defs.builtinIcon);
            else {
                fields(key.icon, iconPath, defs.customIcon);
                svgIcon(key.icon.svg, iconPath + ".svg");
            }
        }
    }

    function physicalInput(value, path) {
        code(value.key, path + ".key");
        if (Object.hasOwn(value, "modifiers")) {
            const modifierPath = path + ".modifiers";
            list(value.modifiers, modifierPath, schema.$defs.modifiers);
            for (const [i, flag] of value.modifiers.entries()) choice(flag, modifierPath + "[" + i + "]", schema.$defs.modifier);
            if (new Set(value.modifiers).size !== value.modifiers.length) fail(modifierPath, "修飾キーが重複しています。", "List each modifier only once.");
        }
    }

    function action(value, path, pages, gesture) {
        const defs = schema.$defs;
        object(value, path);
        const branches = defs.actionFields.oneOf;
        const kind = oneField(value, path, branches.map(branch => branch.required[0]));
        const branch = branches.find(branch => branch.required[0] === kind);
        const properties = gesture === "flick" ? {...branch.properties, ...defs.flickAction.properties} : branch.properties;
        fields(value, path, {properties});
        if (Object.hasOwn(value, "label")) string(value.label, path + ".label", true);
        if (gesture === "longPress" && Object.hasOwn(value, "repeat")) {
            fail(path + ".repeat", "長押し操作は1回だけ実行するため repeat は指定できません。", "Remove repeat. Long-press actions execute once.");
        }
        if (Object.hasOwn(value, "repeat") && typeof value.repeat !== "boolean") {
            fail(path + ".repeat", "true または false を指定してください。", "Use true or false.", value.repeat);
        }
        if (Object.hasOwn(value, "after")) {
            const afterPath = path + ".after";
            fields(value.after, afterPath, defs.after);
            if (oneField(value.after, afterPath, ["page", "app"]) === "page") pageReference(value.after.page, afterPath + ".page", pages);
            else if (value.after.app !== defs.after.properties.app.const) {
                fail(afterPath + ".app", "goBack を指定してください。", "Use goBack.", value.after.app);
            }
        }
        switch (kind) {
        case "key":
            physicalInput(value, path);
            break;
        case "text":
            string(value.text, path + ".text", true);
            if (Object.hasOwn(value, "shortcut")) {
                fields(value.shortcut, path + ".shortcut", properties.shortcut);
                physicalInput(value.shortcut, path + ".shortcut");
            }
            break;
        case "modifier": choice(value.modifier, path + ".modifier", defs.modifier); break;
        case "app": choice(value.app, path + ".app", properties.app); break;
        case "page": pageReference(value.page, path + ".page", pages); break;
        }
    }
    function bindings(key, path, pages) {
        const rules = schema.$defs.key.properties;
        const hasTap = Object.hasOwn(key, "tap"), hasFlick = Object.hasOwn(key, "flick");
        if (!hasTap && (Object.hasOwn(key, "shift") || Object.hasOwn(key, "longPress"))) {
            fail(path, "shift と longPress には tap が必要です。", "Add a tap action to use shift or longPress.");
        }
        if (Object.hasOwn(key, "press")) {
            if (hasTap || hasFlick) fail(path, "tap・flick と press は同じキーに指定できません。", "A press key cannot also define tap or flick.");
            const pressPath = path + ".press";
            fields(key.press, pressPath, rules.press);
            if (oneField(key.press, pressPath, ["key", "mouse"]) === "key") code(key.press.key, pressPath + ".key");
            else choice(key.press.mouse, pressPath + ".mouse", rules.press.properties.mouse);
            return;
        }
        if (!hasTap && !hasFlick) fail(path, "tap、press、flick のいずれかが必要です。", "Define a tap, press or flick action.");
        if (hasTap) action(key.tap, path + ".tap", pages, "tap");
        if (Object.hasOwn(key, "longPress")) action(key.longPress, path + ".longPress", pages, "longPress");
        if (Object.hasOwn(key, "shift")) {
            fields(key.shift, path + ".shift", rules.shift);
            if (!Object.hasOwn(key.shift, "text") && !Object.hasOwn(key.shift, "label")) {
                fail(path + ".shift", "text または label が必要です。", "Set text or label for shift.");
            }
            for (const field of ["label", "text"]) {
                if (Object.hasOwn(key.shift, field)) string(key.shift[field], path + ".shift." + field, true);
            }
            if (Object.hasOwn(key.shift, "when") && key.shift.when !== rules.shift.properties.when.const) {
                fail(path + ".shift.when", "shiftOnly を指定してください。", "Use shiftOnly.", key.shift.when);
            }
        }
        if (hasFlick) {
            fields(key.flick, path + ".flick", rules.flick);
            if (!hasTap && Object.keys(key.flick).length === 0) {
                fail(path + ".flick", "フリック専用キーには1方向以上の操作が必要です。", "Define at least one direction for a flick-only key.");
            }
            for (const [dir, value] of Object.entries(key.flick)) action(value, path + ".flick." + dir, pages, "flick");
        }
    }

    // As in KeyboardLayoutFile, tolerate roundoff where two authored edges meet.
    function precedes(a, b) {
        if (a >= b) return false;
        if (b - a > b * (4 * Number.EPSILON) && b - a > 4 * Number.MIN_VALUE) return true;
        const ulp = Math.max(Number.MIN_VALUE, 2 ** (Math.floor(Math.log2(b)) - 52));
        return b - a > 4 * ulp;
    }
    function checkOverlaps(boxes, path) {
        // Sweep the more dispersed axis so even a single long row or column is cheap.
        const xs = new Set(boxes.map(box => box.left)), ys = new Set(boxes.map(box => box.top));
        const [start, end] = xs.size >= ys.size ? ["left", "right"] : ["top", "bottom"];
        boxes.sort((a, b) => a[start] - b[start]);
        for (let i = 0; i < boxes.length; i++) {
            const a = boxes[i];
            for (let j = i + 1; j < boxes.length; j++) {
                const b = boxes[j];
                if (!precedes(b[start], a[end])) break;
                if (precedes(a.left, b.right) && precedes(b.left, a.right) && precedes(a.top, b.bottom) && precedes(b.top, a.bottom)) {
                    fail(path, "キー「" + short(a.id) + "」と「" + short(b.id) + "」の rect が重なっています。",
                        "The rectangles of keys " + describe(a.id) + " and " + describe(b.id) + " overlap.");
                }
            }
        }
    }
    function checkKeyInset(inset, length, path, axis, keyID) {
        if (inset < length - inset) return;
        const ja = axis === "x" ? "幅" : "高さ", en = axis === "x" ? "width" : "height";
        fail(path + ".keyInset." + axis, "キー「" + short(keyID) + "」の" + ja + "（" + length + "）の半分より小さい値を指定してください。",
            "Use a value smaller than half the " + en + " (" + length + ") of key " + describe(keyID) + ".", inset);
    }
    function board(page, path, pages) {
        const defs = schema.$defs;
        fields(page, path, defs.page);
        const percent = page.heightPercent;
        if (!Number.isFinite(percent) || percent <= defs.heightPercent.exclusiveMinimum || percent > defs.heightPercent.maximum) {
            fail(path + ".heightPercent", "0より大きく75以下の数値を指定してください。", "Use a number greater than 0 and at most 75.", percent);
        }
        list(page.size, path + ".size", defs.size);
        if (!page.size.every(n => Number.isFinite(n) && n > 0)) {
            fail(path + ".size", "幅と高さは正の有限な数値にしてください。", "Use positive finite numbers for the page width and height.");
        }
        const inset = page.keyInset;
        if (Object.hasOwn(page, "keyInset")) {
            fields(inset, path + ".keyInset", defs.keyInset);
            for (const axis of ["x", "y"]) {
                if (!Number.isFinite(inset[axis]) || inset[axis] < 0) {
                    fail(path + ".keyInset." + axis, "0以上の有限な数値を指定してください。", "Use a finite nonnegative number.", inset[axis]);
                }
            }
        }
        list(page.keys, path + ".keys", defs.keys);
        const ids = new Set(), boxes = [];
        for (const [index, key] of page.keys.entries()) {
            const keyPath = path + ".keys[" + index + "]";
            fields(key, keyPath, defs.key);
            string(key.id, keyPath + ".id");
            if (ids.has(key.id)) {
                fail(keyPath + ".id", "キーID「" + short(key.id) + "」が重複しています。", "Key ID " + describe(key.id) + " is already used on this page.");
            }
            ids.add(key.id);
            string(key.label, keyPath + ".label", true);
            appearance(key, keyPath);
            const rectPath = keyPath + ".rect";
            list(key.rect, rectPath, defs.key.properties.rect);
            if (!key.rect.every(Number.isFinite)) fail(rectPath, "座標と寸法は有限な数値にしてください。", "Use finite numbers for the coordinates and dimensions.");
            const [left, top, width, height] = key.rect, right = left + width, bottom = top + height;
            if (left < 0 || top < 0 || !Number.isFinite(right) || !Number.isFinite(bottom) ||
                right <= left || bottom <= top || precedes(page.size[0], right) || precedes(page.size[1], bottom)) {
                const bounds = "rect " + JSON.stringify(key.rect) + ", size " + JSON.stringify(page.size);
                fail(rectPath, "キー「" + short(key.id) + "」には正の幅と高さを指定し、キー全体をページ内に収めてください。 " + bounds,
                    "Give key " + describe(key.id) + " a positive width and height and fit it inside the page. " + bounds);
            }
            if (inset) {
                checkKeyInset(inset.x, width, path, "x", key.id);
                checkKeyInset(inset.y, height, path, "y", key.id);
            }
            boxes.push({id:key.id, left, top, right, bottom});
            bindings(key, keyPath, pages);
        }
        checkOverlaps(boxes, path + ".keys");
    }

    // An after-action is usable only on a target that can send its input.
    function canNavigate(action, target) {
        if (!action.key || target === "screen") return true;
        const key = action.key;
        if (/^(?:Intl|Lang|Numpad|NumLock|Shift|Control|Alt|Meta)/.test(key)) return false;
        if (target === "terminal") return !action.modifiers?.includes("command") && !/^F(?:1[3-9]|20)$/.test(key);
        return key !== "Insert" && !/^F\d+$/.test(key);
    }

    function reachableFrom(roots, neighbours) {
        const found = new Set(roots);
        for (const node of found) for (const next of neighbours(node)) found.add(next);
        return found;
    }

    function checkCloseRoutes(layouts) {
        const routes = new Map();
        const byTarget = new Map();
        let hasKeyAfter = false;
        for (const layout of layouts) for (const page of Object.values(layout.pages)) {
            const actions = [];
            for (const key of page.keys) {
                for (const action of [key.tap, key.longPress, ...Object.values(key.flick ?? {})]) {
                    if (!action || !(action.app || action.page || action.after)) continue;
                    actions.push(action);
                    if (action.key && action.after) hasKeyAfter = true;
                }
            }
            routes.set(page, actions);
        }
        for (const target of hasKeyAfter ? ["terminal", "screen-basic", "screen"] : ["screen"]) {
            const starts = [], hide = [], sameName = new Map();
            for (const [index, layout] of layouts.entries()) {
                const modes = {};
                for (const mode of ["full", "compact"]) {
                    const pages = new Map();
                    if (layout[mode]) for (const [name, page] of Object.entries(layout.pages)) {
                        const node = {index, mode, name, page, next: new Set(), incoming: new Set()};
                        pages.set(name, node);
                        if (!sameName.has(name)) sameName.set(name, []);
                        sameName.get(name).push(node);
                    }
                    // An omitted mode opens the built-in keyboard, which has a close key.
                    const start = pages.get(layout[mode]?.startPage) ?? {index, mode, next: [], incoming: new Set()};
                    modes[mode] = {pages, start};
                    starts.push(start);
                    if (!start.page) hide.push(start);
                }
                for (const mode of ["full", "compact"]) {
                    const {pages, start} = modes[mode];
                    for (const node of pages.values()) {
                        for (const action of routes.get(node.page)) {
                            if (!canNavigate(action, target)) continue;
                            const nav = action.after ?? action;
                            if (nav.page) node.next.add(pages.get(nav.page));
                            else if (nav.app === "hideKeyboard") hide.push(node);
                            else if (nav.app === "goBack") node.back = true;
                            else if (nav.app === "goToStartPage") node.next.add(start);
                            else if (nav.app === "toggleFullCompact") node.next.add(modes[mode === "full" ? "compact" : "full"].start);
                        }
                        for (const next of node.next) next.incoming.add(node);
                    }
                }
            }
            const accessible = reachableFrom(starts, node => {
                // Rotation and folding can resume a same-named page in another slot.
                const device = layouts[node.index].device;
                const restored = (sameName.get(node.name) ?? []).filter(other => {
                    const nextDevice = layouts[other.index].device;
                    return other.index !== node.index && (nextDevice === device ||
                        (device.startsWith("duo-") && nextDevice.startsWith("duo-")));
                });
                return [...node.next, ...restored];
            });
            const hasLocalHide = new Set(hide.filter(node => node.page && accessible.has(node)).map(node => node.index));
            for (const index of layouts.keys()) {
                if (!hasLocalHide.has(index)) {
                    fail("layouts[" + index + "].pages", "開けるページに閉じる操作（hideKeyboard）が必要です。", "Add a hideKeyboard action to a reachable page.");
                }
            }
            const canClose = reachableFrom(hide, node => node.incoming);
            const initial = new Set(starts);
            const resumable = new Map(layouts.map(layout => [layout, {full:new Set(), compact:new Set()}]));
            for (const node of accessible) {
                // Each push comes from an accessible page. A back action can unwind that
                // finite history; when restored with no history it leads to the mode start.
                if (!canClose.has(node) && (!node.back || initial.has(node))) {
                    fail("layouts[" + node.index + "]." + node.mode, "ページ「" + short(node.name) + "」から閉じる操作（hideKeyboard）に到達できません。",
                        "Page " + describe(node.name) + " needs a route to a hideKeyboard action.");
                }
                if (node.page) resumable.get(layouts[node.index])[node.mode].add(node.name);
            }
            byTarget.set(hasKeyAfter ? target : "all", resumable);
        }
        return byTarget;
    }

    function validate(value) {
        resumableBySet.delete(value);
        schema ??= loadSchema();
        const defs = schema.$defs;
        fields(value, "$", schema);
        if (value.version !== schema.properties.version.const) fail("version", "数値の1を指定してください。", "Set version to the number 1.", value.version);
        string(value.name, "name");
        if (Object.hasOwn(value, "$schema")) string(value.$schema, "$schema");
        list(value.layouts, "layouts", schema.properties.layouts);
        const slots = new Set();
        for (const [index, layout] of value.layouts.entries()) {
            const path = "layouts[" + index + "]";
            fields(layout, path, defs.layout);
            choice(layout.device, path + ".device", defs.layout.properties.device);
            choice(layout.orientation, path + ".orientation", defs.layout.properties.orientation);
            const slot = layout.device + "/" + layout.orientation;
            if (slots.has(slot)) fail(path, slot + " が重複しています。", "There is already a layout for " + slot + ".");
            slots.add(slot);
            const modes = ["full", "compact"].filter(mode => Object.hasOwn(layout, mode));
            if (!modes.length) fail(path, "full または compact の開始ページが必要です。", "Define a start page for full or compact mode.");
            object(layout.pages, path + ".pages");
            if (!Object.keys(layout.pages).length) fail(path + ".pages", "ページを1つ以上定義してください。", "Define at least one page.");
            for (const mode of modes) {
                fields(layout[mode], path + "." + mode, defs.mode);
                pageReference(layout[mode].startPage, path + "." + mode + ".startPage", layout.pages);
            }
            for (const [name, page] of Object.entries(layout.pages)) {
                string(name, path + ".pages");
                board(page, path + ".pages[" + describe(name) + "]", layout.pages);
            }
        }
        resumableBySet.set(value, checkCloseRoutes(value.layouts));
        return value;
    }
    // Reimport can keep a page's name but remove its only entrance. Only restore
    // pages and history entries reachable in this revision on the current target.
    validate.canResume = function (value, layout, mode, pageName, target = "screen") {
        if (!resumableBySet.has(value)) validate(value);
        if (mode !== "full" && mode !== "compact") return false;
        const byTarget = resumableBySet.get(value);
        const table = byTarget.get(target) ?? byTarget.get("all");
        return table?.get(layout)?.[mode].has(pageName) ?? false;
    };
    return validate;
}

// Native imports supply Foundation's XML parser; WebKit and the simulator use their DOM parser.
function readKeyboardSVGElements(source) {
    const xml = new DOMParser().parseFromString(source, "image/svg+xml");
    if (xml.getElementsByTagName("parsererror").length || xml.createTreeWalker(xml, NodeFilter.SHOW_PROCESSING_INSTRUCTION).nextNode()) return null;
    return Array.from(xml.getElementsByTagName("*"), node => [
        node.localName, node.namespaceURI ?? "", Array.from(node.attributes)
            .filter(attr => attr.namespaceURI !== "http://www.w3.org/2000/xmlns/")
            .map(attr => [attr.localName, attr.value])
    ]);
}

const validateKeyboardPreviewDefinition = createKeyboardDefinitionValidator(
    () => JSON.parse(document.getElementById("keyboard-schema").textContent), readKeyboardSVGElements
);
