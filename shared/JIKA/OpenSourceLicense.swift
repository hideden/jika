import Foundation

/// A third-party license shipped beside the terminal assets it covers.
struct OpenSourceLicense: Identifiable, Equatable {
    static let fileSuffix = "-LICENSE.txt"

    let name: String
    let file: URL
    var id: String { name }

    var text: String { (try? String(contentsOf: file, encoding: .utf8)) ?? "" }

    /// The text rewrapped for a window of any width. License files break their paragraphs
    /// at about 80 columns; each copyright holder keeps a line of its own.
    var readableText: String { Self.reflowed(text) }

    static func reflowed(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
            .split { $0.trimmingCharacters(in: .whitespaces).isEmpty }
            .map { paragraph in
                let lines = paragraph.map { $0.trimmingCharacters(in: .whitespaces) }
                return lines.allSatisfy { $0.hasPrefix("Copyright") }
                    ? lines.joined(separator: "\n")
                    : lines.joined(separator: " ")
            }
            .joined(separator: "\n\n")
    }

    static func bundled(in bundle: Bundle = .main) -> [OpenSourceLicense] {
        guard let assets = bundle.url(forResource: "TerminalAssets", withExtension: "bundle"),
              let files = try? FileManager.default.contentsOfDirectory(at: assets, includingPropertiesForKeys: nil)
        else { return [] }
        return files.filter { $0.lastPathComponent.hasSuffix(fileSuffix) }
            .map { OpenSourceLicense(name: String($0.lastPathComponent.dropLast(fileSuffix.count)), file: $0) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
