import Foundation
import JavaScriptCore

struct KeyboardValidationIssue: LocalizedError {
    let field: String?
    let reason: String

    var errorDescription: String? { [field, reason].compactMap { $0 }.joined(separator: "\n") }
}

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
                if error.hasProperty("field"), error.hasProperty("reason"),
                   let field = error.forProperty("field")?.toString(), let reason = error.forProperty("reason")?.toString() {
                    throw KeyboardValidationIssue(field: field, reason: reason)
                }
                if error.forProperty("name")?.toString() == "SyntaxError" {
                    throw Self.syntaxIssue(in: json, message: error.forProperty("message")?.toString() ?? "")
                }
                throw KeyboardLayoutError.invalid("validator")
            }
        }
    }

    private static var japanese: Bool { Bundle.main.preferredLocalizations.first?.hasPrefix("ja") == true }

    private static func syntaxIssue(in json: String, message: String) -> KeyboardValidationIssue {
        let bytes = Data(json.utf8)
        let parserMessage = message.hasPrefix("JSON Parse error: ") ? String(message.dropFirst("JSON Parse error: ".count)) : message
        let hint: String
        switch parserMessage {
        case "Expected ':' before value in object property definition": hint = L("keyboard.library.error.colon")
        case "Unterminated string": hint = L("keyboard.library.error.quote")
        case "Unexpected EOF": hint = L("keyboard.library.error.eof")
        case "Expected '}'", "Expected ']'": hint = L("keyboard.library.error.separator")
        default: hint = L("keyboard.library.error.syntax")
        }
        var reason = parserMessage.isEmpty ? hint : hint + " " + String(parserMessage.prefix(240))
        var offset: Int?
        do {
            // Foundation exposes a UTF-8 byte offset. JavaScriptCore's exception line is in the validator script.
            _ = try JSONSerialization.jsonObject(with: bytes, options: .fragmentsAllowed)
            // Foundation permits trailing commas. JavaScriptCore, which reads the layout, rejects them.
            if let comma = trailingComma(in: bytes) {
                offset = comma
                reason = L("keyboard.library.error.trailing")
            }
        } catch {
            offset = (error as NSError).userInfo["NSJSONSerializationErrorIndex"] as? Int
        }
        var field = "JSON"
        if let offset, (0...bytes.count).contains(offset) {
            let prefix = String(decoding: bytes.prefix(offset), as: UTF8.self)
            var line = 1, column = 1
            for character in prefix {
                if character == "\n" || character == "\r" || character == "\r\n" {
                    line += 1
                    column = 1
                } else {
                    column += 1
                }
            }
            field += " (\(line):\(column))"
        }
        return KeyboardValidationIssue(field: field, reason: reason)
    }

    private static func trailingComma(in bytes: Data) -> Int? {
        var insideString = false, escaped = false
        var comma: Int?
        for (offset, byte) in bytes.enumerated() {
            if insideString {
                if escaped { escaped = false }
                else if byte == 0x5c { escaped = true } // backslash
                else if byte == 0x22 { insideString = false }
            } else {
                switch byte {
                case 0x20, 0x09, 0x0a, 0x0d: continue
                case 0x2c: comma = offset
                case 0x7d, 0x5d: // } or ]
                    if let comma { return comma }
                default:
                    comma = nil
                    insideString = byte == 0x22
                }
            }
        }
        return nil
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
        context.setObject(japanese ? "ja" : "en", forKeyedSubscript: "validatorLanguage" as NSString)
        context.evaluateScript(source, withSourceURL: validatorURL)
        guard context.exception == nil,
              let function = context.evaluateScript("""
                (() => {
                    const validate = createKeyboardDefinitionValidator(() => JSON.parse(schemaJSON), readNativeSVG, validatorLanguage);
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
