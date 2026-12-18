import UIKit
import WebKit

/// WebKit infers its under-page color from html/body. Full-window web apps
/// sometimes paint their own surface on a child, leaving the margins white.
@MainActor
final class BrowserPageBackdrop: NSObject, WKScriptMessageHandler {
    static func install(in controller: WKUserContentController) {
        let world = WKContentWorld.world(name: "JIKA.browser.backdrop")
        controller.add(BrowserPageBackdrop(), contentWorld: world, name: "backdrop")
        controller.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentEnd,
                                              forMainFrameOnly: true, in: world))
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let view = message.webView,
              let rgb = message.body as? [Int] else { return }
        guard rgb.count == 3, rgb.allSatisfy({ (0...255).contains($0) }) else {
            view.underPageBackgroundColor = nil
            return
        }
        view.underPageBackgroundColor = UIColor(red: CGFloat(rgb[0]) / 255, green: CGFloat(rgb[1]) / 255,
                                               blue: CGFloat(rgb[2]) / 255, alpha: 1)
    }

    static func isDark(_ color: UIColor) -> Bool {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
        guard color.getRed(&r, green: &g, blue: &b, alpha: nil) else { return false }
        return 0.299 * r + 0.587 * g + 0.114 * b < 0.5
    }

    // Only report an opaque color shared by a majority of the edge samples.
    // No page text, image data or scrolling listeners are needed.
    private static let script = #"""
    (() => {
        function background(x, y) {
            let node = document.elementFromPoint(innerWidth * x, innerHeight * y);
            for (; node; node = node.parentElement) {
                const color = getComputedStyle(node).backgroundColor;
                if (color.startsWith("rgb(")) return color;
            }
        }
        let previous, pending;
        function update() {
            pending = false;
            if (document.hidden) return;
            const samples = [background(.97,.3), background(.97,.5), background(.97,.7),
                             background(.5,.99), background(.8,.99)];
            const color = samples.find(c => c && samples.filter(v => v === c).length >= 3) || "";
            if (color === previous) return;
            previous = color;
            window.webkit.messageHandlers.backdrop.postMessage((color.match(/\d+/g) || []).map(Number));
        }
        function schedule() {
            if (pending) return;
            pending = true;
            setTimeout(update, 150);
        }
        const theme = new MutationObserver(schedule);
        for (const node of [document.documentElement, document.body]) {
            if (node) theme.observe(node, {childList:true, attributeFilter:["class","style","data-theme"]});
        }
        addEventListener("pageshow", () => { previous = undefined; schedule(); });
        addEventListener("resize", schedule);
        document.addEventListener("visibilitychange", schedule);
        matchMedia("(prefers-color-scheme: dark)").addEventListener("change", schedule);
        schedule();
        // Single-page apps can mount inside an existing root after pageshow.
        setTimeout(schedule, 2000);
    })();
    """#
}
