import SwiftUI
import WebKit
import XCTest
@testable import JIKA

@MainActor
final class NATPageTests: XCTestCase {
    private func webView(width: CGFloat, code: String? = nil, language: String = "ja",
                         standalone: Bool = false) async throws -> WKWebView {
        let html: String
        if standalone {
            let file = try XCTUnwrap(Bundle.main.url(forResource: "nat-check", withExtension: "html"))
            html = try String(contentsOf: file, encoding: .utf8)
        } else {
            html = try XCTUnwrap(NATComparisonPage.html(code: code, language: language))
        }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: width, height: standalone ? 1050 : 800), configuration: config)
        let loaded = expectation(description: "Local comparison HTML loaded")
        let delegate = Ready(loaded)
        web.navigationDelegate = delegate
        web.loadHTMLString(html, baseURL: nil)
        await fulfillment(of: [loaded], timeout: 10)
        withExtendedLifetime(delegate) {}
        return web
    }

    func testPreviewFilterChangeAndKeyboardNavigationPreserveInputs() async throws {
        let web = try await webView(width: 375, code: "J1-APDM-APDF-4-X")
        let result = try await web.callAsyncJavaScript("""
            el("code0").focus();
            el("code0").dispatchEvent(new KeyboardEvent("keydown",{key:"Enter"}));
            const second = document.activeElement.id;
            el("code1").value="J1-EIM-EIF-46-0";
            el("code1").dispatchEvent(new InputEvent("input",{inputType:"insertFromPaste"}));
            const visible = !el("jump").hidden && document.activeElement.id==="verdict";
            el("whatif").open=true;
            el("pick").children[1].click();
            const previews=[];
            for(const f of ["APDF","ADF","EIF"]) {
              el("mode").value=f;
              el("mode").dispatchEvent(new Event("change"));
              const expected = advice([parseCode(el("code0").value),parseCode("J1-EIM-"+f+"-46-X")]);
              if (!el("effect").textContent.includes(expected.title)) return ["wrong preview",f];
              previews.push(expected.kind);
            }
            return [second,String(visible),...previews,el("code1").value,el("result").dataset.tone,
                    String(document.documentElement.scrollWidth <= innerWidth)];
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(result as? [String], ["code1","true","strict","address","open","J1-EIM-EIF-46-0","good","true"])
    }

    func testStandalonePageAndEmbeddedComparisonFitBothLayouts() async throws {
        for width in [CGFloat(375), 640, 1024] {
            let standalone = width == 1024
            let web = try await webView(width: width, standalone: standalone)
            let layout = try await web.callAsyncJavaScript("""
                if (document.documentElement.lang !== "ja") el("language").click();
                el("sample").click();
                const header = getComputedStyle(document.querySelector("header")).display !== "none";
                const w = document.documentElement;
                const answer = [header,w.scrollWidth<=innerWidth,el("result").dataset.tone];
                if(innerWidth < 620) el("jump").click();
                return answer.map(String);
                """, arguments: [:], in: nil, contentWorld: .page)
            XCTAssertEqual(layout as? [String], [String(standalone), "true", "warn"])
            let image = try await web.takeSnapshot(configuration: nil)
            let capture = XCTAttachment(image: image)
            capture.name = "NAT comparison \(Int(width))"
            capture.lifetime = .keepAlways
            add(capture)
        }
    }

    func testUnknownAndConflictingResultsDoNotTurnIntoSuccess() async throws {
        let web = try await webView(width: 390)
        let kinds = try await web.callAsyncJavaScript("""
            const other="J1-APDM-APDF-4-X";
            const pairs = [
              ["APDM+APDF","EIM+APDF"], ["ADM ADF",other], ["EIM＋ADF","IP+APDF"], ["IP+X","EIM+APDF"],
              ["EIM/EIF",other], ["EIM APDF","EIM+APDF"], ["X+X",other],
              ["J1-X-X-0-X",other], ["J1-X-X-6-X",other], ["J1-X-X-6-X","J1-EIM-APDF-46-X"]
            ];
            const invalid = ["","APD","APDM-EIF-4","J1-X-APDF-6-X","J1-EIM-ADF-4-W","J1-ADM-ADF-4-PP",
                             "J1-X-X-0-U","J1-X-X-6-P","J1-X-X-64-U","<script>","APDM + APDF + APDF"];
            if (invalid.some(parseCode)) return ["invalid code accepted"];
            return pairs.map(pair=>advice(pair.map(parseCode)).kind);
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(kinds as? [String], ["strict","moving","ipChange","ipChange","open","stable","unknown","silent","split","six"])
    }

    private final class Ready: NSObject, WKNavigationDelegate {
        let loaded: XCTestExpectation
        init(_ loaded: XCTestExpectation) { self.loaded = loaded }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded.fulfill() }
    }

    func testOfficeAndHomeComparisonUsesLocalCodeWithoutAnInternetConnection() async throws {
        let web = try await webView(width: 375, code: "J1-EIM-EIF-46-0")
        let result = try await web.callAsyncJavaScript("""
            const before = [document.documentElement.lang, el("code0").value, el("code1").value, el("result").hidden];
            el("code1").value="J1-APDM-APDF-4-X";
            el("code1").dispatchEvent(new Event("input"));
            const good = el("result").dataset.tone, initial = el("verdict").innerText;
            el("code0").value="EIM+APDF";
            el("code0").dispatchEvent(new Event("input"));
            const warn = el("result").dataset.tone;
            el("whatif").open=true;
            el("pick").children[0].click();
            const preview = [!el("effect").hidden, el("code0").value, el("effect").innerText.length>0];
            el("swap").click();
            const swapped = [el("code0").value,el("code1").value,el("verdict").innerText!==initial];
            el("sample").click();
            el("sample").click();
            const restored = el("code1").value;
            el("code1").value="bad code";
            el("code1").dispatchEvent(new Event("input"));
            el("code1").dispatchEvent(new Event("blur"));
            const invalid = el("result").hidden && !el("message1").hidden;
            el("clear").click();
            return [...before,good,warn,...preview,...swapped,restored,invalid,el("code0").value,
              el("result").hidden,document.documentElement.scrollWidth<=innerWidth,document.querySelectorAll("script[src],a,form,img,iframe").length].map(String);
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(result as? [String], ["ja","J1-EIM-EIF-46-0","","true","good","warn","true","EIM+APDF","true",
                                             "J1-APDM-APDF-4-X","EIM+APDF","true","EIM+APDF","true","","true","true","0"])
    }

    func testAllAppCodesRoundTripAndEveryPairHasAnExplanationInBothLanguages() async throws {
        let web = try await webView(width: 650, language: "en")
        var codes = [NATDiagnosis().code, NATDiagnosis(ipv6: true).code]
        for mapping in NATDiagnosis.Mapping.allCases {
            for filter in NATDiagnosis.Filtering.allCases {
                for ipv6 in [false, true] {
                    let report = NATDiagnosis(ipv4: true, ipv6: ipv6, mapping: mapping, filtering: filter,
                                              gateway: .init(upnp: true, pcp: true, natPMP: true, differentWAN: true))
                    codes.append(report.code)
                }
            }
        }
        let result = try await web.callAsyncJavaScript("""
            const all=codes.map(parseCode);
            if (!all.every((x,i)=>x && encode(x)===codes[i])) return "code mismatch";
            if (document.documentElement.lang!=="en") return "locale";
            for (const language of ["ja","en"]) {
              lang=language;
              for (const a of all) for (const b of all) {
                const r=advice([a,b]), reverse=advice([b,a]);
                if (!r.reason || !r.title || !r.steps.length || !r.caption ||
                    r.kind!==reverse.kind || r.tone!==reverse.tone || r.v6!==reverse.v6 ||
                    (r.side!==null && reverse.side!==1-r.side)) return [a,b,r].map(JSON.stringify).join(" ");
              }
            }
            return "ok";
            """, arguments: ["codes": codes], in: nil, contentWorld: .page)
        XCTAssertEqual(result as? String, "ok")
    }

    func testManualEntryAndSmallViewport() async throws {
        let web = try await webView(width: 320, language: "en")
        let result = try await web.callAsyncJavaScript("""
            for(const i of [0,1]){
              el("m"+i).closest("details").open=true;
              el("m"+i).value=i?"EIM":"APDM";
              el("f"+i).value="APDF";
              el("m"+i).dispatchEvent(new Event("change"));
            }
            const result = [el("code0").value, el("code1").value, el("result").dataset.tone,
                            document.documentElement.scrollWidth<=innerWidth];
            el("ip1").value="6"; el("ip1").dispatchEvent(new Event("change"));
            return [...result,el("code1").value,el("f1").disabled,el("verdict").innerText].map(String);
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(result as? [String], ["J1-APDM-APDF-4-X","J1-EIM-APDF-4-X","warn","true","J1-X-X-6-X","true",
                                             "No common IP version confirmed"])
    }
}
