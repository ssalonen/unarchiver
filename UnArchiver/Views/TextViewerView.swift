import SwiftUI
import UIKit

enum ContentSource {
    case archive(ArchiveEntry, ArchiveFile)
    case file(URL)

    var displayName: String {
        switch self {
        case .archive(let entry, _): return entry.displayName
        case .file(let url):         return url.lastPathComponent
        }
    }

    var fileName: String { displayName }

    @MainActor
    func webPreviewDocument(content: String) -> WebPreviewDocument? {
        guard let kind = WebPreviewDocument.Kind(filename: fileName) else { return nil }
        switch self {
        case .archive(let entry, let archive):
            return WebPreviewDocument(content: content, kind: kind, path: entry.path,
                                      entries: archive.entries) { entry in
                try await archive.extractEntry(entry)
            }
        case .file:
            // A standalone file never gains access to neighbouring local files.
            return WebPreviewDocument(content: content, kind: kind, path: fileName)
        }
    }

    func load() async throws -> Data {
        switch self {
        case .archive(let entry, let archive):
            return try await archive.extractEntry(entry)
        case .file(let url):
            return try await Task.detached(priority: .userInitiated) {
                let accessing = url.startAccessingSecurityScopedResource()
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                return try Data(contentsOf: url)
            }.value
        }
    }
}

private enum ViewMode { case text, hex, preview }

struct TextViewerView: View {
    let source: ContentSource
    @Environment(\.dismiss) private var dismiss

    @State private var decodedText: String?
    @State private var rawData: Data?
    @State private var webDocument: WebPreviewDocument?
    @State private var hexContent = ""
    @State private var loadError: String?
    @State private var isLoading = true
    @State private var language: String?
    @State private var fontSize: CGFloat = 13
    @State private var searchText = ""
    @State private var matchCount = 0
    @State private var shareActionReached = false
    @State private var sharePresentationStage = "idle"

    @State private var viewMode: ViewMode = .text
    @State private var isAutoformatted = false
    @State private var wordWrap: Bool = true
    @State private var previewMode: PreviewMode = .source

    @State private var suggestion: PreviewSuggestion?
    @State private var suggestionDismissed = false

    private enum PreviewMode: String, CaseIterable {
        case source, rendered, interactive
    }

    private var isUITesting: Bool {
        ProcessInfo.processInfo.arguments.contains { $0.hasPrefix("--uitesting") }
    }

    private var isMarkdown: Bool { language == "markdown" && viewMode == .text }

    @AppStorage("showWhitespaceIndicators") private var showWhitespace = false
    @AppStorage("showIndentGuides") private var showIndentLines = false
    // DIAGNOSTIC: non-persistent (@State) so it always starts OFF on launch and a crash
    // in the overlay can never lock the user out of opening files. Remove later.
    @State private var showDebugOverlay = false

    private var canShowText: Bool { decodedText != nil }

    private var displayedContent: String {
        viewMode == .hex ? hexContent : displayText(from: decodedText ?? "")
    }

    var body: some View {
        Group {
            if isLoading {
                ProgressView("Loading…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = loadError {
                ContentUnavailableView {
                    Label("Cannot Preview", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                }
            } else if rawData != nil {
                if viewMode == .text, let webDocument {
                    VStack(spacing: 0) {
                        Picker("View", selection: $previewMode) {
                            Text("Preview").tag(PreviewMode.rendered)
                            if webDocument.kind == .html {
                                Text("Interactive").tag(PreviewMode.interactive)
                            }
                            Text("Source").tag(PreviewMode.source)
                        }
                        .pickerStyle(.segmented)
                        .padding(.horizontal)
                        .padding(.vertical, 8)
                        .accessibilityIdentifier("webPreviewModePicker")
                        .onChange(of: previewMode) { _, mode in
                            if mode == .interactive { suggestionDismissed = true }
                        }
                        if previewMode == .source {
                            textContent(displayedContent)
                        } else {
                            if previewMode == .rendered, let suggestion, !suggestionDismissed {
                                suggestionBanner(suggestion)
                            }
                            WebPreviewView(document: webDocument, interactive: previewMode == .interactive)
                                .id(previewMode)
                        }
                    }
                } else {
                    textContent(displayedContent)
                }
            }
        }
        .overlay(alignment: .top) {
            if isUITesting && shareActionReached {
                VStack {
                    Text("Share action reached")
                        .accessibilityIdentifier("shareActionReached")
                    Text("Share stage: \(sharePresentationStage)")
                        .accessibilityIdentifier("sharePresentationStage")
                }
            }
        }
        .navigationTitle(source.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbarItems }
        .task { await loadContent() }

    }

    private func suggestionBanner(_ hint: PreviewSuggestion) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 6) {
                Text(hint.message)
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
                if hint.canEnable {
                    Button("Enable Interactive Preview") {
                        previewMode = .interactive
                    }
                    .font(.subheadline.weight(.semibold))
                }
            }
            Spacer(minLength: 0)
            Button { suggestionDismissed = true } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .accessibilityLabel("Dismiss preview suggestion")
        }
        .padding(12)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal)
        .padding(.bottom, 8)
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarItems: some ToolbarContent {
        ToolbarItem(placement: .navigationBarLeading) {
            Button("Done") { dismiss() }
        }
        ToolbarItemGroup(placement: .navigationBarTrailing) {
            if rawData != nil {
                Button {
                    viewMode = viewMode == .hex ? .text : .hex
                } label: {
                    if viewMode == .hex {
                        Image(systemName: "doc.text")
                    } else {
                        hexIcon
                    }
                }
                .disabled(viewMode == .hex && !canShowText)
                .accessibilityIdentifier("hexToggleButton")
            }
            Menu {
                Button { fontSize = max(10, fontSize - 1) } label: {
                    Label("Smaller Text", systemImage: "textformat.size.smaller")
                }
                Button { fontSize = min(24, fontSize + 1) } label: {
                    Label("Larger Text", systemImage: "textformat.size.larger")
                }
                if let lang = language, viewMode == .text {
                    Divider()
                    Label(lang.capitalized, systemImage: "chevron.left.forwardslash.chevron.right")
                        .foregroundStyle(.secondary)
                }
                if viewMode == .text {
                    Divider()
                    Toggle("Word Wrap", isOn: $wordWrap)
                        .accessibilityIdentifier("wordWrapButton")
                    Toggle("Whitespace Indicators", isOn: $showWhitespace)
                    Toggle("Indent Guides", isOn: $showIndentLines)
                    Toggle("Layout Debug", isOn: $showDebugOverlay)
                        .accessibilityIdentifier("layoutDebugButton")
                    if isFormattable {
                        Toggle("Autoformat", isOn: $isAutoformatted)
                            .accessibilityIdentifier("autoformatButton")
                    }
                }
                if isMarkdown {
                    Divider()
                    Picker("View", selection: $previewMode) {
                        Label("Source", systemImage: "doc.text").tag(PreviewMode.source)
                        Label("Rendered", systemImage: "eye").tag(PreviewMode.rendered)
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
                Divider()
                Button { handleShare() } label: {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
            } label: {
                Image(systemName: "line.3.horizontal")
            }
            .accessibilityIdentifier("fontSizeMenuButton")
        }
    }

    // Hexagon outline with "HEX" lettering inside, used to switch into hex mode.
    private var hexIcon: some View {
        ZStack {
            Image(systemName: "hexagon")
            Text("HEX")
                .font(.system(size: 6, weight: .heavy))
        }
    }

    // MARK: - Autoformat

    private var isFormattable: Bool {
        language == "json" || language == "xml"
    }

    private func displayText(from raw: String) -> String {
        guard isAutoformatted else { return raw }
        switch language {
        case "json": return prettyJSON(raw) ?? raw
        case "xml":  return prettyXML(raw)
        default:     return raw
        }
    }

    private func prettyJSON(_ raw: String) -> String? {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let formatted = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted]),
              let result = String(data: formatted, encoding: .utf8) else { return nil }
        return result
    }

    private func prettyXML(_ raw: String) -> String {
        guard let data = raw.data(using: .utf8) else { return raw }
        let delegate = XMLFormatDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = true
        guard parser.parse() else { return raw }

        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("<?xml"),
           let decl = trimmed.components(separatedBy: "\n").first {
            return decl.trimmingCharacters(in: .whitespacesAndNewlines) + "\n" + delegate.output
        }
        return delegate.output
    }

    // SAX delegate that produces compact XML: leaf elements stay on one line,
    // container elements are expanded with two-space indentation.
    private final class XMLFormatDelegate: NSObject, XMLParserDelegate {
        var output = ""
        private var depth = 0
        private var pendingText = ""
        private var hasChildrenStack: [Bool] = []
        // Deferred newline after an opening tag — flushed once we know the
        // element has children; consumed inline if it turns out to be a leaf.
        private var openTagNeedsNewline = false

        func parser(_ parser: XMLParser, didStartElement name: String,
                    namespaceURI: String?, qualifiedName qName: String?,
                    attributes attrs: [String: String] = [:]) {
            if openTagNeedsNewline { output += "\n"; openTagNeedsNewline = false }
            let pending = pendingText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !pending.isEmpty { output += pad(depth) + pending + "\n" }
            pendingText = ""
            if !hasChildrenStack.isEmpty { hasChildrenStack[hasChildrenStack.count - 1] = true }

            let attrStr = attrs.isEmpty ? "" : " " + attrs.sorted { $0.key < $1.key }
                .map { "\($0.key)=\"\($0.value)\"" }.joined(separator: " ")
            output += pad(depth) + "<\(qName ?? name)\(attrStr)>"
            hasChildrenStack.append(false)
            openTagNeedsNewline = true
            depth += 1
        }

        func parser(_ parser: XMLParser, didEndElement name: String,
                    namespaceURI: String?, qualifiedName qName: String?) {
            depth -= 1
            let hadChildren = hasChildrenStack.removeLast()
            let text = pendingText.trimmingCharacters(in: .whitespacesAndNewlines)
            pendingText = ""
            let tag = qName ?? name
            if hadChildren {
                if openTagNeedsNewline { output += "\n"; openTagNeedsNewline = false }
                if !text.isEmpty { output += pad(depth + 1) + text + "\n" }
                output += pad(depth) + "</\(tag)>\n"
            } else {
                openTagNeedsNewline = false
                output += "\(text)</\(tag)>\n"
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { pendingText += string }
        func parser(_ parser: XMLParser, foundCDATABlock data: Data) {
            if let s = String(data: data, encoding: .utf8) { pendingText += s }
        }

        private func pad(_ n: Int) -> String { String(repeating: "  ", count: n) }
    }

// MARK: - Text content

@ViewBuilder
    private func textContent(_ content: String) -> some View {
        VStack(spacing: 0) {
            if !searchText.isEmpty {
                HStack {
                    Text(matchCount == 0
                         ? "No matches"
                         : "\(matchCount) match\(matchCount == 1 ? "" : "es")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal)
                .padding(.vertical, 6)
                .background(Color(.secondarySystemBackground))
            }
            if isMarkdown && previewMode == .rendered {
                MarkdownPreviewView(markdown: content, fontSize: fontSize)
            } else {
                syntaxTextView(content)
            }
        }
        .searchable(text: $searchText, prompt: "Search in file")
    }

    @ViewBuilder
    private func syntaxTextView(_ content: String) -> some View {
        SyntaxTextView(
            code: content,
            language: viewMode == .text ? language : nil,
            fontSize: fontSize,
            searchText: searchText,
            wordWrap: wordWrap,
            showWhitespace: showWhitespace,
            showIndentLines: showIndentLines,
            showDebugOverlay: showDebugOverlay
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Helpers

    private func updateMatchCount(in content: String, query: String) {
        guard !query.isEmpty else { matchCount = 0; return }
        var count = 0
        var range = content.startIndex..<content.endIndex
        while let r = content.range(of: query, options: .caseInsensitive, range: range) {
            count += 1; range = r.upperBound..<content.endIndex
        }
        matchCount = count
    }

    private func loadContent() async {
        isLoading = true
        do {
            let data = try await source.load()
            rawData = data
            hexContent = buildHexDump(data)

            if let s = String(data: data, encoding: .utf8) {
                decodedText = s
                language = TextDetector.highlightLanguage(for: source.fileName)
                    ?? TextDetector.sniffLanguage(from: s)
            } else if let s = String(data: data, encoding: .isoLatin1) {
                decodedText = s
                language = TextDetector.highlightLanguage(for: source.fileName)
                    ?? TextDetector.sniffLanguage(from: s)
            }

            if decodedText == nil || TextDetector.looksLikeBinary(data) {
                viewMode = .hex
            } else if let decodedText {
                webDocument = source.webPreviewDocument(content: decodedText)
                if webDocument != nil { previewMode = .rendered }
                if webDocument?.kind == .html {
                    suggestion = await Task.detached(priority: .userInitiated) {
                        PreviewSuggestion.inspect(decodedText)
                    }.value
                }
            }
        } catch {
            loadError = error.localizedDescription
        }
        isLoading = false
    }

    private func handleShare() {
        shareActionReached = true
        sharePresentationStage = "action"
        let content = displayedContent
        let filename = viewMode == .hex
            ? source.displayName + ".hex.txt"
            : source.displayName
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
        guard let data = content.data(using: .utf8) else {
            loadError = "Could not prepare this file for sharing."
            return
        }
        do {
            try data.write(to: url)
        } catch {
            loadError = "Could not prepare this file for sharing: \(error.localizedDescription)"
            return
        }

        // The toolbar Menu owns a transient UIKit presentation. Wait until it
        // has fully dismissed before presenting the activity controller.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            presentShareActivity(url, attemptsRemaining: 20)
        }
    }

    private func presentShareActivity(_ url: URL, attemptsRemaining: Int) {
        sharePresentationStage = "locating window"
        let windows = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows)
        guard let window = windows.first(where: \.isKeyWindow),
              let root = window.rootViewController
        else {
            sharePresentationStage = "no key window"
            return
        }
        var presenter = root
        while let presented = presenter.presentedViewController {
            if presented.isBeingDismissed || presented.transitionCoordinator != nil {
                guard attemptsRemaining > 0 else {
                    sharePresentationStage = "menu did not dismiss"
                    return
                }
                sharePresentationStage = "waiting for menu"
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    presentShareActivity(url, attemptsRemaining: attemptsRemaining - 1)
                }
                return
            }
            presenter = presented
        }

        let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        sharePresentationStage = "presenting"
        presenter.present(activity, animated: true) {
            sharePresentationStage = "presented"
        }
    }

    private func buildHexDump(_ data: Data) -> String {
        let limit = 65536
        let bytesPerRow = 16
        let end = min(data.count, limit)
        var lines = [String]()
        lines.reserveCapacity(end / bytesPerRow + 2)
        for rowStart in stride(from: 0, to: end, by: bytesPerRow) {
            let rowEnd = min(rowStart + bytesPerRow, end)
            let row = data[rowStart..<rowEnd]
            let offset = String(format: "%08X", rowStart)
            let hex = row.map { String(format: "%02X", $0) }.joined(separator: " ")
            let ascii = row.map { ($0 >= 0x20 && $0 < 0x7F) ? String(UnicodeScalar($0)) : "." }.joined()
            lines.append("\(offset)  \(hex.padding(toLength: 48, withPad: " ", startingAt: 0))  \(ascii)")
        }
        if data.count > limit {
            lines.append("")
            lines.append("… (\(data.count - limit) more bytes)")
        }
        return lines.joined(separator: "\n")
    }
}
