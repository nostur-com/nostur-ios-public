import MarkdownUI
import SwiftUI

enum ArticleMarkdown {
    // Use the source after mention and hashtag rewriting. Short passages keep
    // using the MarkdownContent already built by NRTextParser.
    static func sectionSource(_ source: String) -> String? {
        source.utf8.count >= 2048 && source.contains("\n\n") ? source : nil
    }

    static func sections(source: String, original: MarkdownContent) -> [MarkdownContent] {
        var sections: [MarkdownContent] = []
        var start = source.startIndex
        var cursor = start
        while let boundary = source.range(of: "\n\n", range: cursor..<source.endIndex) {
            cursor = boundary.upperBound
            guard source[start..<cursor].utf8.count >= 1024 else { continue }
            if Task.isCancelled { return [] }
            sections.append(MarkdownContent(String(source[start..<cursor])))
            start = cursor
        }
        guard !sections.isEmpty else { return [original] }
        if start < source.endIndex {
            sections.append(MarkdownContent(String(source[start...])))
        }

        // Blank lines can also occur inside lists, fenced code and reference links.
        // Only split if MarkdownUI produces exactly the same document tree.
        let combined = MarkdownContent {
            for section in sections { section }
        }
        return combined == original ? sections : [original]
    }
}

struct ArticleMarkdownSections<Content: View>: View {
    let source: String
    let original: MarkdownContent
    let render: (MarkdownContent) -> Content
    @State private var sections: [MarkdownContent] = []

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 16) {
            if sections.isEmpty {
                ProgressView()
            }
            ForEach(sections.indices, id: \.self) { index in
                render(sections[index])
            }
        }
        .task {
            guard sections.isEmpty else { return }
            let work = Task.detached(priority: .userInitiated) { [source, original] in
                ArticleMarkdown.sections(source: source, original: original)
            }
            let result = await withTaskCancellationHandler {
                await work.value
            } onCancel: {
                work.cancel()
            }
            if !Task.isCancelled { sections = result }
        }
    }
}
