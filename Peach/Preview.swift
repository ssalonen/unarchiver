import SwiftUI

@main
struct ArchivePreview: App {
    var body: some Scene {
        WindowGroup { SampleArchive() }
    }
}

// Exercise the shipping row and file classification code without opening a
// document, loading compression libraries or invoking system sharing.
private struct SampleArchive: View {
    private let entries = [
        ArchiveEntry(path: "README.md", size: 2840),
        ArchiveEntry(path: "Sources/ArchiveEntry.swift", size: 9300),
        ArchiveEntry(path: "Resources/en/settings.json", size: 413),
        ArchiveEntry(path: "Images/Midnight sun over the archipelago.jpg", size: 2840127),
        ArchiveEntry(path: "Reports/January.pdf", size: 104500),
        ArchiveEntry(path: "Audio/intro.m4a", size: 482100)
    ]
    @State private var query = ""
    @State private var selected: ArchiveEntry?
    @State private var sharing: ArchiveEntry?

    var body: some View {
        NavigationStack {
            List(entries.filter { query.isEmpty || $0.path.localizedCaseInsensitiveContains(query) }) { entry in
                FileRowView(entry: entry, onTap: { selected = entry }, onShare: { sharing = entry })
            }
            .navigationTitle("Sample.zip")
            .searchable(text: $query, prompt: "Search files")
            .sheet(item: $selected) { entry in
                NavigationStack {
                    List {
                        Text(entry.path)
                        Text(entry.sizeString)
                        Text(entry.isTextFile ? "Text file" : "Binary file")
                    }
                    .navigationTitle(entry.displayName)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("Done") { selected = nil } }
                }
            }
            .alert(item: $sharing) { entry in
                Alert(title: Text("Share preview"), message: Text(entry.path))
            }
        }
    }
}
