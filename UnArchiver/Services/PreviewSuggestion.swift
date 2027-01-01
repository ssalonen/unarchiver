import Foundation

enum PreviewSuggestion: Sendable {
    case interactive, external, both

    var canEnable: Bool { self != .external }

    var message: String {
        switch self {
        case .interactive: return "This page uses JavaScript. Enable it only if you trust this file."
        case .external: return "This page references external resources. They stay blocked in both modes."
        case .both: return "Enable JavaScript only for trusted files. External resources stay blocked."
        }
    }
}

extension PreviewSuggestion {
    // Advisory only. Never use detection to grant permissions. Skip raw text
    // (including large embedded JSON) without copying it into another string.
    static func inspect(_ html: String) -> Self? {
        let source = html as NSString
        var position = 0
        var interactive = false
        var external = false
        func find(_ text: String, options: NSString.CompareOptions = []) -> NSRange {
            source.range(of: text, options: options, range: NSRange(location: position, length: source.length - position))
        }
        while position < source.length {
            let start = find("<")
            guard start.location != NSNotFound else { break }
            position = NSMaxRange(start)
            if find("!--", options: .anchored).location != NSNotFound {
                let end = find("-->")
                guard end.location != NSNotFound else { break }
                position = NSMaxRange(end)
                continue
            }
            // Bound attribute parsing even for multi-megabyte data URLs.
            let range = NSRange(location: position, length: min(8192, source.length - position))
            guard range.length > 0 else { break }
            let first = source.character(at: position)
            guard (65...90).contains(first) || (97...122).contains(first) else { continue }
            let chunk = source.substring(with: range)
            guard let tag = openingTag.firstMatch(in: chunk, options: .anchored,
                                                  range: NSRange(location: 0, length: range.length)) else { continue }
            let name = (chunk as NSString).substring(with: tag.range(at: 1)).lowercased()
            let attributes = (chunk as NSString).substring(with: tag.range(at: 2))
            position += tag.range.length
            var values: [String: String] = [:]
            for match in attribute.matches(in: attributes, range: NSRange(attributes.startIndex..., in: attributes)) {
                let key = (attributes as NSString).substring(with: match.range(at: 1)).lowercased()
                let value = (attributes as NSString).substring(with: match.range(at: 2))
                    .trimmingCharacters(in: separators).lowercased()
                values[key] = value
                if key.hasPrefix("on"), key.count > 2, !value.isEmpty { interactive = true }
            }
            if let src = values["src"], src.hasPrefix("https:") || src.hasPrefix("http:") || src.hasPrefix("//") {
                external = true
            }
            if name == "link", values["rel"] == "stylesheet" { external = true }
            if ["script", "style", "textarea", "title"].contains(name) {
                let end = find("</" + name, options: .caseInsensitive)
                if name == "script" {
                    let type = (values["type"] ?? "").components(separatedBy: ";")[0]
                    if ["", "module", "text/javascript", "application/javascript",
                        "text/ecmascript", "application/ecmascript"].contains(type) {
                        if values["src"] != nil || values["href"] != nil {
                            external = true
                        } else if end.location != NSNotFound {
                            let body = NSRange(location: position, length: end.location - position)
                            if source.rangeOfCharacter(from: .whitespacesAndNewlines.inverted, range: body).location != NSNotFound {
                                interactive = true
                            }
                        }
                    }
                }
                guard end.location != NSNotFound else { break }
                position = NSMaxRange(end)
            }
            if interactive && external { return .both }
        }
        return interactive ? .interactive : external ? .external : nil
    }

    private static let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'"))
    private static let openingTag = try! NSRegularExpression(pattern: #"([a-zA-Z][\w:-]*+)((?:[^<>"']++|"[^"]*+"|'[^']*+')*+)>"#)
    private static let attribute = try! NSRegularExpression(pattern: #"\s([^\s=/>]++)\s*=\s*("[^"]*"|'[^']*'|[^\s>]+)"#)
}
