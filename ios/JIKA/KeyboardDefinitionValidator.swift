import Foundation
import JavaScriptCore

/// File imports and the HTML preview run the same schema, geometry, action and navigation checks.
final class KeyboardDefinitionValidator: @unchecked Sendable {
    static let shared = KeyboardDefinitionValidator()
    private let queue = DispatchQueue(label: "dev.hideden.jika.keyboard-validation")
    private var validateJSON: JSValue?

    func validate(_ json: String) throws {
        try queue.sync {
            let function: JSValue
            if let validateJSON { function = validateJSON }
            else {
                function = try Self.makeValidator()
                validateJSON = function
            }
            guard let context = function.context else { throw KeyboardLayoutError.invalid("validator") }
            context.exception = nil
            _ = function.call(withArguments: [json])
            if let error = context.exception {
                defer { context.exception = nil }
                let field = error.forProperty("field")?.toString() ?? "JSON"
                if field == "version" { throw KeyboardLayoutError.version }
                if field.hasSuffix(".heightPercent") { throw KeyboardLayoutError.heightPercent(String(field.dropLast(".heightPercent".count))) }
                let japanese = Bundle.main.preferredLocalizations.first?.hasPrefix("ja") == true
                let detail = japanese ? error.forProperty("message")?.toString() : nil
                throw KeyboardLayoutError.invalid(detail ?? (field == "undefined" ? "JSON" : field))
            }
        }
    }

    private static func makeValidator() throws -> JSValue {
        guard let assets = Bundle.main.url(forResource: "TerminalAssets", withExtension: "bundle"),
              let context = JSContext() else { throw KeyboardLayoutError.invalid("validator") }
        let validatorURL = assets.appendingPathComponent("keyboard-preview-validation.js")
        let source = try String(contentsOf: validatorURL, encoding: .utf8)
        let schema = try String(contentsOf: assets.appendingPathComponent("keyboard-layout.schema.json"), encoding: .utf8)
        let readSVG: @convention(block) (String) -> NSArray? = { KeyboardSVGElements.read($0) }
        context.setObject(readSVG, forKeyedSubscript: "readNativeSVG" as NSString)
        context.setObject(schema, forKeyedSubscript: "schemaJSON" as NSString)
        context.evaluateScript(source, withSourceURL: validatorURL)
        guard context.exception == nil,
              let function = context.evaluateScript("""
                (() => {
                    const validate = createKeyboardDefinitionValidator(() => JSON.parse(schemaJSON), readNativeSVG);
                    return json => { validate(JSON.parse(json)); };
                })()
                """), context.exception == nil, function.isObject else { throw KeyboardLayoutError.invalid("validator") }
        return function
    }
}

/// Supply the same (local name, namespace, attribute pairs) as DOMParser in the preview.
/// The common validator rejects DTDs before parsing and checks the permitted elements and attributes.
private final class KeyboardSVGElements: NSObject, XMLParserDelegate {
    private var elements: [[Any]] = []
    private var valid = true

    static func read(_ source: String) -> NSArray? {
        let reader = KeyboardSVGElements()
        let parser = XMLParser(data: Data(source.utf8))
        parser.shouldProcessNamespaces = true
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = reader
        guard parser.parse(), reader.valid else { return nil }
        return reader.elements as NSArray
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        let attributes = attributeDict.map { name, value in [name.components(separatedBy: ":").last ?? name, value] }
        elements.append([elementName, namespaceURI ?? "", attributes])
    }

    func parser(_ parser: XMLParser, foundProcessingInstructionWithTarget target: String, data: String?) {
        valid = false
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) { valid = false }
}
